import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

/// The session list over every added server and profile, narrowed by the two pills (#63).
///
/// "Home" (`.test`, the server the app runs) has the profiles `default` and `family`; "Work"
/// (`.other`) has `default` and `coder`. The whole app runs over in-memory clients and two fake
/// agents that note every request with the server and profile it went to.
@MainActor
struct MergedSessionListTests {
  private let preferences = PreferencesClient.inMemory()
  private let keychain = KeychainClient.inMemory()
  private let snapshots = ChatSnapshotClient.inMemory()
  private let tokens = BearerTokenStores()
  private let clock = TestClock()
  private let agents = FakeAgents()

  nonisolated private static let now = Date(timeIntervalSince1970: 1_780_000_000)

  nonisolated private static let homeDefault = SessionScope(serverID: .test)
  nonisolated private static let homeFamily = SessionScope(serverID: .test, profileName: "family")
  nonisolated private static let workDefault = SessionScope(serverID: .other)
  nonisolated private static let workCoder = SessionScope(serverID: .other, profileName: "coder")

  private static let servers = [
    Server(id: .test, name: "Home", address: "http://home.tailnet:9119"),
    Server(id: .other, name: "Work", address: "http://work.tailnet:9119"),
  ]

  init() throws {
    try useServers(Self.servers)
    agents.profiles.setValue([.test: ["default", "family"], .other: ["default", "coder"]])
    agents.chats.setValue([
      Self.homeDefault: [Self.chat("a", Self.homeDefault, minutesAgo: 10)],
      Self.homeFamily: [Self.chat("f", Self.homeFamily, minutesAgo: 30)],
      Self.workDefault: [Self.chat("b", Self.workDefault, minutesAgo: 20)],
      Self.workCoder: [
        Self.chat("c", Self.workCoder, minutesAgo: 60 * 24),
        Self.chat("run", Self.workCoder, minutesAgo: 1, source: "cron"),
      ],
    ])
    agents.jobs.setValue([
      Self.homeDefault: [Self.job("home-job", Self.homeDefault)],
      Self.workCoder: [Self.job("work-job", Self.workCoder)],
    ])
  }

  // MARK: The merge

  @Test func nothingChosenShowsEverythingByDate() async {
    let store = await launchedApp()
    #expect(store.home?.filter == .all)
    #expect(list(store).chronologicalSessions.map(\.sessionID) == ["a", "b", "f", "c"])
    #expect(list(store).dateSections.map { $0.entries.map(\.session.sessionID) } == [["a", "b", "f"], ["c"]])
    #expect(list(store).sortedCronJobs.map(\.id.jobID).sorted() == ["home-job", "work-job"])
    #expect(list(store).serverNotices.isEmpty)
    // Today's two requests per server and profile, plus the cron jobs.
    for scope in Self.allScopes {
      #expect(agents.count("chats", scope) == 1)
      #expect(agents.count("cron-runs", scope) == 1)
      #expect(agents.count("jobs", scope) == 1)
    }
  }

  @Test func sameSessionIDOnTwoServersGivesTwoRows() async {
    agents.chats.setValue([
      Self.homeDefault: [Self.chat("same", Self.homeDefault, minutesAgo: 1)],
      Self.homeFamily: [Self.chat("same", Self.homeFamily, minutesAgo: 2)],
      Self.workDefault: [Self.chat("same", Self.workDefault, minutesAgo: 3)],
    ])
    let store = await launchedApp()
    let ids = [Self.homeDefault, Self.homeFamily, Self.workDefault].map { Self.id("same", $0) }
    #expect(list(store).chronologicalSessions.map(\.id) == ids)

    // The open chat's glow and the sidebar highlight are its own row's only.
    store.send(.home(.setSessionRunning(id: ids[2], running: true)))
    #expect(ids.map { list(store).sessions[id: $0]?.isActive ?? false } == [false, false, true])
    store.send(.layoutChanged(.regular))
    store.send(.home(.sessionTapped(ids[2])))
    await waitUntil { store.liveChat?.chatID == ids[2] }
    #expect(store.highlightedSessionID == ids[2])
    #expect(store.liveChat?.connection.serverID == .other)
  }

  @Test func branchesNestOnlyWithinOneServerAndProfile() {
    var branch = Self.chat("branch", Self.workDefault, minutesAgo: 1)
    branch.parentSessionID = "parent"
    let foreign = [Self.homeDefault, Self.workCoder].map { Self.chat("parent", $0, minutesAgo: 5) }
    #expect(flattenSessionsWithBranches(foreign + [branch]).allSatisfy { $0.branchStem == nil })

    let own = Self.chat("parent", Self.workDefault, minutesAgo: 9)
    let nested = flattenSessionsWithBranches(foreign + [branch, own]).first { $0.branchStem != nil }
    #expect(nested?.id == branch.id)
  }

  /// Rows equal in all that a list sorts by have one order, whoever answers first or last.
  @Test func equalRowsNeverSwap() async {
    let fixed = [Self.homeDefault, Self.homeFamily, Self.workCoder, Self.workDefault]
    // Two per scope: inside one, the server's order counts.
    let chatIDs = fixed.flatMap { [Self.id("z", $0), Self.id("a", $0)] }
    let jobIDs = fixed.flatMap { [Self.job("z", $0).id, Self.job("a", $0).id] }
    let nextRun = Self.now.addingTimeInterval(3600)
    let orders = [fixed, fixed.reversed(), [fixed[2], fixed[0], fixed[3], fixed[1]]]
    let home = await emptyHome()

    for first in orders {
      let store = app(AppFeature.State(home: home))
      // The first load, then a refresh in every order.
      for order in [first] + orders {
        for scope in order {
          let chats = ["z", "a"].map { Self.chat($0, scope, minutesAgo: 5) }
          let jobs = ["z", "a"].map {
            CronJob(id: Self.job($0, scope).id, name: "Morning briefing", nextRunAt: nextRun)
          }
          store.send(.home(.chatsLoaded(scope, .success(chats), replacesAll: false)))
          store.send(.home(.cronJobsLoaded(scope, .success(jobs))))
        }
        #expect(list(store).chronologicalSessions.map(\.id) == chatIDs)
        #expect(list(store).statusSessions?.ids.elements == chatIDs)
        #expect(list(store).sortedCronJobs.map(\.id) == jobIDs)
      }
    }
  }

