import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

extension ChatFeature.State {
  /// The chat with one more new-chat focus request (#187) — what a deliberate "New session"
  /// seats. Shared by every exhaustive test that seats one.
  func requestingComposerFocus() -> Self {
    var chat = self
    chat.requestComposerFocus()
    return chat
  }
}

/// New-chat composer focus (#187): only a DELIBERATE new, empty chat ("New session", a plain
/// new-chat App Intent) carries a `composerFocusToken`; every other way a chat appears — an
/// open, a push tap, a widget row, any regular-width detail seat, a profile reseat, a
/// launch-action intent, an intent under re-auth, a prefilled chat — leaves it nil.
@MainActor
struct ComposerFocusTests {
  private let connection = ServerConnection(
    baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok"
  )

  private var reauth: ReauthFeature.State {
    ReauthFeature.State(serverURL: URL(string: "http://mac.tailnet:9119")!, method: .token)
  }

  // MARK: Focused

  @Test func newSessionOnAnEmptySlotInCompactFocuses() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    }

    await store.send(.home(.delegate(.createSession(initialComposerText: nil)))) {
      $0.liveChat = ChatFeature.State(connection: self.connection, profileName: nil)
        .requestingComposerFocus()
      $0.path = StackState([ChatScreen.State(sessionKey: nil)])
    }
    #expect(store.state.liveChat?.composerFocusToken == 1)
  }

  /// Regular width over an occupied slot: the request rides the replacement through the
  /// teardown → clear → fill chain.
  @Test func newSessionOverAnOccupiedRegularSlotFocusesTheRefill() async {
    var chat = ChatFeature.State(connection: connection, resumeStoredID: "s1")
    chat.liveSessionID = "live1"
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(connection: connection), liveChat: chat, layout: .regular
      )
    ) {
      AppFeature()
    } withDependencies: {
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.chatSnapshot = .inMemory()
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
    }

    await store.send(.home(.delegate(.createSession(initialComposerText: nil))))
    await store.receive(\.liveChat.persistNow)
    await store.receive(\.liveChat.teardown)
    await store.receive(\.clearLiveChat) {
      $0.liveChat = nil
    }
    await store.receive(\.fillLiveChat) {
      $0.liveChat = ChatFeature.State(connection: self.connection, profileName: nil)
        .requestingComposerFocus()
      $0.slotGeneration = 1
    }
    await store.receive(\.liveChat.task) {
      $0.liveChat?.isOnScreen = true
      $0.liveChat?.hasStarted = true
    }
    #expect(store.state.liveChat?.composerFocusToken == 1)
    await store.send(.liveChat(.teardown)) {
      $0.liveChat?.composerFocusRequest = nil
    }
  }

  /// The reusable regular seat is kept (no redial) but still focuses — and a second tap gets
  /// a value the composer has not seen, so it focuses again.
  @Test func newSessionOnAReusableRegularSeatFocusesWithAFreshValueEachTap() async {
    var seat = ChatFeature.State(connection: connection, profileName: nil)
    seat.liveSessionID = "live-new"
    seat.awaitsFirstPersist = true
    seat.status = .ready
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(connection: connection), liveChat: seat, layout: .regular
      )
    ) {
      AppFeature()
    }

    await store.send(.home(.delegate(.createSession(initialComposerText: nil)))) {
      $0.liveChat?.requestComposerFocus()
    }
    let first = store.state.liveChat?.composerFocusToken
    #expect(first != nil)

    // The composer reports it acted on the first one, then the user taps New again.
    await store.send(.liveChat(.composerFocusRequestHandled(token: first!))) {
      $0.liveChat?.composerFocusRequest = nil
    }
    await store.send(.home(.delegate(.createSession(initialComposerText: nil)))) {
      $0.liveChat?.requestComposerFocus()
    }
    let second = store.state.liveChat?.composerFocusToken
    #expect(second != nil)
    #expect(second != first)
  }

  @Test func plainNewChatIntentFocuses() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    }

    await store.send(.launchIntentReceived(.newChat)) {
      $0.liveChat = ChatFeature.State(connection: self.connection, profileName: nil)
        .requestingComposerFocus()
      $0.path = StackState([ChatScreen.State(sessionKey: nil)])
    }
    #expect(store.state.liveChat?.composerFocusToken != nil)
  }

  /// The pre-home stash replayed by `landOnHome` judges focus the same way.
  @Test func plainNewChatIntentReplayedOnLandingFocuses() async {
    let store = TestStore(initialState: AppFeature.State()) {
      AppFeature()
    }

    await store.send(.launchIntentReceived(.newChat)) {
      $0.pendingLaunchIntent = .newChat
    }
    await store.send(.onboarding(.delegate(.connected(connection)))) {
      $0.home = SessionListFeature.State(connection: self.connection)
      $0.pendingLaunchIntent = nil
      $0.liveChat = ChatFeature.State(connection: self.connection, profileName: nil)
        .requestingComposerFocus()
      $0.path = StackState([ChatScreen.State(sessionKey: nil)])
    }
    #expect(store.state.liveChat?.composerFocusToken != nil)
  }

  // MARK: Not focused

  @Test func openingASessionFromTheListDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    }

    await store.send(.home(.delegate(.openSession(Session(id: "s1", title: "T"))))) {
      $0.liveChat = ChatFeature.State(
        connection: self.connection, resumeStoredID: "s1", profileName: nil, title: "T"
      )
      $0.path.append(ChatScreen.State(sessionKey: "s1"))
    }
    #expect(store.state.liveChat?.composerFocusRequest == nil)
    #expect(store.state.liveChat?.composerFocusToken == nil)
  }

  @Test func pushTapDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    } withDependencies: {
      $0.push = PushClient.inMemory().client
      $0.serversHaveEveryChat()
    }
    store.exhaustivity = .off

    await store.send(.pushTapped(PushTap(sessionID: "s1")))
    await store.receive(\.home.delegate.openSession)
    #expect(store.state.liveChat?.storedSessionID == "s1")
    #expect(store.state.liveChat?.composerFocusRequest == nil)
  }

  @Test func widgetOpenSessionDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    } withDependencies: {
      $0.push = PushClient.inMemory().client
      $0.serversHaveEveryChat()
    }
    store.exhaustivity = .off

    await store.send(.launchIntentReceived(.openSession(id: "s1", profile: nil)))
    await store.receive(\.home.delegate.openSession)
    #expect(store.state.liveChat?.storedSessionID == "s1")
    #expect(store.state.liveChat?.composerFocusRequest == nil)
  }

  /// Landing on the list in regular seats the detail column — not a request from the user.
  @Test func regularLandingFillDoesNotFocus() async {
    let store = TestStore(initialState: AppFeature.State(layout: .regular)) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.onboarding(.delegate(.connected(connection))))
    #expect(store.state.liveChat?.isPristineNewChat == true)
    #expect(store.state.liveChat?.composerFocusRequest == nil)
  }

  @Test func wideningFillDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    }
    store.exhaustivity = .off

    await store.send(.layoutChanged(.regular))
    #expect(store.state.liveChat?.isPristineNewChat == true)
    #expect(store.state.liveChat?.composerFocusRequest == nil)
  }

  @Test func archiveRefillDoesNotFocus() async {
    var chat = ChatFeature.State(connection: connection, resumeStoredID: "s1")
    chat.liveSessionID = "live1"
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(connection: connection, sessions: [Session(id: "s1")]),
        liveChat: chat,
        layout: .regular
      )
    ) {
      AppFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesREST.archive = { @Sendable _, _, _, _ in }
      $0.chatSnapshot = .inMemory()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
    }
    store.exhaustivity = .off

    await store.send(.home(.archiveButtonTapped(id: "s1")))
    await store.send(.home(.confirmationDialog(.presented(.confirmArchive(id: "s1")))))
    await store.receive(\.home.delegate.sessionArchived)
    await store.receive(\.fillLiveChat)
    await store.receive(\.liveChat.task)
    #expect(store.state.liveChat?.isPristineNewChat == true)
    #expect(store.state.liveChat?.composerFocusRequest == nil)
    await store.send(.liveChat(.teardown))
    await store.finish()
  }

  @Test func deleteRefillDoesNotFocus() async {
    var chat = ChatFeature.State(connection: connection, resumeStoredID: "s1")
    chat.liveSessionID = "live1"
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(connection: connection, sessions: [Session(id: "s1")]),
        liveChat: chat,
        layout: .regular
      )
    ) {
      AppFeature()
    } withDependencies: {
      $0.preferences = .inMemory()
      $0.hermesREST.deleteSession = { @Sendable _, _, _ in }
      $0.chatSnapshot = .inMemory()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
    }
    store.exhaustivity = .off

    await store.send(.home(.deleteButtonTapped(id: "s1")))
    await store.send(.home(.confirmationDialog(.presented(.confirmDelete(id: "s1")))))
    await store.receive(\.home.delegate.sessionDeleted)
    await store.receive(\.fillLiveChat)
    await store.receive(\.liveChat.task)
    #expect(store.state.liveChat?.isPristineNewChat == true)
    #expect(store.state.liveChat?.composerFocusRequest == nil)
    await store.send(.liveChat(.teardown))
    await store.finish()
  }

  /// A switch of the profile (#63) replaces the chat under the same composer view: the request
  /// that view has already handled stays the same value, so the keyboard does not rise again.
  @Test func switchingTheProfileDoesNotFocusAgain() async {
    var seat = ChatFeature.State(connection: connection, profileName: nil)
    seat.liveSessionID = "live-new"
    seat.awaitsFirstPersist = true
    seat.storedSessionID = "20260610_seat"
    seat.status = .ready
    seat.hasHydrated = true
    seat.requestComposerFocus()
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(
          connection: connection,
          profiles: [Profile(name: "default", isDefault: true), Profile(name: "work")],
          profilesSupported: true
        ),
        liveChat: seat,
        layout: .regular
      )
    ) {
      AppFeature()
    } withDependencies: {
      $0.continuousClock = ImmediateClock()
      $0.date = .constant(Date(timeIntervalSince1970: 0))
      $0.preferences = .inMemory()
      $0.chatSnapshot = .inMemory()
      $0.push = PushClient.inMemory().client
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
      $0.hermesREST.cronJobs = { @Sendable _, _ in throw RESTError.notFound }
      $0.hermesProfiles.sessions = { @Sendable _, _, _, _, _, _, _ in [] }
    }
    store.exhaustivity = .off(showSkippedAssertions: false)

    let handled = store.state.liveChat?.composerFocusToken
    #expect(handled == 1)
    await store.send(.liveChat(.newChatProfileTapped(name: "work")))
    await store.receive(\.switchLiveChat)
    await store.receive(\.liveChat.task)
    #expect(store.state.liveChat?.profileName == "work")
    #expect(store.state.liveChat?.composerFocusToken == handled)
    await store.send(.liveChat(.teardown))
  }

  /// Judged on the intent: a launch action (here dictation) never focuses — the mic, camera
  /// or picker is the point of that intent.
  @Test func launchActionIntentDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    }

    await store.send(.launchIntentReceived(.newChatWithDictation)) {
      var chat = ChatFeature.State(connection: self.connection, profileName: nil)
      chat.pendingLaunchAction = .dictation
      $0.liveChat = chat
      $0.path = StackState([ChatScreen.State(sessionKey: nil)])
    }
    #expect(store.state.liveChat?.composerFocusToken == nil)
  }

  /// A launch-action intent that REUSES a seat withdraws a request left pending by a
  /// prefilled "Ask agent" chat: clearing the draft makes the chat pristine, and the stale
  /// request must not then raise the keyboard over the camera (compact).
  @Test func launchActionIntentOnAReusedAskAgentSeatDoesNotFocusInCompact() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.attachmentPicker.capturePhoto = { @Sendable in PickedBatch() }
    }
    store.exhaustivity = .off

    await store.send(
      .home(.delegate(.createSession(initialComposerText: PushSetup.installPrompt)))
    )
    #expect(store.state.liveChat?.composerFocusRequest != nil)
    #expect(store.state.liveChat?.composerFocusToken == nil)

    await store.send(.launchIntentReceived(.newChatWithCamera))
    await store.finish()
    #expect(store.state.liveChat?.composerText == "")
    #expect(store.state.liveChat?.isPristineNewChat == true)
    #expect(store.state.liveChat?.composerFocusRequest == nil)
    #expect(store.state.liveChat?.composerFocusToken == nil)
  }

  /// Same rule on the regular-width detail seat, with photos.
  @Test func launchActionIntentOnAReusedAskAgentSeatDoesNotFocusInRegular() async {
    var seat = ChatFeature.State(
      connection: connection, profileName: nil, composerText: PushSetup.installPrompt
    ).requestingComposerFocus()
    seat.liveSessionID = "live-new"
    seat.awaitsFirstPersist = true
    seat.status = .ready
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(connection: connection), liveChat: seat, layout: .regular
      )
    ) {
      AppFeature()
    } withDependencies: {
      $0.uuid = .incrementing
      $0.attachmentPicker.pickPhotos = { @Sendable in PickedBatch() }
    }
    store.exhaustivity = .off
    #expect(store.state.liveChat?.composerFocusToken == nil)

    await store.send(.launchIntentReceived(.newChatWithPhotos))
    await store.finish()
    #expect(store.state.liveChat?.liveSessionID == "live-new")
    #expect(store.state.liveChat?.composerText == "")
    #expect(store.state.liveChat?.composerFocusRequest == nil)
    #expect(store.state.liveChat?.composerFocusToken == nil)
  }

  /// Behind the re-auth modal the chat seats but never raises a keyboard the user can't use.
  @Test func intentUnderReauthDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(
        home: SessionListFeature.State(connection: connection), reauth: reauth
      )
    ) {
      AppFeature()
    }

    await store.send(.launchIntentReceived(.newChat)) {
      $0.liveChat = ChatFeature.State(connection: self.connection, profileName: nil)
      $0.path = StackState([ChatScreen.State(sessionKey: nil)])
    }
    #expect(store.state.liveChat?.composerFocusToken == nil)
  }

  /// Push card "Ask agent": the composer is prefilled, so the chat is not pristine and the
  /// token stays nil even though "New session" requested focus.
  @Test func prefilledAskAgentChatDoesNotFocus() async {
    let store = TestStore(
      initialState: AppFeature.State(home: SessionListFeature.State(connection: connection))
    ) {
      AppFeature()
    }

    await store.send(
      .home(.delegate(.createSession(initialComposerText: PushSetup.installPrompt)))
    ) {
      $0.liveChat = ChatFeature.State(
        connection: self.connection, profileName: nil, composerText: PushSetup.installPrompt
      ).requestingComposerFocus()
      $0.path = StackState([ChatScreen.State(sessionKey: nil)])
    }
    #expect(store.state.liveChat?.isPristineNewChat == false)
    #expect(store.state.liveChat?.composerFocusToken == nil)
  }

  // MARK: ChatFeature request lifecycle

  @Test func freshStateHasNoRequest() {
    let chat = ChatFeature.State(connection: connection)
    #expect(chat.composerFocusRequest == nil)
    #expect(chat.composerFocusToken == nil)
  }

  @Test func raisingACardClearsTheRequest() {
    var chat = ChatFeature.State(connection: connection).requestingComposerFocus()
    #expect(chat.composerFocusToken == 1)
    chat.present(.approval(ApprovalRequest(command: "rm foo")))
    #expect(chat.composerFocusRequest == nil)
    #expect(chat.composerFocusToken == nil)
  }

  /// The gate itself: a request standing alongside a card is withheld from the view.
  @Test func tokenIsNilWhileACardStands() {
    var chat = ChatFeature.State(connection: connection)
    chat.present(.approval(ApprovalRequest(command: "rm foo")))
    chat.requestComposerFocus()
    #expect(chat.composerFocusRequest != nil)
    #expect(chat.composerFocusToken == nil)
    chat.pendingInteraction = nil
    #expect(chat.composerFocusToken == chat.composerFocusRequest)
  }

  @Test func handledClearsAMatchingTokenAndIgnoresAStaleOne() async {
    var chat = ChatFeature.State(connection: connection)
    chat.requestComposerFocus() // 1, handled by an earlier view pass…
    chat.requestComposerFocus() // …superseded by 2 before its report landed
    let store = TestStore(initialState: chat) {
      ChatFeature()
    }

    await store.send(.composerFocusRequestHandled(token: 1)) // stale: no change
    #expect(store.state.composerFocusRequest == 2)
    await store.send(.composerFocusRequestHandled(token: 2)) {
      $0.composerFocusRequest = nil
    }
    // The counter is never reset: the next request is a value never seen before.
    var next = store.state
    next.requestComposerFocus()
    #expect(next.composerFocusRequest == 3)
  }

  @Test func teardownLeavesNoRequest() async {
    let store = TestStore(
      initialState: ChatFeature.State(connection: connection).requestingComposerFocus()
    ) {
      ChatFeature()
    }

    await store.send(.teardown) {
      $0.composerFocusRequest = nil
    }
  }
}
