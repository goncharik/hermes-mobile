import ComposableArchitecture
import Foundation
import GRDB
import Testing

@testable import HermesKit

/// Unsent composer text is kept per profile + session (#183): restored when the session is
/// reopened, gone once it is sent or emptied, moved with the session id and the profile name,
/// removed on the confirmed delete, on every sign-out and when another user signs in. Every test runs over a real `ChatSnapshotClient`
/// store and, for the flows, a real `Store`.
@MainActor
struct ComposerDraftTests {
  private let connection = ServerConnection(
    baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok"
  )
  private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
  private let snapshots = ChatSnapshotClient.inMemory()

  // MARK: - Helpers

  /// A chat state built the way the app builds it: `State.init` reads the store.
  private func openChat(
    _ id: String? = "s1", profile: String? = nil, composerText: String = "",
    over client: ChatSnapshotClient? = nil
  ) -> ChatFeature.State {
    withDependencies {
      $0.chatSnapshot = client ?? snapshots
    } operation: {
      ChatFeature.State(
        connection: connection, resumeStoredID: id, profileName: profile,
        composerText: composerText
      )
    }
  }

  /// `openChat` with a live session, ready to send.
  private func readyChat(_ id: String = "s1", profile: String? = nil) -> ChatFeature.State {
    var chat = openChat(id, profile: profile)
    chat.liveSessionID = "live-\(id)"
    chat.status = .ready
    chat.hasHydrated = true
    chat.commandCatalog = CommandCatalog(
      commands: [
        SlashCommand(name: "/status", description: "", category: "Session", isSkill: false),
        SlashCommand(name: "/compress", description: "", category: "Session", isSkill: false),
      ],
      subcommands: [:],
      canonical: ["/status": "/status", "/compress": "/compress"]
    )
    return chat
  }

  private func chatStore(
    _ state: ChatFeature.State,
    send: @escaping @Sendable (String, JSONValue) async throws -> JSONValue = { _, _ in .object([:]) }
  ) -> StoreOf<ChatFeature> {
    Store(initialState: state) {
      ChatFeature()
    } withDependencies: {
      $0.chatSnapshot = snapshots
      $0.date = .constant(t0)
      $0.uuid = .incrementing
      $0.continuousClock = TestClock()
      $0.hermesGateway.send = send
    }
  }

  private func appStore(
    _ state: AppFeature.State,
    _ prepare: @escaping (inout DependencyValues) -> Void = { _ in }
  ) -> StoreOf<AppFeature> {
    Store(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.chatSnapshot = snapshots
      $0.preferences = .inMemory()
      $0.date = .constant(t0)
      $0.uuid = .incrementing
      $0.continuousClock = TestClock()
      $0.hermesGateway.send = { @Sendable _, _ in .object([:]) }
      // Regular width dials the seat from the reducer; the socket just stays silent.
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
      $0.keychain.deleteSession = { @Sendable _ in }
      $0.hermesProfiles.list = { @Sendable _ in throw RESTError.offline }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
      $0.hermesREST.sessions = { @Sendable _, _, _, _, _ in [] }
      $0.hermesREST.cronJobs = { @Sendable _, _ in throw RESTError.notFound }
      $0.hermesREST.pushPluginStatus = { @Sendable _ in .unknown }
      prepare(&$0)
    }
  }

  private func home(profile: String? = nil) -> SessionListFeature.State {
    SessionListFeature.State(
      connection: connection,
      sessions: [
        Session(id: .test("s1", profile: profile)), Session(id: .test("s2", profile: profile)),
      ],
      profilesSupported: profile != nil
    )
  }

  private func type(_ text: String, in store: StoreOf<AppFeature>) {
    store.send(.liveChat(.binding(.set(\.composerText, text))))
  }

  /// Lets effects already scheduled run, before asserting that something did NOT come back.
  /// Not `StoreTask.finish()`: debounces sleep on a `TestClock` nobody advances.
  private func settle() async {
    for _ in 0..<200 { await Task.yield() }
  }

  private func seed(_ text: String, _ id: String = "s1", profile: String? = nil) {
    snapshots.saveDraft(id, profile, text, t0)
  }

  // MARK: - 1. Reopening restores the text

  @Test func draftSurvivesGoingBackToTheList() {
    let store = appStore(AppFeature.State(home: home()))
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    type("  half a thought\n", in: store)

    // Pop: the view's disappearance tears the idle slot down.
    store.send(.path(.popFrom(id: store.path.ids[0])))
    store.send(.chatViewDisappeared)
    #expect(store.liveChat == nil)

    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(store.liveChat?.composerText == "  half a thought\n") // exactly as typed
  }

  @Test func draftSurvivesSwitchingSessionsAndBack() {
    let store = appStore(AppFeature.State(home: home(), layout: .regular))
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    type("for one", in: store)
    store.send(.home(.delegate(.openSession(Session(id: "s2")))))
    #expect(store.liveChat?.composerText == "")
    type("for two", in: store)
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(store.liveChat?.composerText == "for one")
    store.send(.home(.delegate(.openSession(Session(id: "s2")))))
    #expect(store.liveChat?.composerText == "for two")
  }

  @Test func draftSurvivesBackgroundingAndANewProcess() {
    let store = appStore(AppFeature.State(home: home()))
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    type("typed before the kill", in: store)
    store.send(.scenePhaseChanged(.background))

    let relaunched = appStore(AppFeature.State(home: home()))
    relaunched.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(relaunched.liveChat?.composerText == "typed before the kill")
  }

  // MARK: - 2. The database file