  /// The server ranks the hits of one server and profile; neither date nor id reorders them.
  @Test func aSearchInOneProfileKeepsTheServersOrder() async {
    let ranked = ["m", "z", "a"]
    @Sendable func hits(_ scope: SessionScope) -> [Session] {
      zip(ranked, [30, 10, 20]).map { Self.chat($0, scope, minutesAgo: $1) }
    }
    let store = await launchedApp {
      $0.hermesREST.search = { @Sendable connection, _, profile in
        hits(SessionScope(serverID: connection.serverID, profileName: profile))
      }
    }
    store.send(.home(.profilePicked(Self.workCoder)))
    store.send(.home(.binding(.set(\.searchQuery, "word"))))
    await advanceUntil(clock, step: .milliseconds(100), limit: 20) {
      list(store).searchResults.contains { $0.sessionID == "m" } && !list(store).isLoading
    }
    #expect(list(store).searchResults.map(\.id) == ranked.map { Self.id($0, Self.workCoder) })

    // Nor does the order in which several answer change the ranking inside each.
    var home = await emptyHome()
    home.searchQuery = "word"
    for order in [Self.allScopes, Self.allScopes.reversed()] {
      let store = app(AppFeature.State(home: home))
      for scope in order {
        store.send(.home(.chatsLoaded(scope, .success(hits(scope)), replacesAll: scope == order[0])))
      }
      for scope in order {
        #expect(list(store).sessions.filter { $0.id.scope == scope }.map(\.sessionID) == ranked)
      }
    }
  }

  // MARK: The pills

  @Test func eachPillNarrowsEveryList() async {
    for scope in Self.allScopes {
      preferences.savePinnedIDs(
        scope.serverID,
        preferences.loadPinnedIDs(scope.serverID) + [Self.id("pin-\(scope.profileName)", scope)]
      )
      agents.chats.withValue {
        $0[scope, default: []].append(
          Self.chat("pin-\(scope.profileName)", scope, minutesAgo: 40, pinned: true)
        )
      }
      agents.archived.withValue { $0[scope] = [Self.chat("old", scope, minutesAgo: 99)] }
      agents.jobs.withValue { $0[scope] = [Self.job("job", scope)] }
    }
    let store = await launchedApp()

    let choices: [(SessionFilter, [SessionScope])] = [
      (.all, Self.allScopes),
      (SessionFilter(serverID: .other), [Self.workDefault, Self.workCoder]),
      (SessionFilter(serverID: .test, profileName: "family"), [Self.homeFamily]),
    ]
    for (filter, shown) in choices {
      store.send(.home(.serverPicked(nil)))
      if let server = filter.serverID { store.send(.home(.serverPicked(server))) }
      if let server = filter.serverID, let name = filter.profileName {
        store.send(.home(.profilePicked(SessionScope(serverID: server, profileName: name))))
      }
      #expect(store.home?.filter == filter)
      let expected = Set(shown)
      func scopes(_ ids: some Sequence<ChatID>) -> Set<SessionScope> { Set(ids.map(\.scope)) }
      #expect(scopes(list(store).chronologicalSessions.map(\.id)) == expected)
      #expect(Set(list(store).pinnedSessions.map(\.id)) == Set(shown.map { Self.id("pin-\($0.profileName)", $0) }))
      #expect(Set(list(store).sortedCronJobs.map(\.id.scope)) == expected)

      // A search asks only what the pills show.
      agents.calls.setValue([])
      store.send(.home(.binding(.set(\.searchQuery, "word"))))
      await advanceUntil(clock, step: .milliseconds(100), limit: 20) {
        list(store).searchResults.contains { $0.sessionID == "hit" } && !list(store).isLoading
      }
      #expect(Set(agents.scopes(of: "search")) == expected)
      #expect(scopes(list(store).searchResults.map(\.id)) == expected)
      store.send(.home(.binding(.set(\.searchQuery, ""))))
      await waitUntil { !list(store).isLoading }

      // So does the Archived sessions sheet.
      agents.calls.setValue([])
      store.send(.home(.archivedButtonTapped))
      store.send(.home(.archived(.presented(.task))))
      await waitUntil { list(store).archived?.isLoading == false }
      #expect(scopes(list(store).archived?.sessions.ids ?? []) == expected)
      #expect(Set(agents.scopes(of: "archived")) == expected)
      store.send(.home(.archived(.dismiss)))
    }
  }

  @Test func pickingAProfilePicksItsServer() async {
    let store = await launchedApp()
    store.send(.home(.profilePicked(Self.workCoder)))
    #expect(store.home?.filter == SessionFilter(serverID: .other, profileName: "coder"))
    #expect(list(store).serverPillTitle == "Work")
    #expect(list(store).profilePillTitle == "coder")

    // "All profiles" keeps the server; "All servers" clears both.
    store.send(.home(.profilePicked(nil)))
    #expect(store.home?.filter == SessionFilter(serverID: .other))
    store.send(.home(.profilePicked(Self.workCoder)))
    store.send(.home(.serverPicked(nil)))
    #expect(store.home?.filter == .all)
    #expect(list(store).serverPillTitle == "All servers")
    #expect(list(store).profilePillTitle == "All profiles")
  }

  @Test func changingTheServerClearsAForeignProfile() async {
    let store = await launchedApp()
    store.send(.home(.profilePicked(Self.workCoder)))
    store.send(.home(.serverPicked(.test)))
    #expect(store.home?.filter == SessionFilter(serverID: .test))

    // A profile of the same name on the new server stays chosen.
    store.send(.home(.profilePicked(Self.homeDefault)))
    store.send(.home(.serverPicked(.other)))
    #expect(store.home?.filter == SessionFilter(serverID: .other, profileName: "default"))
  }

