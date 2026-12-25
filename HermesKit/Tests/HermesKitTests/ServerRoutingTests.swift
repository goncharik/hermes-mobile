import ComposableArchitecture
import Foundation
import HermesWidgetKit
import Testing

@testable import HermesKit

/// Pushes and links with several servers (#63): each server gets the push registration, and a tap
/// finds its chat on the server and in the profile that has it. See `TwoServerPhone`.
@MainActor
struct ServerRoutingTests {
  private typealias Phone = TwoServerPhone

  private let phone: TwoServerPhone

  init() throws { phone = try TwoServerPhone() }

  private static let deleted = ChatLookupStatus.notFound("Chat not found. It may have been deleted.")

  /// The requests of the last lookup, by the server and profile they went to.
  private var asked: Set<SessionScope> { Set(phone.agents.scopes(of: "lookup")) }

  private func waitForAnswer(_ store: StoreOf<AppFeature>) async {
    await waitUntil { store.home?.chatLookup != nil && store.home?.chatLookup != .looking }
  }

  private func waitForChat(_ store: StoreOf<AppFeature>, _ id: ChatID) async {
    await waitUntil { store.liveChat?.chatID == id }
    #expect(store.path.map(\.sessionKey) == [id.sessionID])
    #expect(store.liveChat?.connection.serverID == id.serverID)
    #expect(store.home?.chatLookup == nil)
  }

  // MARK: Push registration

  @Test func pushRegistersWithEveryServer() async {
    phone.agents.pushServers.setValue([.test, .other])
    let store = await phone.launchedApp()
    func registered(_ token: String) -> Set<ServerID> {
      Set(phone.agents.calls.value.filter { $0.name == "register" && $0.item == token }.map(\.scope.serverID))
    }
    await waitUntil { store.home?.pushToken == .requested }
    // The token stream opens right after; until then nothing takes a token.
    await waitUntil {
      if registered("one").isEmpty { phone.push.emit(token: "one") }
      return registered("one") == [.test, .other]
    }
    #expect(phone.preferences.loadPushDeviceToken() == "one")

    phone.push.emit(token: "two")
    await waitUntil { registered("two") == [.test, .other] }
    #expect(phone.agents.calls.value.count { $0.name == "register" && $0.item == "two" } == 2)
    #expect(store.home?.servers.map(\.pushAvailable) == [true, true])
  }

  /// Whether push is available is a fact of one server: a missing plugin on one takes nothing from
  /// the other.
  @Test func aServerWithoutThePluginDoesNotTurnPushOffForTheOther() async {
    phone.agents.pushServers.setValue([.test])
    let store = await phone.launchedApp {
      $0.hermesREST.pushPluginStatus = { @Sendable connection in
        connection.serverID == .test ? .ready : .notReady
      }
    }
    await waitUntil { store.home?.servers[id: .other]?.pushAvailable == false }
    #expect(store.home?.servers[id: .test]?.pushAvailable == true)
    #expect(store.home?.pushInstallServerName == "Work")
  }

  // MARK: Taps