  private func temporaryDatabase() throws -> (path: String, remove: () -> Void) {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("composer-drafts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (
      dir.appendingPathComponent("chat.sqlite").path,
      { try? FileManager.default.removeItem(at: dir) }
    )
  }

  @Test func draftIsReadBackAfterTheFileIsReopened() throws {
    let file = try temporaryDatabase()
    defer { file.remove() }
    do {
      let client = ChatSnapshotClient.backed(by: try ChatSnapshotStore(path: file.path))
      client.saveDraft("s1", "work", "on disk", t0)
    }
    let reopened = ChatSnapshotClient.backed(by: try ChatSnapshotStore(path: file.path))
    #expect(reopened.loadDraft("s1", "work") == "on disk")
    #expect(openChat(profile: "work", over: reopened).composerText == "on disk")
  }

  @Test func aFirstMigrationFileUpgradesAndKeepsItsSnapshots() throws {
    let file = try temporaryDatabase()
    defer { file.remove() }
    do {
      let old = try DatabaseQueue(path: file.path)
      try ChatSnapshotStore.migrator.migrate(old, upTo: "v1: snapshot tables")
      try old.write { db in
        #expect(try !db.tableExists("drafts"))
        try db.execute(
          sql: #"INSERT INTO "sessions" ("id", "model", "updated_at") VALUES ('s1', 'cached', 1)"#
        )
      }
    }
    let upgraded = ChatSnapshotClient.backed(by: try ChatSnapshotStore(path: file.path))
    let moved = ChatID(serverID: .migrated, profileName: nil, sessionID: "s1")
    #expect(upgraded.loadSnapshot(moved)?.model == "cached")
    upgraded.saveDraft("s1", nil, "new table works", t0)
    #expect(upgraded.loadDraft("s1", nil) == "new table works")
  }

  // MARK: - 3. Restore

  /// The draft is there at creation, before any server answer, without a cached snapshot and
  /// without raising the keyboard; the first hydrate leaves it alone.
  @Test func draftIsThereAtCreationAndTheFirstHydrateKeepsIt() {
    seed("restored")
    #expect(snapshots.loadSnapshot("s1") == nil)
    let chat = openChat()
    #expect(chat.composerText == "restored")
    #expect(chat.composerFocusRequest == nil)
    #expect(chat.composerFocusToken == nil)

    let store = chatStore(chat)
    store.send(.activateResult(.success(ActivateResponse(
      sessionID: "live-s1", storedSessionID: "s1",
      messages: [SessionMessage(id: 1, role: "user", content: "earlier")]
    ))))
    #expect(store.hasHydrated)
    #expect(store.composerText == "restored")
    #expect(store.composerFocusToken == nil)
    #expect(snapshots.loadDraft("s1", nil) == "restored")
  }

  @Test func aLiveSlotsTextWinsOverTheSavedOne() {
    var chat = readyChat()
    chat.isSending = true // a running turn keeps the detached slot alive
    chat.composerText = "newer, in memory"
    seed("older, saved")
    let store = appStore(AppFeature.State(home: home(), liveChat: chat)) {
      $0.hermesGateway.send = { @Sendable _, _ in throw GatewayError.disconnected }
    }
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(store.liveChat?.composerText == "newer, in memory")
  }

  @Test func textPassedByTheCallerWins() {
    seed("saved")
    #expect(openChat(composerText: "from the caller").composerText == "from the caller")
  }

  // MARK: - 4. Clearing

  /// Types `text`, saves it as the app does on leaving, then performs `clear`.
  private func savedDraftStore(
    _ text: String, chat: ChatFeature.State? = nil,
    send: @escaping @Sendable (String, JSONValue) async throws -> JSONValue = { _, _ in .object([:]) }
  ) -> StoreOf<ChatFeature> {
    let store = chatStore(chat ?? readyChat(), send: send)
    store.send(.binding(.set(\.composerText, text)))
    store.send(.persistNow)
    #expect(snapshots.loadDraft("s1", nil) == text)
    return store
  }

  /// A plain prompt, a slash command and `/compress` all empty the composer at once. The save
  /// right before the send must not land after the clear.
  @Test(arguments: ["hello agent", "/status", "/compress"])
  func sendingRemovesTheDraft(text: String) async {
    let methods = LockIsolated<[String]>([])
    let store = savedDraftStore(text) { method, _ in
      methods.withValue { $0.append(method) }
      return .object([:])
    }
    store.send(.composerSubmitted)
    #expect(store.composerText == "")
    #expect(snapshots.loadDraft("s1", nil) == nil)
    await waitUntil { !methods.value.isEmpty && snapshots.loadSnapshot("s1") != nil }
    await settle()
    #expect(snapshots.loadDraft("s1", nil) == nil)
    let expected = [
      "hello agent": "prompt.submit", "/status": "slash.exec", "/compress": "session.compress",
    ]
    #expect(methods.value.first == expected[text])
  }

  @Test func aQueuedSubmitRemovesTheDraft() {
    var chat = readyChat()
    chat.isSending = true
    let store = savedDraftStore("next, please", chat: chat)
    store.send(.composerSubmitted)
    #expect(store.queuedPrompts.map(\.text) == ["next, please"])
    #expect(snapshots.loadDraft("s1", nil) == nil)
  }

  @Test(arguments: ["", "  \n"])
  func emptyingTheComposerRemovesTheDraft(blank: String) {
    let store = savedDraftStore("never mind")
    store.send(.binding(.set(\.composerText, blank)))
    #expect(snapshots.loadDraft("s1", nil) == nil)
  }

  private func chatWithAttachment() -> ChatFeature.State {
    var chat = readyChat()
    chat.attachments = [ComposerAttachment(
      id: UUID(), kind: .image, filename: "a.png", mimeType: "image/png", data: Data([1])
    )]
    return chat
  }