  @Test func theChoiceSurvivesALaunch() async {
    let first = await launchedApp()
    #expect(first.home?.filter == .all)
    first.send(.home(.profilePicked(Self.workCoder)))

    let second = await launchedApp()
    #expect(second.home?.filter == SessionFilter(serverID: .other, profileName: "coder"))
    #expect(list(second).chronologicalSessions.map(\.sessionID) == ["c"])
    // Everything is loaded all the same: the widgets and the badge need it.
    #expect(list(second).statusSessions?.count == 5)

    // A profile deleted elsewhere meanwhile is no choice any more.
    agents.profiles.withValue { $0[.other] = ["default"] }
    let third = await launchedApp()
    #expect(third.home?.filter == SessionFilter(serverID: .other))
    #expect(preferences.loadSessionFilter() == SessionFilter(serverID: .other))
  }

  @Test func theProfilePillHidesOnlyWithoutSupport() async throws {
    // One server with one profile: the profile pill shows, the server pill does not.
    try useServers([Self.servers[0]])
    agents.profiles.setValue([.test: ["default"]])
    var store = await launchedApp()
    #expect(list(store).showsProfilePill)
    #expect(!list(store).showsServerPill)

    // One server that answers 404 to the profiles request: no pill at all.
    agents.profiles.setValue([:])
    store = await launchedApp()
    #expect(!list(store).showsProfilePill)
    #expect(!list(store).showsServerPill)

    // Two servers, one of them with profiles.
    try useServers(Self.servers)
    agents.profiles.setValue([.other: ["default"]])
    store = await launchedApp()
    #expect(list(store).showsProfilePill)
    #expect(list(store).showsServerPill)
    #expect(list(store).profileMenu.sections.compactMap(\.title) == ["Work"])
  }