  @Test func aTapOpensTheRightServerAndProfile() async {
    phone.agents.unlisted.setValue([
      Phone.workCoder: [Phone.chat("far", Phone.workCoder, minutesAgo: 500)],
    ])
    let store = await phone.launchedApp()

    // A loaded chat opens at once, no server is asked.
    store.send(.pushTapped(PushTap(sessionID: "c", type: "complete")))
    await waitForChat(store, Phone.id("c", Phone.workCoder))
    #expect(store.liveChat?.profileName == "coder")
    #expect(asked.isEmpty)

    // Another one is asked for on every server, in each profile.
    store.send(.pushTapped(PushTap(sessionID: "far", type: "complete")))
    #expect(store.home?.chatLookup == .looking)
    #expect(store.liveChat?.chatID == Phone.id("c", Phone.workCoder)) // stays until the answer
    await waitForChat(store, Phone.id("far", Phone.workCoder))
    #expect(store.liveChat?.profileName == "coder")
    #expect(asked.isSubset(of: [
      Phone.homeDefault, Phone.homeFamily, Phone.workDefault, Phone.workCoder,
    ]))
    #expect(asked.contains(Phone.workCoder))
    #expect(!phone.sent.value.contains("session.create"))
    #expect(store.home?.filter == .all)
  }

  @Test(arguments: [AppFeature.Layout.compact, .regular])
  func aColdLaunchTapOpensTheRightServer(layout: AppFeature.Layout) async {
    phone.agents.unlisted.setValue([
      Phone.workCoder: [Phone.chat("far", Phone.workCoder, minutesAgo: 500)],
    ])
    let store = phone.app(AppFeature.State(layout: layout))
    store.send(.pushTapped(PushTap(sessionID: "far", type: "approval")))
    #expect(store.pendingPushTap != nil)
    await waitUntil { phone.push.badgeCount == 1 }
    store.send(.task)
    await waitUntil { store.liveChat?.chatID == Phone.id("far", Phone.workCoder) }
    #expect(store.liveChat?.connection.serverID == .other)
    #expect(store.liveChat?.expectsPendingApproval == true)
    #expect(store.path.count == (layout == .compact ? 1 : 0))
    #expect(store.pendingPushTap == nil)
    #expect(store.pendingApprovalSessionIDs.isEmpty)
    await waitUntil { phone.push.badgeCount == 0 }
    #expect(!phone.sent.value.contains("session.create"))
  }

  /// Two servers have a chat with that id: the one updated last opens, loaded or not.
  @Test(arguments: [true, false], [true, false])
  func aSessionOnTwoServersOpensTheNewest(isWorkNewer: Bool, isLoaded: Bool) async {
    let chats = [
      Phone.homeFamily: [Phone.chat("same", Phone.homeFamily, minutesAgo: 30)],
      Phone.workDefault: [Phone.chat("same", Phone.workDefault, minutesAgo: isWorkNewer ? 5 : 90)],
    ]
    if isLoaded {
      phone.agents.chats.setValue(chats)
    } else {
      phone.agents.unlisted.setValue(chats)
    }
    let store = await phone.launchedApp()
    store.send(.pushTapped(PushTap(sessionID: "same", type: "complete")))
    await waitForChat(store, Phone.id("same", isWorkNewer ? Phone.workDefault : Phone.homeFamily))
    #expect(asked.isEmpty == isLoaded)
  }

  /// A server copied to another machine has the same chats with the same dates. The same one opens,
  /// loaded or not: the fixed order of `SessionScope` decides, not that of the server list.
  @Test(arguments: [true, false])
  func equalDatesOpenTheSameChat(isLoaded: Bool) async throws {
    let phone = try Phone(servers: [Phone.work, Phone.home])
    let chats = [
      Phone.homeFamily: [Phone.chat("same", Phone.homeFamily, minutesAgo: 30)],
      Phone.workDefault: [Phone.chat("same", Phone.workDefault, minutesAgo: 30)],
    ]
    (isLoaded ? phone.agents.chats : phone.agents.unlisted).setValue(chats)
    let store = await phone.launchedApp()
    store.send(.pushTapped(PushTap(sessionID: "same", type: "complete")))
    await waitForChat(store, Phone.id("same", Phone.homeFamily))
    #expect(phone.agents.scopes(of: "lookup").isEmpty == isLoaded)
  }

  /// During a search the visible rows are only its hits on the chosen server. The same chat opens
  /// as without one.
  @Test func equalDatesOpenTheSameChatDuringASearch() async {
    phone.agents.chats.setValue([
      Phone.homeFamily: [Phone.chat("same", Phone.homeFamily, minutesAgo: 30)],
      Phone.workDefault: [Phone.chat("same", Phone.workDefault, minutesAgo: 30)],
    ])
    let store = await phone.launchedApp {
      $0.hermesREST.search = { @Sendable _, _, profile in
        profile == "default" ? [Phone.chat("same", Phone.workDefault, minutesAgo: 30)] : []
      }
    }
    store.send(.home(.serverPicked(.other)))
    store.send(.home(.binding(.set(\.searchQuery, "word"))))
    await advanceUntil(phone.clock, step: .milliseconds(100), limit: 20) {
      store.home?.sessions.ids.elements == [Phone.id("same", Phone.workDefault)]
    }
    store.send(.pushTapped(PushTap(sessionID: "same", type: "complete")))
    await waitForChat(store, Phone.id("same", Phone.homeFamily))
    #expect(asked.isEmpty)
  }

  // MARK: Not found

  /// Every server and profile says no: the list says so, and the approval waits nowhere.
  @Test func anUnknownSessionOpensNoChat() async {
    let store = await phone.launchedApp()
    // An open chat covers the list in compact, so it is left.
    store.send(.home(.sessionTapped(Phone.id("a", Phone.homeDefault))))
    await waitUntil { store.liveChat?.chatID == Phone.id("a", Phone.homeDefault) }
    store.send(.pushTapped(PushTap(sessionID: "gone", type: "approval")))
    #expect(store.pendingApprovalSessionIDs.map(\.sessionID) == ["gone"])

    await waitForAnswer(store)
    #expect(store.home?.chatLookup == Self.deleted)
    #expect(asked == [Phone.homeDefault, Phone.homeFamily, Phone.workDefault, Phone.workCoder])
    #expect(store.path.isEmpty)
    #expect(store.liveChat?.chatID != Phone.id("gone", Phone.homeDefault))
    #expect(store.pendingApprovalSessionIDs.isEmpty)
    await waitUntil { phone.push.badgeCount == 0 }
    #expect(!phone.sent.value.contains("session.create"))

    // The message goes with a tap, and with the next chat that opens.
    store.send(.home(.chatLookupDismissed))
    #expect(store.home?.chatLookup == nil)
  }

  /// On iPad the user may have hidden the list, where the message is: each not-found result asks
  /// for it, also the same one twice in a row. In compact the emptied path shows the list.
  @Test(arguments: [AppFeature.Layout.regular, .compact])
  func aChatNotFoundAsksForTheList(layout: AppFeature.Layout) async throws {
    phone.agents.unlisted.setValue([
      Phone.workCoder: [Phone.chat("far", Phone.workCoder, minutesAgo: 500)],
    ])
    let store = await phone.launchedApp()
    store.send(.layoutChanged(layout))
    let perMessage = layout == .regular ? 1 : 0

    // A chat that is found, loaded or looked up, needs no list.
    store.send(.pushTapped(PushTap(sessionID: "c", type: "complete")))
    await waitUntil { store.liveChat?.chatID == Phone.id("c", Phone.workCoder) }
    store.send(.pushTapped(PushTap(sessionID: "far", type: "complete")))
    #expect(store.home?.chatLookup == .looking)
    #expect(store.showListRequests == 0)
    await waitUntil { store.liveChat?.chatID == Phone.id("far", Phone.workCoder) }
    #expect(store.showListRequests == 0)

    store.send(.pushTapped(PushTap(sessionID: "gone", type: "complete")))
    #expect(store.home?.chatLookup == .looking)
    #expect(store.showListRequests == 0) // it may still be found
    await waitForAnswer(store)
    #expect(store.home?.chatLookup == Self.deleted)
    #expect(store.showListRequests == perMessage)

    // No server to ask, so the second message replaces an equal one.
    for count in 2...3 {
      try open("hermesmobile://session/a?server=server-9", store)
      #expect(
        store.home?.chatLookup
          == .notFound("Chat not found. Its server is no longer in the app.")
      )
      #expect(store.showListRequests == count * perMessage)
    }
  }

  /// A server that fails or never answers is named. The approval stays on the badge, and opening
  /// the chat from the list later clears it and still looks for the missed approval.
  @Test(arguments: [true, false])
  func aSilentServerIsNamed(answersWithAnError: Bool) async {
    let store = await phone.launchedApp()
    if answersWithAnError {
      phone.agents.failures.setValue([.other: RESTError.offline])
    } else {
      phone.agents.silent.setValue([.other])
    }
    store.send(.pushTapped(PushTap(sessionID: "far", type: "approval")))
    await advanceUntil(phone.clock, step: .seconds(1), limit: 15) {
      store.home?.chatLookup != .looking
    }
    #expect(
      store.home?.chatLookup
        == .notFound("Chat not found. Work didn’t answer, so it may be there.")
    )
    #expect(store.liveChat == nil)
    #expect(store.pendingApprovalSessionIDs.map(\.sessionID) == ["far"])
    #expect(phone.push.badgeCount == 1)

    // Work is back, and the chat is on its page.
    phone.agents.failures.setValue([:])
    phone.agents.silent.setValue([])
    phone.agents.chats.withValue {
      $0[Phone.workCoder] = [Phone.chat("far", Phone.workCoder, minutesAgo: 1, active: true)]
    }
    let far = Phone.id("far", Phone.workCoder)
    store.send(.home(.pulledToRefresh))
    await waitUntil { store.home?.sessions[id: far] != nil }
    #expect(store.needsInputSessionIDs.containsMatch(far))
    store.send(.home(.sessionTapped(far)))
    await waitForChat(store, far)
    #expect(store.liveChat?.expectsPendingApproval == true)
    #expect(store.pendingApprovalSessionIDs.isEmpty)
    await waitUntil { phone.push.badgeCount == 0 }
    #expect(!phone.sent.value.contains("session.create"))
  }

  /// An approval that came while only one server was known is badged for that one. The chat is on
  /// the server added since: opening it there clears the badge.
  @Test func anApprovalGuessedOnTheWrongServerIsCleared() async {
    phone.agents.unlisted.setValue([
      Phone.workCoder: [Phone.chat("far", Phone.workCoder, minutesAgo: 500)],
    ])
    let store = await phone.launchedApp(
      AppFeature.State(pendingApprovalSessionIDs: [.pushed("far", on: .test)])
    )
    store.send(.pushTapped(PushTap(sessionID: "far", type: "complete")))
    await waitForChat(store, Phone.id("far", Phone.workCoder))
    #expect(store.liveChat?.expectsPendingApproval == true)
    #expect(store.pendingApprovalSessionIDs.isEmpty)
  }

  /// A later tap wins over one still being looked up.
  @Test func aNewerTapSupersedesTheLookup() async {
    phone.agents.unlisted.setValue([
      Phone.workCoder: [Phone.chat("far", Phone.workCoder, minutesAgo: 500)],
    ])
    let store = await phone.launchedApp()
    phone.agents.silent.setValue([.test, .other])
    store.send(.pushTapped(PushTap(sessionID: "far", type: "complete")))
    #expect(store.home?.chatLookup == .looking)
    store.send(.pushTapped(PushTap(sessionID: "a", type: "complete")))
    await waitForChat(store, Phone.id("a", Phone.homeDefault))
    await phone.clock.advance(by: .seconds(30))
    #expect(store.home?.chatLookup == nil)
    #expect(store.liveChat?.chatID == Phone.id("a", Phone.homeDefault))
  }

  // MARK: Delivered in the background

  /// It marks a session finished by the loaded rows only; no server is asked.
  @Test func aDeliveredPushNamesALoadedChatOnly() async {
    phone.agents.chats.withValue {
      $0[Phone.workCoder] = [Phone.chat("c", Phone.workCoder, minutesAgo: 1, active: true)]
    }
    let store = await phone.launchedApp()
    #expect(store.agentStatus?.activeCount == 1)
    store.send(.scenePhaseChanged(.background))
    store.send(.deliveredPushReceived(PushTap(sessionID: "elsewhere", type: "complete")))
    #expect(store.agentStatus?.activeCount == 1)
    store.send(.deliveredPushReceived(PushTap(sessionID: "c", type: "complete")))
    await waitUntil { store.agentStatus?.activeCount == 0 }
    #expect(asked.isEmpty)
  }

  // MARK: Links

  private func open(_ link: String, _ store: StoreOf<AppFeature>) throws {
    let url = try #require(URL(string: link))
    store.send(.launchIntentReceived(try #require(WidgetDeepLink.intent(from: url))))
  }

  /// The named server is the only one asked, though Home has a newer chat with that id.
  @Test(arguments: [true, false])
  func aLinkWithAServerOpensThatServer(isLoaded: Bool) async throws {
    let chats = [
      Phone.homeDefault: [Phone.chat("same", Phone.homeDefault, minutesAgo: 1)],
      Phone.workCoder: [Phone.chat("same", Phone.workCoder, minutesAgo: 90)],
    ]
    if isLoaded {
      phone.agents.chats.setValue(chats)
    } else {
      phone.agents.unlisted.setValue(chats)
    }
    let store = await phone.launchedApp()
    try open("hermesmobile://session/same?profile=coder&server=server-2", store)
    await waitForChat(store, Phone.id("same", Phone.workCoder))
    #expect(asked.allSatisfy { $0.serverID == .other })
    #expect(asked.isEmpty == isLoaded)
  }

  /// A link from before the app knew several servers: resolved like a push. The profile it names
  /// goes before a newer chat elsewhere.
  @Test func anOldLinkStillWorks() async throws {
    phone.agents.unlisted.setValue([
      Phone.homeDefault: [Phone.chat("far", Phone.homeDefault, minutesAgo: 1)],
      Phone.workCoder: [Phone.chat("far", Phone.workCoder, minutesAgo: 90)],
      Phone.homeFamily: [Phone.chat("bare", Phone.homeFamily, minutesAgo: 90)],
    ])
    let store = await phone.launchedApp()
    try open("hermesmobile://session/far?profile=coder", store)
    // Home can answer first; the grace period gives Work its chance.
    await waitForChat(store, Phone.id("far", Phone.workCoder))
    try open("hermesmobile://session/bare", store)
    await waitForChat(store, Phone.id("bare", Phone.homeFamily))
  }

  /// Both servers have the chat in a profile of the name the link gives: the date and the fixed
  /// order decide, as for a push, and not who answers first.
  @Test(arguments: [ServerID.test, .other], [true, false])
  func anOldLinkDoesNotTakeTheFirstAnswer(first: ServerID, isWorkNewer: Bool) async throws {
    phone.agents.unlisted.setValue([
      Phone.homeDefault: [Phone.chat("same", Phone.homeDefault, minutesAgo: 30)],
      Phone.workDefault: [Phone.chat("same", Phone.workDefault, minutesAgo: isWorkNewer ? 5 : 30)],
    ])
    let second = AgentUpdateTests.Gate()
    let store = await phone.launchedApp {
      let session = $0.hermesREST.session
      $0.hermesREST.session = { @Sendable connection, id, profile in
        if connection.serverID != first { await second.wait() }
        return try await session(connection, id, profile)
      }
    }
    try open("hermesmobile://session/same?profile=default", store)
    await waitUntil { asked.contains(SessionScope(serverID: first)) }
    await phone.clock.advance(by: .seconds(1)) // inside the grace period
    #expect(store.home?.chatLookup == .looking)
    second.open()
    await waitForChat(store, Phone.id("same", isWorkNewer ? Phone.workDefault : Phone.homeDefault))
  }

  @Test func aLinkToARemovedServerOpensTheList() async throws {
    let store = await phone.launchedApp()
    store.send(.home(.sessionTapped(Phone.id("a", Phone.homeDefault))))
    await waitUntil { store.liveChat != nil }
    // Home has a chat with that id, which is not the one the link means.
    try open("hermesmobile://session/a?server=server-9", store)
    await waitForAnswer(store)
    #expect(
      store.home?.chatLookup
        == .notFound("Chat not found. Its server is no longer in the app.")
    )
    #expect(store.path.isEmpty)
    #expect(asked.isEmpty)
    #expect(!phone.sent.value.contains("session.create"))
  }
}