  @Test func aLandedAttachmentSendRemovesTheDraft() async {
    let store = savedDraftStore("look at this", chat: chatWithAttachment())
    store.send(.composerSubmitted)
    // Still uploading: nothing is sent yet, so the text stays safe.
    #expect(snapshots.loadDraft("s1", nil) == "look at this")
    await waitUntil { store.attachments.isEmpty }
    #expect(snapshots.loadDraft("s1", nil) == nil)
  }

  @Test func aFailedAttachmentUploadKeepsTheDraft() async {
    let store = savedDraftStore("look at this", chat: chatWithAttachment()) { _, _ in
      throw GatewayError.server("too big")
    }
    store.send(.composerSubmitted)
    await waitUntil { store.errorBanner != nil }
    #expect(store.composerText == "look at this")
    #expect(snapshots.loadDraft("s1", nil) == "look at this")
  }

  // MARK: - 5. Keys

  @Test func draftsOfSessionsAndProfilesDoNotMix() {
    for (id, profile, text) in [
      ("s1", "work", "one, work"), ("s2", "work", "two, work"), ("s1", "home", "one, home"),
    ] {
      let store = chatStore(readyChat(id, profile: profile))
      store.send(.binding(.set(\.composerText, text)))
      store.send(.persistNow)
    }
    #expect(openChat("s1", profile: "work").composerText == "one, work")
    #expect(openChat("s2", profile: "work").composerText == "two, work")
    #expect(openChat("s1", profile: "home").composerText == "one, home")
    #expect(openChat("s1").composerText == "")

    snapshots.deleteDraft("s1", "work")
    #expect(openChat("s1", profile: "work").composerText == "")
    #expect(openChat("s1", profile: "home").composerText == "one, home")
  }

  @Test func aMissingProfileAndDefaultAreTheSame() {
    seed("saved without a name")
    #expect(openChat(profile: "default").composerText == "saved without a name")
    seed("saved as default", profile: "default")
    #expect(openChat(profile: nil).composerText == "saved as default")
    snapshots.deleteDraft("s1", "default")
    #expect(snapshots.loadDraft("s1", nil) == nil)
  }

  // MARK: - 6. New chats

  @Test func aNeverSavedNewChatStoresNoDraft() {
    // No session at all, and one whose session was created early but never prompted.
    for createdEarly in [false, true] {
      var chat = openChat(nil)
      if createdEarly {
        chat.liveSessionID = "live-new"
        chat.storedSessionID = "new"
        chat.awaitsFirstPersist = true
      }
      let store = chatStore(chat)
      store.send(.binding(.set(\.composerText, "not saved anywhere")))
      store.send(.persistNow)
      store.send(.persistSnapshotTick)
      #expect(snapshots.loadDraft("new", nil) == nil)
      #expect(snapshots.loadDraft("live-new", nil) == nil)
    }
  }

  /// The first send of a new chat while its attachments upload: `isSending` is set, but the
  /// server still has no row for the session.
  @Test func aNewChatsFirstUploadStoresNoDraft() {
    var chat = openChat(nil)
    chat.liveSessionID = "live-new"
    chat.storedSessionID = "new"
    chat.isSending = true
    chat.composerText = "with a photo"
    chatStore(chat).send(.persistNow)
    #expect(snapshots.loadDraft("new", nil) == nil)
  }

  // MARK: - 7. Delete and archive

  enum Origin: CaseIterable, Sendable { case list, archivedSheet, chatMenu }

  /// Deletes "s1" of profile "work" from `origin`, holds the reply, switches the list to the
  /// profile "other", then lets the server answer. "s1" has a draft in both profiles.
  private func delete(from origin: Origin, failing: Bool) async {
    seed("work draft", profile: "work")
    seed("other draft", profile: "other")
    let (reply, answer) = AsyncStream<Void>.makeStream()
    let deleted = LockIsolated<[String?]>([])
    let badgeUpdates = LockIsolated(0)

    let s1 = ChatID.test("s1", profile: "work")
    var state = AppFeature.State(home: home(profile: "work"))
    if origin == .archivedSheet {
      state.home?.archived = ArchivedSessionsFeature.State(
        connection: connection, profileName: "work"
      )
    }
    if origin == .chatMenu { state.liveChat = readyChat(profile: "work") }
    let store = appStore(state) {
      $0.hermesREST.deleteSession = { @Sendable _, _, profile in
        deleted.withValue { $0.append(profile) }
        for await _ in reply { break }
        if failing { throw RESTError.unreachable }
      }
      // Runs on every confirmed delete, in the same reduction that drops the draft.
      $0.push.setBadgeCount = { @Sendable _ in badgeUpdates.withValue { $0 += 1 } }
    }

    switch origin {
    case .list:
      store.send(.home(.deleteButtonTapped(id: s1)))
      store.send(.home(.confirmationDialog(.presented(.confirmDelete(id: s1)))))
    case .archivedSheet:
      store.send(.home(.archived(.presented(.delegate(.deleted(
        id: s1, session: Session(id: s1), index: 0
      ))))))
    case .chatMenu:
      store.send(.liveChat(.deleteButtonTapped))
      store.send(.liveChat(.confirmationDialog(.presented(.confirmDelete))))
    }
    await waitUntil { deleted.value == ["work"] }
    // Nothing is confirmed yet: the draft is still there.
    #expect(snapshots.loadDraft("s1", "work") == "work draft")
    store.send(.home(.profilePicked(SessionScope(serverID: .test, profileName: "other"))))
    #expect(store.home?.filter.profileName == "other")
    answer.yield()
    if failing {
      await waitUntil {
        store.home?.loadError != nil || store.liveChat?.errorBanner != nil
      }
    } else {
      await waitUntil { badgeUpdates.value == 1 }
    }
  }