  /// The profile menu: the clearing item first, `+ Add profile` last, also with one profile.
  @Test(arguments: [["default"], ["default", "family"]])
  func theProfileMenuEndsWithAddProfile(profiles: [String]) async throws {
    try useServers([Self.servers[0]])
    agents.profiles.setValue([.test: profiles])
    let store = await launchedApp()
    let sections = list(store).profileMenu.sections
    #expect(sections.flatMap(\.items) == [.allProfiles]
      + profiles.map { .profile(SessionScope(serverID: .test, profileName: $0)) } + [.addProfile])
    #expect(sections.allSatisfy { $0.title == nil })
  }

  @Test func theProfileMenuIsGroupedByServerUntilOneIsChosen() async {
    let store = await launchedApp()
    #expect(list(store).profileMenu.sections.map(\.title) == [nil, "Home", "Work", nil])
    #expect(list(store).profileMenu.sections.last?.items == [.addProfile])

    store.send(.home(.serverPicked(.other)))
    #expect(list(store).profileMenu.sections.map(\.title) == [nil, nil, nil])
    #expect(list(store).profileMenu.sections.flatMap(\.items)
      == [.allProfiles, .profile(Self.workDefault), .profile(Self.workCoder), .addProfile])
  }

  // MARK: Cards

  @Test func cardsNameTheirServerAndProfile() async throws {
    // Two servers: always both.
    var store = await launchedApp()
    #expect(list(store).origin(of: Self.workCoder) == SessionOrigin(serverName: "Work", profileName: "coder"))
    let job = CronJobID(serverID: .other, profileName: "coder", jobID: "work-job")
    #expect(list(store).origin(of: job).label == "Work · coder")
    // A job row names only what more than one is shown of.
    store.send(.home(.serverPicked(.other)))
    #expect(list(store).origin(of: job).label == "coder")
    store.send(.home(.profilePicked(Self.workCoder)))
    #expect(list(store).origin(of: job).label == nil)
    #expect(list(store).origin(of: Self.workCoder).serverName == "Work")

    // One server: the profile, when it has more than one.
    try useServers([Self.servers[0]])
    store = await launchedApp()
    #expect(list(store).origin(of: Self.homeDefault) == SessionOrigin(profileName: "default"))
    agents.profiles.setValue([.test: ["default"]])
    store = await launchedApp()
    #expect(list(store).origin(of: Self.homeDefault) == SessionOrigin())

    // A server without a name shows its host.
    try useServers([Self.servers[0], Server(id: .other, address: "http://work.tailnet:9119")])
    store = await launchedApp()
    #expect(list(store).origin(of: Self.workDefault).serverName == "work.tailnet")
  }

  // MARK: Servers with a problem

  enum Failure: CaseIterable, Sendable {
    case unreachable, timeout, unauthorized

    var error: any Error & Sendable {
      switch self {
      case .unreachable: RESTError.unreachable
      case .timeout: URLError(.timedOut)
      case .unauthorized: RESTError.unauthorized
      }
    }
  }

  @Test(arguments: Failure.allCases)
  func aFailingServerLeavesTheOthers(failure: Failure) async {
    // From the start: nothing of Work, all of Home.
    agents.failures.setValue([.other: failure.error])
    var store = await launchedApp()
    let needsSignIn = failure == .unauthorized
    #expect(list(store).serverNotices.map(\.text) == [needsSignIn ? "Work needs sign-in" : "Can't reach Work"])
    #expect(list(store).serverNotices.map(\.buttonTitle) == [needsSignIn ? "Sign in" : "Retry"])
    #expect(list(store).serverNotices.map(\.id) == [.other])
    #expect(list(store).chronologicalSessions.map(\.sessionID) == ["a", "f"])
    #expect(list(store).loadError == nil)

    // Later: what was loaded from Work stays.
    agents.failures.setValue([:])
    store = await launchedApp()
    #expect(list(store).serverNotices.isEmpty)
    agents.failures.setValue([.other: failure.error])
    store.send(.home(.pulledToRefresh))
    await waitUntil { !list(store).isLoading }
    #expect(list(store).serverNotices.map(\.id) == [.other])
    #expect(list(store).chronologicalSessions.map(\.sessionID) == ["a", "b", "f", "c"])

    // Its next answer takes the line away.
    agents.failures.setValue([:])
    store.send(.home(.pulledToRefresh))
    await waitUntil { list(store).serverNotices.isEmpty }
  }

  @Test func retryAsksOnlyThatServer() async {
    agents.failures.setValue([.other: RESTError.unreachable])
    let store = await launchedApp()
    agents.failures.setValue([:])
    agents.calls.setValue([])
    store.send(.home(.serverNoticeButtonTapped(.other)))
    #expect(list(store).serverNotices.first?.isRetrying == true)
    await waitUntil { list(store).serverNotices.isEmpty && !list(store).isLoading }
    #expect(list(store).chronologicalSessions.map(\.sessionID) == ["a", "b", "f", "c"])
    #expect(Set(agents.calls.value.map(\.scope.serverID)) == [.other])
  }

  @Test func aSlowServerDelaysNobody() async {
    agents.silent.setValue([.other])
    let store = app()
    store.send(.task)
    store.send(.home(.task))
    await waitUntil { list(store).chronologicalSessions.map(\.sessionID) == ["a", "f"] }
    await waitUntil { list(store).pendingScopes == [Self.workDefault] }

    // The poll goes on for the others and does not start the slow one over.
    let asked = agents.calls.value.filter { $0.scope.serverID == .other }.count
    agents.chats.withValue {
      $0[Self.homeDefault]?.append(Self.chat("new", Self.homeDefault, minutesAgo: 0))
    }
    store.send(.home(.pollTick))
    await waitUntil { list(store).chronologicalSessions.first?.sessionID == "new" }
    #expect(agents.calls.value.filter { $0.scope.serverID == .other }.count == asked)
    #expect(list(store).serverNotices.isEmpty)
  }

  enum LateSignIn: CaseIterable { case savedToken, unlockedKeychain }

  /// Work could not be asked at the launch: it had no sign-in, or the Keychain was locked. Once it
  /// has one, all its profiles are listed, not only the default one.
  @Test(arguments: LateSignIn.allCases)
  func aServerSignedInLaterShowsAllItsProfiles(way: LateSignIn) async throws {
    let isMissing = LockIsolated(true)
    let store = await launchedApp { [keychain] in
      $0.keychain.loadSession = { @Sendable server in
        guard server == .other, isMissing.value else { return keychain.loadSession(server) }
        return way == .savedToken ? .notFound : .unreadable(-25308)
      }
    }
    let notice = way == .savedToken ? "Work needs sign-in" : "Can't reach Work"
    #expect(list(store).serverNotices.map(\.text) == [notice])
    #expect(list(store).chronologicalSessions.map(\.sessionID) == ["a", "f"])

    isMissing.setValue(false)
    agents.calls.setValue([])
    switch way {
    case .savedToken:
      // On its page in Settings, which stored the token already. The list does not wait for the poll.
      store.send(.home(.selectTab(.settings)))
      let page = Self.connection(Self.servers[1], token: "fresh")
      try keychain.saveSession(.other, page.auth)
      store.send(.home(.settings(.presented(.delegate(.server(page, .tokenSaved))))))
    case .unlockedKeychain:
      store.send(.home(.pollTick))
    }
    await waitUntil { list(store).chronologicalSessions.map(\.sessionID) == ["a", "b", "f", "c"] }
    #expect(list(store).serverNotices.isEmpty)
    #expect(list(store).servers[id: .other]?.profiles.map(\.name) == ["default", "coder"])
    if way == .savedToken {
      #expect(Set(agents.calls.value.map(\.scope.serverID)) == [.other])
    }
  }

  @Test func signInFromANoticeTouchesOneServer() async {
    let a = Self.id("a", Self.homeDefault), b = Self.id("b", Self.workDefault)
    for id in [a, b] {
      preferences.savePinnedIDs(id.serverID, [id])
      snapshots.saveDraft(id, "draft", Self.now)
    }
    for (scope, name) in [(Self.homeDefault, "a"), (Self.workDefault, "b")] {
      agents.chats.withValue { $0[scope] = [Self.chat(name, scope, minutesAgo: 1, pinned: true)] }
    }
    let store = await launchedApp()
    agents.failures.setValue([.other: RESTError.unauthorized])
    store.send(.home(.pulledToRefresh))
    await waitUntil { !list(store).serverNotices.isEmpty }
    let before = list(store)

    // "Not now" closes the sheet and changes nothing.
    store.send(.home(.serverNoticeButtonTapped(.other)))
    await waitUntil { store.reauth != nil }
    #expect(store.reauth?.serverID == .other)
    #expect(store.reauth?.quitTitle == "Not now")
    store.send(.reauth(.presented(.quitTapped)))
    await waitUntil { store.reauth == nil }
    #expect(list(store) == before)
    #expect(preferences.loadServers() == Self.servers)

    // Another user signs in there: only what is Work's goes.
    agents.failures.setValue([:])
    agents.chats.withValue {
      $0[Self.workDefault] = [Self.chat("theirs", Self.workDefault, minutesAgo: 1)]
      $0[Self.workCoder] = nil
    }
    store.send(.home(.serverNoticeButtonTapped(.other)))
    await waitUntil { store.reauth != nil }
    let fresh = Self.connection(Self.servers[1], token: "fresh")
    store.send(.reauth(.presented(.delegate(.reauthenticated(connection: fresh, sameUser: false)))))
    await waitUntil {
      list(store).serverNotices.isEmpty && !list(store).isLoading
        && list(store).sessions[id: Self.id("theirs", Self.workDefault)] != nil
    }
    #expect(store.reauth == nil)
    #expect(list(store).servers[id: .other]?.connection == fresh)
    #expect(list(store).servers[id: .test]?.connection == before.servers[id: .test]?.connection)
    #expect(list(store).sessions[id: a] != nil)
    #expect(list(store).sessions[id: b] == nil)
    #expect(preferences.loadPinnedIDs(.test) == [a])
    #expect(preferences.loadPinnedIDs(.other) == [])
    #expect(snapshots.loadDraft(a) == "draft")
    #expect(snapshots.loadDraft(b) == nil)
  }

  /// What the old user's list asked is answered while the new user's list still waits for its
  /// first answer: it is dropped, and a running search asks again with the new sign-in.
  @Test(arguments: ["sessions", "search", "cron jobs", "profiles"])
  func theOldUsersLateAnswerDoesNotReachTheNewUsersList(pending: String) async {
    let old = Self.connection(Self.servers[1]).auth
    let theirs = Self.connection(Self.servers[1], token: "fresh")
    let holds = LockIsolated(false), held = LockIsolated(0)
    let stopped = LockIsolated(0), answered = LockIsolated(0)
    let oldUser = AgentUpdateTests.Gate(), newUser = AgentUpdateTests.Gate()
    // Waited for in a task of its own: the answer is on its way, so a cancelled request gets it.
    let isLate: @Sendable (ServerConnection) async -> Bool = { connection in
      guard holds.value, connection.serverID == .other, connection.auth == old else { return false }
      held.withValue { $0 += 1 }
      await withTaskCancellationHandler {
        await Task { await oldUser.wait() }.value
      } onCancel: {
        stopped.withValue { $0 += 1 }
      }
      answered.withValue { $0 += 1 }
      return true
    }
    agents.jobs.withValue { $0[Self.workDefault] = [Self.job("job", Self.workDefault)] }
    let store = await launchedApp { values in
      let (list, sessions) = (values.hermesProfiles.list, values.hermesProfiles.sessions)
      let (search, jobs) = (values.hermesREST.search, values.hermesREST.cronJobs)
      values.hermesProfiles.list = { @Sendable connection in
        if await isLate(connection) { return [Profile(name: "late", isDefault: false)] }
        if connection == theirs { await Task { await newUser.wait() }.value }
        return try await list(connection)
      }
      values.hermesProfiles.sessions = { @Sendable connection, profile, archived, order, limit, offset, source in
        guard await isLate(connection) else {
          return try await sessions(connection, profile, archived, order, limit, offset, source)
        }
        return [Self.chat("late", SessionScope(serverID: .other, profileName: profile), minutesAgo: 0)]
      }
      values.hermesREST.search = { @Sendable connection, query, profile in
        guard await isLate(connection) else { return try await search(connection, query, profile) }
        return [Self.chat("late", SessionScope(serverID: .other, profileName: profile), minutesAgo: 0)]
      }
      values.hermesREST.cronJobs = { @Sendable connection, profile in
        guard await isLate(connection) else { return try await jobs(connection, profile) }
        return [Self.job("late", SessionScope(serverID: .other, profileName: profile))]
      }
    }
    holds.setValue(true)
    switch pending {
    case "sessions":
      // One request per profile of the old user.
      store.send(.home(.pulledToRefresh))
      await waitUntil { held.value == 2 }
    case "search":
      store.send(.home(.binding(.set(\.searchQuery, "notes"))))
      await advanceUntil(clock, step: .milliseconds(300), limit: 10) { held.value == 2 }
    case "cron jobs":
      let job = Self.job("job", Self.workDefault).id
      store.send(.home(.cronJobActionFinished(id: job, kind: .pauseResume, error: nil)))
      await waitUntil { held.value == 1 }
    default:
      store.send(.home(.serverReconnected(.other)))
      await waitUntil { held.value == 1 }
    }

    store.send(.home(.delegate(.serverSignedIn(theirs, sameUser: false))))
    // Stopped by now, not once the new requests run: an answer can arrive in between.
    #expect(stopped.value == held.value)
    oldUser.open()
    await waitUntil { answered.value == held.value }
    await Task.megaYield()
    #expect(!list(store).sessions.contains { $0.id.sessionID == "late" })
    #expect(!list(store).cronJobs.contains { $0.id.serverID == .other })
    #expect(list(store).servers[id: .other]?.profiles[id: "late"] == nil)
    if pending == "search" {
      // Before the profiles are known, and without holding up the other server.
      await waitUntil {
        list(store).sessions[id: Self.id("hit", Self.workDefault)] != nil
          && list(store).sessions[id: Self.id("hit", Self.homeDefault)] != nil
      }
    }

    newUser.open()
    await waitUntil { list(store).servers[id: .other]?.profiles.count == 2 && !list(store).isLoading }
    #expect(!list(store).sessions.contains { $0.id.sessionID == "late" })
    #expect(!list(store).cronJobs.contains { $0.id.jobID == "late" })
  }

  // MARK: Launch

  @Test func severalServersOpenTheListAtOnce() async throws {
    // Home rejects its sign-in, Work has an OAuth one, which its token store must know before
    // the first request.
    let session = BearerSession(
      accessToken: "at", refreshToken: "rt", expiresAt: 4_000_000_000, provider: "nous", userID: "u"
    )
    try keychain.saveSession(.other, .bearer(session))
    agents.failures.setValue([.test: RESTError.unauthorized])
    let store = app {
      $0.hermesProfiles.list = { @Sendable [agents, tokens] connection in
        if connection.serverID == .other {
          #expect(tokens.store(for: .other).current == session)
        }
        return try await agents.profileList(connection)
      }
    }
    store.send(.task)
    // At once: no "Connecting…", no retry screen, no onboarding.
    #expect(store.rootScreen == .home)
    #expect(tokens.store(for: .other).current == session)
    store.send(.home(.task))
    await waitUntil { !list(store).isLoading && list(store).statusSessions != nil }
    #expect(store.rootScreen == .home)
    #expect(list(store).serverNotices.map(\.text) == ["Home needs sign-in"])
    #expect(list(store).chronologicalSessions.map(\.sessionID) == ["b", "c"])
    #expect(agents.validated.value == [])
  }

  @Test func oneServerLaunchesAsBefore() async throws {
    try useServers([Self.servers[0]])
    // A good sign-in is checked first, then the list opens.
    var store = app()
    store.send(.task)
    #expect(store.home == nil)
    #expect(store.autoConnecting)
    await waitUntil { store.home != nil }
    #expect(agents.validated.value == [.test])

    // An unreachable server raises the retry screen, a rejected sign-in goes back to sign-in.
    agents.failures.setValue([.test: RESTError.unreachable])
    store = app()
    store.send(.task)
    await waitUntil { store.connectionFailed != nil }
    #expect(store.home == nil)
    agents.failures.setValue([.test: RESTError.unauthorized])
    store = app()
    store.send(.task)
    await waitUntil { store.rejectedConnection != nil }
    #expect(store.rootScreen == .onboarding)

    // And the re-sign-in sheet still offers the way out.
    agents.failures.setValue([:])
    store = await launchedApp()
    agents.failures.setValue([.test: RESTError.unauthorized])
    store.send(.home(.pulledToRefresh))
    await waitUntil { !list(store).serverNotices.isEmpty }
    store.send(.home(.serverNoticeButtonTapped(.test)))
    await waitUntil { store.reauth != nil }
    #expect(store.reauth?.quitTitle == "Quit to start")
  }

  // MARK: Rows act on their own server and profile

  @Test func rowActionsGoToTheRowsServerAndProfile() async {
    // The same ids on every server and profile, so a request that goes astray would find a row.
    for scope in Self.allScopes {
      agents.chats.withValue {
        $0[scope] = ["pin", "rename", "archive", "delete", "open"].map {
          Self.chat($0, scope, minutesAgo: 5, unread: true, pinned: false)
        }
      }
      agents.archived.withValue { $0[scope] = [Self.chat("old", scope, minutesAgo: 99)] }
      agents.jobs.withValue { $0[scope] = [Self.job("job", scope)] }
      preferences.savePinMigration(scope.serverID, PinMigration(pendingIDs: []))
    }
    let store = await launchedApp()
    let target = Self.workCoder
    func id(_ name: String) -> ChatID { Self.id(name, target) }

    /// Runs `actions` and waits for the one request they make: `name`, about `row`.
    func expect(_ name: String, _ row: String, _ actions: [SessionListFeature.Action]) async {
      agents.calls.setValue([])
      for action in actions { store.send(.home(action)) }
      await waitUntil({ agents.count(name) > 0 }, "\(name) was not asked")
      #expect(agents.calls.value.filter { $0.name == name } == [FakeAgents.Call(name, target, row)])
    }

    await expect("pin", "pin", [.pinSession(id: id("pin"))])
    await waitUntil { list(store).pinMutations.isEmpty }
    await expect("unpin", "pin", [.unpinSession(id: id("pin"))])
    await expect("rename", "rename", [
      .renameButtonTapped(id: id("rename")), .binding(.set(\.renameDraft, "New")), .confirmRename,
    ])
    await expect("archive", "archive", [
      .archiveButtonTapped(id: id("archive")),
      .confirmationDialog(.presented(.confirmArchive(id: id("archive")))),
    ])
    await expect("delete", "delete", [
      .deleteButtonTapped(id: id("delete")),
      .confirmationDialog(.presented(.confirmDelete(id: id("delete")))),
    ])
    await waitUntil { list(store).deletingIDs.isEmpty && list(store).archivingIDs.isEmpty }
    #expect(list(store).sessions[id: id("archive")] == nil)
    #expect(list(store).sessions[id: Self.id("archive", Self.homeDefault)] != nil)
    #expect(list(store).sessions[id: Self.id("delete", Self.workDefault)] != nil)

    // Archived sessions: restore, and delete at once.
    store.send(.home(.archivedButtonTapped))
    store.send(.home(.archived(.presented(.task))))
    await waitUntil { list(store).archived?.isLoading == false }
    await expect("restore", "old", [.archived(.presented(.restoreButtonTapped(id: id("old"))))])
    store.send(.home(.archived(.dismiss)))
    store.send(.home(.archivedButtonTapped))
    store.send(.home(.archived(.presented(.task))))
    await waitUntil { list(store).archived?.isLoading == false }
    await expect("delete", "old", [.archived(.presented(.deleteButtonTapped(id: id("old"))))])
    store.send(.home(.archived(.dismiss)))

    // Cron jobs: the runs, then each action.
    let job = CronJobID(serverID: .other, profileName: "coder", jobID: "job")
    await expect("runs", "job", [.cronJobTapped(id: job)])
    func jobAction(_ name: String, _ actions: [SessionListFeature.Action]) async {
      await expect(name, "job", actions)
      await waitUntil { list(store).cronActionInFlightIDs.isEmpty && !list(store).isLoading }
    }
    await jobAction("trigger", [.triggerCronJob(id: job)])
    await jobAction("pause", [.pauseCronJob(id: job)])
    await jobAction("resume", [.resumeCronJob(id: job)])
    await jobAction("delete-job", [
      .deleteCronJobTapped(id: job), .confirmationDialog(.presented(.confirmDeleteCronJob(id: job))),
    ])

    // Opening: the chat is on the row's server and profile, and only that row is read.
    await expect("read", "open", [.sessionTapped(id("open"))])
    #expect(store.liveChat?.chatID == id("open"))
    #expect(store.liveChat?.connection.serverID == .other)
    #expect(store.liveChat?.profileName == "coder")
    #expect(list(store).sessions[id: id("open")]?.unread == false)
    #expect(list(store).sessions[id: Self.id("open", Self.homeDefault)]?.unread == true)
  }

  @Test func pinOrderSpansServers() async {
    let a = Self.id("a", Self.homeDefault), f = Self.id("f", Self.homeFamily)
    let c = Self.id("c", Self.workCoder), b = Self.id("b", Self.workDefault)
    // Both servers already keep the pins themselves.
    for server in Self.servers {
      preferences.savePinMigration(server.id, PinMigration(pendingIDs: []))
    }
    var store = await launchedApp()
    for id in [c, a, b] { store.send(.home(.pinSession(id: id))) }
    #expect(list(store).pinnedSessions.map(\.id) == [c, a, b])
    // Each server's pins are its own; the order across them is the phone's.
    #expect(preferences.loadPinnedIDs(.test) == [a])
    #expect(preferences.loadPinnedIDs(.other) == [c, b])
    #expect(preferences.loadPinOrder() == [c, a, b])

    // A new launch keeps the order. A pin made on another device goes last, a removed one goes.
    agents.pinned.setValue([c, a, f])
    store = await launchedApp()
    #expect(list(store).pinnedSessions.map(\.id) == [c, a, f])

    // The pills hide pins, never drop them.
    store.send(.home(.serverPicked(.test)))
    #expect(list(store).pinnedSessions.map(\.id) == [a, f])
    store.send(.home(.unpinSession(id: a)))
    store.send(.home(.serverPicked(nil)))
    #expect(list(store).pinnedSessions.map(\.id) == [c, f])
  }

  // MARK: Widgets, Live Activity, badge

  @Test func aSilentServerDoesNotEndTheLiveActivity() async {
    agents.chats.withValue {
      $0[Self.homeDefault] = [Self.chat("a", Self.homeDefault, minutesAgo: 1, active: true)]
      $0[Self.workDefault] = [Self.chat("b", Self.workDefault, minutesAgo: 2, active: true)]
    }
    let activity = LockIsolated<[String]>([])
    func makeStore() -> StoreOf<AppFeature> {
      app {
        $0.liveActivity.areActivitiesEnabled = { true }
        $0.liveActivity.isActive = { _ in true }
        $0.liveActivity.endAll = { }
        $0.liveActivity.start = { @Sendable content, _ in
          activity.withValue { $0.append("start \(content.activeCount)") }
          return "one"
        }
        $0.liveActivity.update = { @Sendable _, content, _ in
          activity.withValue { $0.append("update \(content.activeCount)") }
        }
        $0.liveActivity.end = { @Sendable _, _, _ in activity.withValue { $0.append("end") } }
      }
    }

    // Work never answers: Home's running chat has its activity.
    agents.silent.setValue([.other])
    var store = makeStore()
    store.send(.task)
    store.send(.home(.task))
    await advanceUntil(clock, step: .milliseconds(500), limit: 6) { !activity.value.isEmpty }
    #expect(activity.value == ["start 1"])

    // Work fails later: its running chat still counts, and Home's too, whatever the pills show.
    agents.silent.setValue([])
    activity.setValue([])
    store = makeStore()
    store.send(.task)
    store.send(.home(.task))
    await waitUntil { list(store).statusSessions?.count == 5 && !list(store).isLoading }
    await advanceUntil(clock, step: .milliseconds(500), limit: 6) { !activity.value.isEmpty }
    agents.failures.setValue([.other: RESTError.unreachable])
    store.send(.home(.serverPicked(.test)))
    store.send(.home(.pulledToRefresh))
    await waitUntil { !list(store).serverNotices.isEmpty && !list(store).isLoading }
    await clock.advance(by: .seconds(2))
    #expect(store.agentStatus?.activeCount == 2)
    #expect(!activity.value.contains("end"))
  }

  @Test func theBadgeCountsEveryServer() async {
    let push = PushClient.inMemory()
    var state = AppFeature.State(
      home: SessionListFeature.State(
        connection: Self.connection(Self.servers[0]), servers: Self.servers,
        filter: SessionFilter(serverID: .test),
        sessions: IdentifiedArray(uniqueElements: agents.chats.value.values.flatMap { $0 })
      )
    )
    let a = Self.id("a", Self.homeDefault), b = Self.id("b", Self.workDefault)
    state.pendingApprovalSessionIDs = [a, b, Self.id("c", Self.workCoder)]
    let store = app(state) { $0.push = push.client }
    store.send(.home(.sessionTapped(a)))
    await waitUntil { push.badgeCount == 2 }
    #expect(store.pendingApprovalSessionIDs == [b, Self.id("c", Self.workCoder)])
  }
}

// MARK: - Fixtures

private extension MergedSessionListTests {
  nonisolated static let allScopes = [homeDefault, homeFamily, workDefault, workCoder]

  nonisolated static func id(_ sessionID: String, _ scope: SessionScope) -> ChatID {
    ChatID(serverID: scope.serverID, profileName: scope.profileName, sessionID: sessionID)
  }

  nonisolated static func chat(
    _ sessionID: String, _ scope: SessionScope, minutesAgo: Double, unread: Bool? = nil,
    pinned: Bool? = nil, active: Bool? = nil, source: String? = nil
  ) -> Session {
    Session(
      id: id(sessionID, scope), title: sessionID,
      updatedAt: now.addingTimeInterval(-minutesAgo * 60), messageCount: 1, unread: unread,
      pinned: pinned, isActive: active, source: source
    )
  }

  nonisolated static func job(_ jobID: String, _ scope: SessionScope) -> CronJob {
    CronJob(
      id: CronJobID(serverID: scope.serverID, profileName: scope.profileName, jobID: jobID),
      name: jobID
    )
  }

  static func connection(_ server: Server, token: String = "tok") -> ServerConnection {
    ServerConnection(serverID: server.id, baseURL: URL(string: server.address)!, auth: .token(token))
  }

  func useServers(_ servers: [Server]) throws {
    preferences.saveServers(servers)
    for server in servers { try keychain.saveSession(server.id, .token("tok")) }
  }