  @Test(arguments: Origin.allCases)
  func aConfirmedDeleteRemovesTheDraftOfItsOwnProfile(origin: Origin) async {
    await delete(from: origin, failing: false)
    #expect(snapshots.loadDraft("s1", "work") == nil)
    #expect(snapshots.loadDraft("s1", "other") == "other draft")
  }

  @Test(arguments: Origin.allCases)
  func aFailedDeleteKeepsTheDraft(origin: Origin) async {
    await delete(from: origin, failing: true)
    #expect(snapshots.loadDraft("s1", "work") == "work draft")
  }

  /// Text typed since the last save, in the very chat that is deleted from the list: the slot
  /// is torn down without a flush when the delete starts, and the delete then fails.
  @Test func aFailedDeleteOfTheOpenChatKeepsItsUnsavedText() async {
    var chat = readyChat()
    chat.composerText = "typed a second ago"
    let store = appStore(AppFeature.State(home: home(), liveChat: chat, layout: .regular)) {
      $0.hermesREST.deleteSession = { @Sendable _, _, _ in throw RESTError.unreachable }
    }
    store.send(.home(.deleteButtonTapped(id: "s1")))
    store.send(.home(.confirmationDialog(.presented(.confirmDelete(id: "s1")))))
    await waitUntil { store.home?.loadError != nil }
    #expect(store.liveChat?.sessionKey == nil) // the slot moved on to a new chat
    #expect(snapshots.loadSnapshot("s1") == nil) // the cache stays wiped
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(store.liveChat?.composerText == "typed a second ago")
  }

  @Test func anArchiveKeepsTheDraft() async {
    var chat = readyChat()
    chat.composerText = "for later"
    let store = appStore(AppFeature.State(home: home(), liveChat: chat)) {
      $0.hermesREST.archive = { @Sendable _, _, _, _ in }
    }
    store.send(.liveChat(.archiveButtonTapped))
    store.send(.liveChat(.confirmationDialog(.presented(.confirmArchive))))
    await waitUntil { store.liveChat == nil }
    #expect(snapshots.loadDraft("s1", nil) == "for later")
  }

  // MARK: - 8. Sign-out

  enum SignOut: CaseIterable, Sendable { case settings, retryScreen, reauthQuit, differentUser }