  func list(_ store: StoreOf<AppFeature>) -> SessionListFeature.State { store.home! }

  func app(
    _ state: AppFeature.State = AppFeature.State(),
    _ prepare: @escaping (inout DependencyValues) -> Void = { _ in }
  ) -> StoreOf<AppFeature> {
    Store(initialState: state) {
      AppFeature()
    } withDependencies: {
      $0.preferences = preferences
      $0.keychain = keychain
      $0.chatSnapshot = snapshots
      $0[BearerTokenStores.self] = tokens
      $0.continuousClock = clock
      $0.date = .constant(Self.now)
      $0.sessionListCalendar = Calendar(identifier: .gregorian)
      $0.uuid = .incrementing
      $0.push = PushClient.inMemory().client
      $0.hermesGateway.connect = { @Sendable _ in AsyncStream { _ in } }
      $0.hermesGateway.send = { @Sendable _, _ in .object([:]) }
      agents.stub(&$0)
      prepare(&$0)
    }
  }

  /// The app after a launch, with everything loaded.
  func launchedApp(
    _ prepare: @escaping (inout DependencyValues) -> Void = { _ in }
  ) async -> StoreOf<AppFeature> {
    let store = app(AppFeature.State(), prepare)
    store.send(.task)
    await waitUntil { store.home != nil }
    store.send(.home(.task))
    await waitUntil { store.home?.isLoading == false }
    // The cron jobs land right after the rows, without holding the load open.
    await waitUntil {
      let loaded = list(store).servers.filter { agents.failures.value[$0.id] == nil }.flatMap(\.scopes)
      return agents.count("jobs") == agents.count("chats")
        && Set(list(store).cronJobs.ids)
          .isSuperset(of: loaded.flatMap { agents.jobs.value[$0] ?? [] }.map(\.id))
    }
    return store
  }

  /// A list that knows every server and profile and has no rows yet, so a test decides who
  /// answers first.
  func emptyHome() async -> SessionListFeature.State {
    var home = list(await launchedApp())
    home.sessions = []
    home.statusSessions = nil
    home.cronJobs = []
    return home
  }
}

/// Two fake agents: what each server and profile holds, and every request that came in. Shared
/// with `ServerRoutingTests` and `ServerManagementTests`.
final class FakeAgents: Sendable {
  struct Call: Equatable, Sendable {
    var name: String
    var scope: SessionScope
    var item: String

    init(_ name: String, _ scope: SessionScope, _ item: String = "") {
      self.name = name
      self.scope = scope
      self.item = item
    }
  }

  /// A server missing here has no profiles API.
  let profiles = LockIsolated<[ServerID: [String]]>([:])
  let chats = LockIsolated<[SessionScope: [Session]]>([:])
  /// Chats the server has and the list's page does not: only `GET /api/sessions/{id}` finds them.
  let unlisted = LockIsolated<[SessionScope: [Session]]>([:])
  /// The servers with a ready push plugin.
  let pushServers = LockIsolated<Set<ServerID>>([])
  let archived = LockIsolated<[SessionScope: [Session]]>([:])
  let jobs = LockIsolated<[SessionScope: [CronJob]]>([:])
  /// The pinned chats as the servers report them; `nil` leaves the rows as they are.
  let pinned = LockIsolated<Set<ChatID>?>(nil)
  let failures = LockIsolated<[ServerID: any Error & Sendable]>([:])
  let silent = LockIsolated<Set<ServerID>>([])
  let calls = LockIsolated<[Call]>([])
  let validated = LockIsolated<[ServerID]>([])