  /// Every sign-out wipes the drafts and the cached chats, and the save that was already on
  /// its way (the app switcher flushed the chat a moment before) does not bring them back.
  @Test(arguments: SignOut.allCases)
  func everySignOutLeavesNothingBehind(path: SignOut) async {
    seed("another session's draft", "s2", profile: "work")
    snapshots.saveSnapshot("s1", ChatSnapshot(model: "m"))
    snapshots.saveSnapshot("s2", ChatSnapshot(model: "m"))

    var chat = readyChat()
    chat.composerText = "secret plans"
    var state = AppFeature.State(home: home(), liveChat: chat)
    switch path {
    case .settings:
      break
    case .retryScreen:
      state.connectionFailed = ConnectionFailedFeature.State(
        connection: connection, reason: .offline
      )
    case .reauthQuit, .differentUser:
      state.reauth = ReauthFeature.State(serverURL: connection.baseURL, method: .token)
    }
    // The late snapshot write is let through to the real guard; the spy only tells when it ran.
    let lateWrites = LockIsolated(0)
    var spy = snapshots
    spy.unlessWiped = { @Sendable [snapshots] server, since, write in
      snapshots.unlessWiped(server, since, write)
      lateWrites.withValue { $0 += 1 }
    }
    let store = appStore(state) { [spy] in $0.chatSnapshot = spy }
    if path == .settings { store.send(.home(.selectTab(.settings))) }

    store.send(.scenePhaseChanged(.inactive))
    #expect(snapshots.loadDraft("s1", nil) == "secret plans")
    switch path {
    case .settings:
      store.send(.home(.settings(.presented(
        .delegate(.server(connection, .removeServer))
      ))))
    case .retryScreen:
      store.send(.connectionFailed(.delegate(.logoutConfirmed)))
    case .reauthQuit:
      store.send(.reauth(.presented(.delegate(.quit))))
    case .differentUser:
      store.send(.reauth(.presented(.delegate(
        .reauthenticated(connection: connection, sameUser: false)
      ))))
    }
    #expect(store.liveChat == nil)
    store.send(.chatViewDisappeared) // the chat view leaves the screen after the fact
    #expect(lateWrites.value == 0) // still on its way at the wipe
    await waitUntil { lateWrites.value == 1 }
    await settle()

    for id in ["s1", "s2"] {
      #expect(snapshots.loadSnapshot(.test(id)) == nil)
      for profile in [nil, "work"] { #expect(snapshots.loadDraft(id, profile) == nil) }
    }
    #expect(openChat().composerText == "")
  }

  /// The steps a person would check by hand, over a database file: type, go back to the list,
  /// sign out in Settings, sign in again, open the same session.
  @Test func signingOutFromTheListAndBackInOpensAnEmptyChat() async throws {
    let file = try temporaryDatabase()
    defer { file.remove() }
    let disk = ChatSnapshotClient.backed(by: try ChatSnapshotStore(path: file.path))
    disk.saveSnapshot("s1", ChatSnapshot(model: "cached"))
    let store = appStore(AppFeature.State(home: home())) { $0.chatSnapshot = disk }

    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(store.liveChat?.model == "cached")
    type("secret plans", in: store)
    store.send(.path(.popFrom(id: store.path.ids[0])))
    store.send(.chatViewDisappeared)
    #expect(disk.loadDraft("s1", nil) == "secret plans") // there is something to leave behind

    store.send(.home(.selectTab(.settings)))
    store.send(.home(.settings(.presented(
        .delegate(.server(connection, .removeServer))
      ))))
    #expect(store.home == nil)
    await settle() // the pop's snapshot write may still be on its way

    store.send(.onboarding(.delegate(.connected(connection))))
    store.send(.home(.delegate(.openSession(Session(id: "s1")))))
    #expect(store.liveChat?.sessionKey == "s1")
    #expect(store.liveChat?.composerText == "")
    #expect(store.liveChat?.model == nil)

    // Not only in memory: the file holds nothing for the next user either.
    let relaunched = ChatSnapshotClient.backed(by: try ChatSnapshotStore(path: file.path))
    #expect(relaunched.loadDraft("s1", nil) == nil)
    #expect(relaunched.loadSnapshot("s1") == nil)
  }

  @Test func reauthAsTheSameUserKeepsTheDraftAndTheSnapshot() {
    seed("still mine")
    snapshots.saveSnapshot("s1", ChatSnapshot(model: "m"))
    var state = AppFeature.State(home: home())
    state.reauth = ReauthFeature.State(serverURL: connection.baseURL, method: .token)
    let store = appStore(state)
    store.send(.reauth(.presented(.delegate(
      .reauthenticated(connection: connection, sameUser: true)
    ))))
    #expect(snapshots.loadDraft("s1", nil) == "still mine")
    #expect(snapshots.loadSnapshot("s1")?.model == "m")
  }

  @Test func aWriteScheduledBeforeAWipeIsDropped() {
    let before = snapshots.wipeCount(.test)
    snapshots.unlessWiped(.test, before) { [snapshots] in snapshots.saveSnapshot("s1", ChatSnapshot()) }
    #expect(snapshots.loadSnapshot("s1") != nil)
    snapshots.wipeAll()
    snapshots.unlessWiped(.test, before) { [snapshots] in snapshots.saveSnapshot("s1", ChatSnapshot()) }
    #expect(snapshots.loadSnapshot("s1") == nil)
  }

  // MARK: - 8a. Sign-in after rejected credentials

  /// Who signs in after the server turned the stored credentials away.
  enum NextSignIn: CaseIterable, Sendable {
    case samePassword, otherPassword
    case sameOAuth, otherOAuth, unknownOAuth
    case changedToken, passwordAfterToken, tokenAfterOAuth
    case otherServer

    private static let server = URL(string: "http://mac.tailnet:9119")!

    private static func cookie(_ user: String) -> AuthSession {
      .cookie(CookieSession(cookies: [], username: user, provider: "basic"))
    }

    private static func bearer(_ user: String) -> AuthSession {
      .bearer(BearerSession(
        accessToken: "at", refreshToken: "rt", expiresAt: 1, provider: "nous", userID: user
      ))
    }

    var rejected: ServerConnection {
      switch self {
      case .samePassword, .otherPassword:
        ServerConnection(baseURL: Self.server, auth: Self.cookie("alice"))
      case .sameOAuth, .otherOAuth, .tokenAfterOAuth:
        ServerConnection(baseURL: Self.server, auth: Self.bearer("alice"))
      case .unknownOAuth:
        ServerConnection(baseURL: Self.server, auth: Self.bearer(""))
      case .changedToken, .passwordAfterToken, .otherServer:
        ServerConnection(baseURL: Self.server, token: "old")
      }
    }

    var next: ServerConnection {
      switch self {
      case .samePassword:
        // A typed name: case and spaces don't make another user (`isSameUser`).
        ServerConnection(baseURL: Self.server, auth: Self.cookie(" Alice"))
      case .otherPassword: ServerConnection(baseURL: Self.server, auth: Self.cookie("bob"))
      case .sameOAuth: ServerConnection(baseURL: Self.server, auth: Self.bearer("alice"))
      // An OAuth id is opaque: another case IS another user (`isSameBearerUser`).
      case .otherOAuth: ServerConnection(baseURL: Self.server, auth: Self.bearer("ALICE"))
      case .unknownOAuth: ServerConnection(baseURL: Self.server, auth: Self.bearer(""))
      case .changedToken, .tokenAfterOAuth: ServerConnection(baseURL: Self.server, token: "new")
      case .passwordAfterToken:
        ServerConnection(baseURL: Self.server, auth: Self.cookie("alice"))
      case .otherServer:
        ServerConnection(
          serverID: .other, baseURL: URL(string: "http://other.tailnet:9119")!, auth: .token("old")
        )
      }
    }

    var keepsTheStore: Bool {
      switch self {
      case .samePassword, .sameOAuth, .changedToken: true
      default: false
      }
    }
  }

  enum Rejection: CaseIterable, Sendable { case launch, retry }

  /// An app over a store with a draft and a cached chat, whose stored credentials the server
  /// has just rejected: it is on onboarding, and nothing is cleared yet (#62).
  private func rejectedStore(
    _ rejected: ServerConnection, at rejection: Rejection
  ) async -> StoreOf<AppFeature> {
    seed("secret plans")
    seed("in a profile", "s2", profile: "work")
    snapshots.saveSnapshot("s1", ChatSnapshot(model: "cached"))
    var state = AppFeature.State()
    if rejection == .retry {
      state.connectionFailed = ConnectionFailedFeature.State(
        connection: rejected, reason: .offline
      )
    }
    let store = appStore(state) {
      $0.keychain.loadSession = { @Sendable _ in .found(rejected.auth) }
      $0.preferences.saveServerURL(rejected.baseURL.absoluteString)
      $0.hermesREST.validateConnection = { @Sendable _ in throw RESTError.unauthorized }
      $0.serversHaveEveryChat()
    }
    switch rejection {
    case .launch: store.send(.task)
    case .retry: store.send(.connectionFailed(.retryTapped))
    }
    await waitUntil { store.rejectedConnection != nil }
    #expect(store.rootScreen == .onboarding)
    #expect(snapshots.loadDraft("s1", nil) == "secret plans")
    #expect(snapshots.loadSnapshot("s1") != nil)
    return store
  }

  @Test(arguments: Rejection.allCases, NextSignIn.allCases)
  func onlyTheSameUserFindsTheStoreAfterARejection(
    rejection: Rejection, signIn: NextSignIn
  ) async {
    let store = await rejectedStore(signIn.rejected, at: rejection)
    store.send(.onboarding(.delegate(.connected(signIn.next))))
    #expect(store.rejectedConnection == nil)

    let keeps = signIn.keepsTheStore
    #expect(snapshots.loadDraft("s1", nil) == (keeps ? "secret plans" : nil))
    #expect(snapshots.loadDraft("s2", "work") == (keeps ? "in a profile" : nil))
    #expect(snapshots.loadSnapshot("s1")?.model == (keeps ? "cached" : nil))
    // The rejected server is off the list after a sign-in to another one.
    let s1 = ChatID(serverID: signIn.next.serverID, profileName: nil, sessionID: "s1")
    store.send(.home(.delegate(.openSession(Session(id: s1)))))
    #expect(store.liveChat?.composerText == (keeps ? "secret plans" : ""))
    #expect(store.liveChat?.model == (keeps ? "cached" : nil))
  }

  /// A tap that arrived during the launch opens its session within the landing itself: the wipe
  /// has to come before it.
  @Test func aReplayedTapOpensAnEmptyChatForTheNextUser() async {
    let signIn = NextSignIn.otherPassword
    let store = await rejectedStore(signIn.rejected, at: .launch)
    store.send(.pushTapped(PushTap(sessionID: "s1")))
    store.send(.onboarding(.delegate(.connected(signIn.next))))
    await waitUntil { store.liveChat != nil }
    #expect(store.liveChat?.sessionKey == "s1")
    #expect(store.liveChat?.composerText == "")
    #expect(store.liveChat?.model == nil)
  }

  /// The remembered connection is for the next sign-in only: a sign-out drops it, whatever
  /// left it there.
  @Test(arguments: [SignOut.settings, .retryScreen, .reauthQuit])
  func aSignOutForgetsTheRejectedConnection(path: SignOut) {
    var state = AppFeature.State(home: home())
    state.rejectedConnection = connection
    switch path {
    case .retryScreen:
      state.connectionFailed = ConnectionFailedFeature.State(
        connection: connection, reason: .offline
      )
    default:
      state.reauth = ReauthFeature.State(serverURL: connection.baseURL, method: .token)
    }
    let store = appStore(state)
    switch path {
    case .settings: store.send(.home(.delegate(.removeServer(.test))))
    case .retryScreen: store.send(.connectionFailed(.delegate(.logoutConfirmed)))
    default: store.send(.reauth(.presented(.delegate(.quit))))
    }
    #expect(store.rejectedConnection == nil)
  }

  // MARK: - 8b. A profile is renamed or deleted

  private func row(_ id: String, _ profile: String) -> Session {
    Session(id: .test(id, profile: profile))
  }

  /// The list with rows of the custom profile "work", next to "home".
  private func profilesHome() -> SessionListFeature.State {
    var home = home(profile: "work")
    home.profiles = [
      Profile(name: "default", isDefault: true), Profile(name: "work"), Profile(name: "home"),
    ]
    home.settings = SettingsFeature.State(connection: connection)
    return home
  }

  /// What the server's page in Settings asks the list for once the user confirmed.
  private func ask(
    _ delegate: ServerPageFeature.Action.Delegate, in store: StoreOf<AppFeature>
  ) {
    store.send(.home(.settings(.presented(.delegate(.server(connection, delegate))))))
  }

  private func rename(in store: StoreOf<AppFeature>) {
    ask(.renameProfile(name: "work", newName: "office"), in: store)
  }

  private func deleteWork(in store: StoreOf<AppFeature>) {
    ask(.deleteProfile(name: "work"), in: store)
  }

  @Test func aRenamedProfileKeepsItsDrafts() async {
    seed("another session", "s2", profile: "work")
    seed("another profile", "s2", profile: "home")
    let store = appStore(AppFeature.State(home: profilesHome())) {
      $0.hermesProfiles.rename = { @Sendable _, _, _ in }
    }
    store.send(.home(.delegate(.openSession(row("s1", "work")))))
    type("half a thought", in: store)
    store.send(.path(.popFrom(id: store.path.ids[0])))
    store.send(.chatViewDisappeared)
    #expect(snapshots.loadDraft("s1", "work") == "half a thought")

    rename(in: store)
    await waitUntil { snapshots.loadDraft("s1", "office") != nil }
    store.send(.home(.delegate(.openSession(row("s1", "office")))))
    #expect(store.liveChat?.profileName == "office")
    #expect(store.liveChat?.composerText == "half a thought")
    #expect(snapshots.loadDraft("s2", "office") == "another session")
    for id in ["s1", "s2"] { #expect(snapshots.loadDraft(id, "work") == nil) }
    #expect(snapshots.loadDraft("s2", "home") == "another profile")
  }

  @Test func aLiveChatSavesUnderTheNewProfileName() async {
    let chat = readyChat(profile: "work")
    let store = appStore(
      AppFeature.State(home: profilesHome(), liveChat: chat, layout: .regular)
    ) {
      $0.hermesProfiles.rename = { @Sendable _, _, _ in }
    }
    type("before", in: store)
    store.send(.liveChat(.persistNow))
    rename(in: store)
    await waitUntil { store.liveChat?.profileName == "office" }
    #expect(store.liveChat?.composerText == "before")
    type("before and after", in: store)
    store.send(.liveChat(.persistNow))
    #expect(snapshots.loadDraft("s1", "office") == "before and after")
    #expect(snapshots.loadDraft("s1", "work") == nil)
  }

  /// A store on "work" whose rename request waits for `answer`: `nil` confirms it, an error
  /// refuses it.
  private func heldRenameStore() -> (
    store: StoreOf<AppFeature>, answer: AsyncStream<RESTError?>.Continuation
  ) {
    let (reply, answer) = AsyncStream<RESTError?>.makeStream()
    let store = appStore(AppFeature.State(home: profilesHome())) {
      $0.hermesProfiles.rename = { @Sendable _, _, _ in
        for await error in reply {
          if let error { throw error }
          return
        }
      }
    }
    return (store, answer)
  }

  /// The new name can belong to another profile (that is why the server refuses it), so a draft
  /// already stored under it must not change.
  @Test(arguments: [nil, "of the real office"])
  func textTypedDuringARenameThatFailsIsStillThere(officeDraft: String?) async {
    seed("older", profile: "work")
    if let officeDraft { seed(officeDraft, profile: "office") }
    let (store, answer) = heldRenameStore()
    rename(in: store)
    store.send(.home(.delegate(.openSession(row("s1", "work")))))
    #expect(store.liveChat?.profileName == "work")
    #expect(store.liveChat?.composerText == "older")
    type("older, and a new thought", in: store)

    answer.yield(.server(status: 409))
    await waitUntil { store.home?.loadError != nil }
    store.send(.path(.popFrom(id: store.path.ids[0])))
    store.send(.chatViewDisappeared)
    #expect(store.liveChat == nil)
    store.send(.home(.delegate(.openSession(row("s1", "work")))))
    #expect(store.liveChat?.profileName == "work")
    #expect(store.liveChat?.composerText == "older, and a new thought")
    #expect(snapshots.loadDraft("s1", "work") == "older, and a new thought")
    #expect(snapshots.loadDraft("s1", "office") == officeDraft)
  }

  @Test func textTypedDuringARenameThatSucceedsMovesToTheNewName() async {
    seed("older", profile: "work")
    let (store, answer) = heldRenameStore()
    rename(in: store)
    store.send(.home(.delegate(.openSession(row("s1", "work")))))
    type("older, and a new thought", in: store)

    answer.yield(nil)
    await waitUntil { store.liveChat?.profileName == "office" }
    store.send(.path(.popFrom(id: store.path.ids[0])))
    store.send(.chatViewDisappeared)
    #expect(store.liveChat == nil)
    store.send(.home(.delegate(.openSession(row("s1", "office")))))
    #expect(store.liveChat?.profileName == "office")
    #expect(store.liveChat?.composerText == "older, and a new thought")
    #expect(snapshots.loadDraft("s1", "office") == "older, and a new thought")
    #expect(snapshots.loadDraft("s1", "work") == nil)
  }

  /// A profile refresh can bring the new name before the rename's own reply. A session opened
  /// under it found no draft; its next save must not erase the one that moves in.
  @Test func aChatOpenedUnderTheNewNameBeforeTheReplyGetsItsDraft() async {
    seed("half a thought", profile: "work")
    let (store, answer) = heldRenameStore()
    rename(in: store)
    store.send(.home(.profilesResponse(.success([
      Profile(name: "default", isDefault: true), Profile(name: "office"), Profile(name: "home"),
    ]))))
    store.send(.home(.delegate(.openSession(row("s1", "office")))))
    #expect(store.liveChat?.profileName == "office")
    #expect(store.liveChat?.composerText == "")
    answer.yield(nil)
    await waitUntil { store.liveChat?.composerText == "half a thought" }
    store.send(.liveChat(.persistNow))
    #expect(snapshots.loadDraft("s1", "office") == "half a thought")
    #expect(snapshots.loadDraft("s1", "work") == nil)
  }

  @Test func aFailedRenameLeavesTheDraftsUnderTheOldName() async {
    seed("another session", "s2", profile: "work")
    let store = appStore(
      AppFeature.State(home: profilesHome(), liveChat: readyChat(profile: "work"))
    ) {
      $0.hermesProfiles.rename = { @Sendable _, _, _ in throw RESTError.unreachable }
    }
    type("half a thought", in: store)
    rename(in: store)
    await waitUntil { store.home?.loadError != nil }
    store.send(.liveChat(.persistNow))
    #expect(snapshots.loadDraft("s1", "work") == "half a thought")
    #expect(snapshots.loadDraft("s2", "work") == "another session")
    for id in ["s1", "s2"] { #expect(snapshots.loadDraft(id, "office") == nil) }
  }

  @Test func movingDraftsKeepsTheNewerOfTwo() {
    let t1 = t0.addingTimeInterval(1)
    snapshots.saveDraft("s1", "work", "newer, work", t1)
    snapshots.saveDraft("s1", "office", "older, office", t0)
    snapshots.saveDraft("s2", "work", "older, work", t0)
    snapshots.saveDraft("s2", "office", "newer, office", t1)
    snapshots.saveDraft("s3", "office", "only office", t0)
    snapshots.moveProfile(.test, "work", "office")
    #expect(snapshots.loadDraft("s1", "office") == "newer, work")
    #expect(snapshots.loadDraft("s2", "office") == "newer, office")
    #expect(snapshots.loadDraft("s3", "office") == "only office")
    for id in ["s1", "s2"] { #expect(snapshots.loadDraft(id, "work") == nil) }

    snapshots.moveProfile(.test, "office", "office") // the same name moves nothing
    #expect(snapshots.loadDraft("s1", "office") == "newer, work")
  }

  /// The live chat of the deleted profile stays on screen in regular width, with its text.
  @Test func aConfirmedProfileDeleteRemovesOnlyItsDrafts() async {
    seed("another session", "s2", profile: "work")
    seed("another profile", profile: "home")
    seed("the default one", "s3")
    let store = appStore(AppFeature.State(
      home: profilesHome(), liveChat: readyChat(profile: "work"), layout: .regular
    )) {
      $0.hermesProfiles.delete = { @Sendable _, _ in }
    }
    type("half a thought", in: store)
    store.send(.liveChat(.persistNow))
    #expect(snapshots.loadDraft("s1", "work") == "half a thought")

    deleteWork(in: store)
    await waitUntil { snapshots.loadDraft("s2", "work") == nil }
    type("still typing", in: store)
    store.send(.liveChat(.persistNow))
    store.send(.home(.delegate(.openSession(Session(id: "s3"))))) // the teardown saves too
    #expect(store.liveChat?.profileName == "default")
    #expect(store.liveChat?.composerText == "the default one")
    #expect(snapshots.loadDraft("s1", "work") == nil)
    #expect(snapshots.loadDraft("s1", "home") == "another profile")

    // The next chat is another profile's: it saves as usual.
    type("the default one, longer", in: store)
    store.send(.liveChat(.persistNow))
    #expect(snapshots.loadDraft("s3", nil) == "the default one, longer")
  }

  @Test func aFailedProfileDeleteRemovesNothing() async {
    seed("another session", "s2", profile: "work")
    let store = appStore(
      AppFeature.State(home: profilesHome(), liveChat: readyChat(profile: "work"))
    ) {
      $0.hermesProfiles.delete = { @Sendable _, _ in throw RESTError.unreachable }
    }
    type("half a thought", in: store)
    deleteWork(in: store)
    await waitUntil { store.home?.loadError != nil }
    store.send(.liveChat(.persistNow))
    #expect(snapshots.loadDraft("s1", "work") == "half a thought")
    #expect(snapshots.loadDraft("s2", "work") == "another session")
  }

  // MARK: - 9. Caps

  @Test func cachedSessionsNeverEvictADraft() {
    seed("oldest of all", "draft")
    snapshots.saveSnapshot("draft", ChatSnapshot(updatedAt: t0))
    for n in 1...(ChatSnapshotStore.maxSessions + 5) {
      snapshots.saveSnapshot("s\(n)", ChatSnapshot(updatedAt: t0.addingTimeInterval(Double(n))))
    }
    #expect(snapshots.loadSnapshot("draft") == nil) // the session was evicted
    #expect(snapshots.loadDraft("draft", nil) == "oldest of all")
  }

  @Test func onlyTheNewestDraftsAreKept() {
    #expect(ChatSnapshotStore.maxDrafts == 200)
    // Saved newest first, so the order of the saves can't stand in for the update time.
    for n in (1...203).reversed() {
      snapshots.saveDraft("s\(n)", nil, "text \(n)", t0.addingTimeInterval(Double(n)))
    }
    for n in 1...3 { #expect(snapshots.loadDraft("s\(n)", nil) == nil) }
    #expect(snapshots.loadDraft("s4", nil) == "text 4")
    #expect(snapshots.loadDraft("s203", nil) == "text 203")
  }

  // MARK: - 10. The session id changes

  @Test func aHydrateToAnotherStoredIDMovesTheDraft() {
    let store = savedDraftStore("carry me", chat: readyChat())
    store.send(.activateResult(.success(ActivateResponse(
      sessionID: "live-new", storedSessionID: "s1-next"
    ))))
    #expect(store.sessionKey == "s1-next")
    #expect(store.composerText == "carry me")
    #expect(snapshots.loadDraft("s1-next", nil) == "carry me")
    #expect(snapshots.loadDraft("s1", nil) == nil)
  }

  @Test func aSelfHealToAnotherStoredIDMovesTheDraft() async {
    var chat = readyChat()
    chat.modelPicker = ModelPickerFeature.State(sessionID: "live-s1")
    let store = savedDraftStore("carry me", chat: chat) { method, params in
      switch method {
      case "config.set" where params["session_id"]?.stringValue == "live-s1":
        throw GatewayError.server("session not found")
      case "session.resume":
        return .object([
          "session_id": .string("live-new"), "stored_session_id": .string("s1-next"),
          "messages": .array([]),
        ])
      default:
        return .object([:])
      }
    }
    store.send(.pickReasoning("high"))
    await waitUntil { store.sessionKey == "s1-next" }
    #expect(store.composerText == "carry me")
    #expect(snapshots.loadDraft("s1-next", nil) == "carry me")
    #expect(snapshots.loadDraft("s1", nil) == nil)
  }

  /// An old row can resume into a session that has a draft of its own. A blank composer takes
  /// it in; the next save would erase it otherwise.
  @Test func aBlankComposerTakesInTheNewSessionsOwnDraft() {
    seed("already there", "s1-next")
    let store = chatStore(readyChat())
    store.send(.activateResult(.success(ActivateResponse(
      sessionID: "live-new", storedSessionID: "s1-next"
    ))))
    #expect(store.composerText == "already there")
    store.send(.persistNow)
    #expect(snapshots.loadDraft("s1-next", nil) == "already there")
  }
}