  func count(_ name: String, _ scope: SessionScope? = nil) -> Int {
    calls.value.count { $0.name == name && (scope == nil || $0.scope == scope) }
  }

  func scopes(of name: String) -> [SessionScope] {
    calls.value.filter { $0.name == name }.map(\.scope)
  }

  private func note(
    _ name: String, _ connection: ServerConnection, _ profile: String?, _ item: String = ""
  ) async throws -> SessionScope {
    let scope = SessionScope(serverID: connection.serverID, profileName: profile)
    calls.withValue { $0.append(Call(name, scope, item)) }
    if silent.value.contains(scope.serverID) { try await Task.never() }
    if let error = failures.value[scope.serverID] { throw error }
    return scope
  }

  func profileList(_ connection: ServerConnection) async throws -> [Profile] {
    _ = try await note("profiles", connection, nil)
    guard let names = profiles.value[connection.serverID] else { throw RESTError.notFound }
    return names.map { Profile(name: $0, isDefault: $0 == "default") }
  }

  private func page(
    _ connection: ServerConnection, _ profile: String?, _ source: SessionSourceFilter
  ) async throws -> [Session] {
    let scope = try await note(source == .cron ? "cron-runs" : "chats", connection, profile)
    return (chats.value[scope] ?? []).filter { $0.isCron == (source == .cron) }.map { row in
      var row = row
      if let pinned = pinned.value { row.pinned = pinned.contains(row.id) }
      return row
    }
  }

  func stub(_ values: inout DependencyValues) {
    values.hermesProfiles.list = { @Sendable in try await self.profileList($0) }
    values.hermesProfiles.sessions = { @Sendable connection, profile, archived, _, _, _, source in
      guard archived == .only else { return try await self.page(connection, profile, source) }
      return try await self.archived.value[self.note("archived", connection, profile)] ?? []
    }
    values.hermesProfiles.create = { @Sendable connection, name, _ in
      _ = try await self.note("create", connection, nil, name)
    }

    values.hermesREST.validateConnection = { @Sendable connection in
      self.validated.withValue { $0.append(connection.serverID) }
      if let error = self.failures.value[connection.serverID] { throw error }
    }
    values.hermesREST.session = { @Sendable connection, id, profile in
      let scope = try await self.note("lookup", connection, profile, id)
      return ((self.unlisted.value[scope] ?? []) + (self.chats.value[scope] ?? []))
        .first { $0.sessionID == id }
    }
    values.hermesREST.pushPluginStatus = { @Sendable connection in
      self.pushServers.value.contains(connection.serverID) ? .ready : .unknown
    }
    values.hermesREST.registerPush = { @Sendable connection, token, _, _ in
      _ = try await self.note("register", connection, nil, token)
    }
    values.hermesREST.unregisterPush = { @Sendable connection, token in
      _ = try await self.note("unregister", connection, nil, token)
    }
    values.hermesREST.sessions = { @Sendable connection, _, _, _, source in
      try await self.page(connection, nil, source)
    }
    values.hermesREST.archivedSessions = { @Sendable connection, _, _ in
      try await self.archived.value[self.note("archived", connection, nil)] ?? []
    }
    values.hermesREST.search = { @Sendable connection, _, profile in
      let scope = try await self.note("search", connection, profile)
      return [
        Session(id: ChatID(
          serverID: scope.serverID, profileName: scope.profileName, sessionID: "hit"
        )),
      ]
    }
    values.hermesREST.setPinned = { @Sendable connection, id, pinned, profile in
      _ = try await self.note(pinned ? "pin" : "unpin", connection, profile, id)
    }
    values.hermesREST.setUnread = { @Sendable connection, id, unread, profile in
      _ = try await self.note(unread ? "unread" : "read", connection, profile, id)
    }
    values.hermesREST.rename = { @Sendable connection, id, _, profile in
      _ = try await self.note("rename", connection, profile, id)
    }
    values.hermesREST.archive = { @Sendable connection, id, archived, profile in
      _ = try await self.note(archived ? "archive" : "restore", connection, profile, id)
    }
    values.hermesREST.deleteSession = { @Sendable connection, id, profile in
      _ = try await self.note("delete", connection, profile, id)
    }
    values.hermesREST.cronJobs = { @Sendable connection, profile in
      try await self.jobs.value[self.note("jobs", connection, profile)] ?? []
    }
    values.hermesREST.cronJobRuns = { @Sendable connection, id, profile, _ in
      _ = try await self.note("runs", connection, profile, id)
      return []
    }
    values.hermesREST.triggerCronJob = { @Sendable connection, id, profile in
      _ = try await self.note("trigger", connection, profile, id)
    }
    values.hermesREST.pauseCronJob = { @Sendable connection, id, profile in
      _ = try await self.note("pause", connection, profile, id)
    }
    values.hermesREST.resumeCronJob = { @Sendable connection, id, profile in
      _ = try await self.note("resume", connection, profile, id)
    }
    values.hermesREST.deleteCronJob = { @Sendable connection, id, profile in
      _ = try await self.note("delete-job", connection, profile, id)
    }
  }
}
