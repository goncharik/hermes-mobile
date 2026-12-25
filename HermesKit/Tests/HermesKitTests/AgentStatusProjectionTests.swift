import ComposableArchitecture
import Foundation
import Testing

@testable import HermesKit

struct AgentStatusProjectionTests {
  private let base = Date(timeIntervalSince1970: 1_749_600_000)

  private func session(
    _ id: String, minutesAgo: Double, active: Bool = false, source: String? = nil,
    cwd: String? = "/Users/me/dev/hermes"
  ) -> Session {
    Session(
      id: .test(id), title: "Title \(id)", updatedAt: base.addingTimeInterval(-minutesAgo * 60),
      cwd: cwd, isActive: active, source: source
    )
  }

  private func make(
    _ sessions: [Session],
    needsInput: Set<ChatID> = [],
    slotRunning: (id: ChatID, running: Bool)? = nil,
    slotSession: Session? = nil,
    showsTitles: Bool = true,
    profile: String? = "work"
  ) -> AgentStatusProjection? {
    AgentStatusProjection.make(
      sessions: sessions, needsInput: needsInput, slotRunning: slotRunning,
      slotSession: slotSession, showsTitles: showsTitles, profile: { _ in profile }
    )
  }

  @Test func emptyListIsKnown() {
    // An empty unfiltered list is known — not "unknown" (that is `agentStatusInputs`' call,
    // `AppAgentStatusTests.nilWithoutHomeOrBeforeTheFirstUnfilteredFetch`).
    expectNoDifference(
      make([]),
      AgentStatusProjection(rows: [], activeCount: 0, showsTitles: true)
    )
  }

  @Test func rowsCarryTitleWorkspaceStatusAndProfile() {
    let projection = make([
      session("a", minutesAgo: 1, active: true),
      Session(id: "b", preview: "untitled preview", cwd: "  "),
    ])
    expectNoDifference(projection?.rows, [
      WidgetSessionRow(
        sessionID: "a", title: "Title a", workspace: "hermes", status: .working,
        updatedAt: base.addingTimeInterval(-60), profile: "work", server: ServerID.test.rawValue
      ),
      // Untitled → the preview, like the list card; a blank cwd → no workspace (not
      // "No workspace").
      WidgetSessionRow(
        sessionID: "b", title: "untitled preview", workspace: nil, status: .idle,
        profile: "work", server: ServerID.test.rawValue
      ),
    ])
  }

  @Test func cronSessionsAreExcluded() {
    let projection = make([
      session("cron", minutesAgo: 0, active: true, source: "cron"),
      session("chat", minutesAgo: 5),
    ])
    #expect(projection?.rows.map(\.sessionID) == ["chat"])
    #expect(projection?.activeCount == 0)
    #expect(projection?.headline == nil)
  }

  @Test func sortsNeedsInputThenWorkingThenNewestFirst() {
    let projection = make(
      [
        session("idle-old", minutesAgo: 30),
        session("working-old", minutesAgo: 20, active: true),
        session("idle-new", minutesAgo: 1),
        session("needs-old", minutesAgo: 40),
        session("working-new", minutesAgo: 2, active: true),
        Session(id: "idle-undated", title: "x"),
      ],
      needsInput: ["needs-old"]
    )
    #expect(projection?.rows.map(\.sessionID) == [
      "needs-old", "working-new", "working-old", "idle-new", "idle-old",
    ])
  }

  @Test func equalDatesKeepServerOrder() {
    let projection = make([
      session("first", minutesAgo: 3),
      session("second", minutesAgo: 3),
    ])
    #expect(projection?.rows.map(\.sessionID) == ["first", "second"])
  }

  @Test func capsRowsAtFiveButCountsEveryActiveSession() {
    let sessions = (0..<8).map { session("s\($0)", minutesAgo: Double($0), active: true) }
    let projection = make(sessions)
    #expect(projection?.rows.count == WidgetSessionSnapshot.maxRows)
    #expect(projection?.rows.map(\.sessionID) == ["s0", "s1", "s2", "s3", "s4"])
    #expect(projection?.activeCount == 8)
  }

  @Test func activeCountIsNeedsInputUnionWorking() {
    let projection = make(
      [
        session("both", minutesAgo: 1, active: true),
        session("needs", minutesAgo: 2),
        session("working", minutesAgo: 3, active: true),
        session("idle", minutesAgo: 4),
      ],
      // An id that isn't in the list doesn't count: there is no row to headline.
      needsInput: ["both", "needs", "elsewhere"]
    )
    #expect(projection?.activeCount == 3)
  }

  @Test func headlinePrefersNeedsInputOverNewerWorking() {
    let projection = make(
      [session("working", minutesAgo: 0, active: true), session("needs", minutesAgo: 60)],
      needsInput: ["needs"]
    )
    #expect(projection?.headline?.sessionID == "needs")
    #expect(projection?.activityContent?.status == .needsInput)
  }

  @Test func headlineIsTheNewestWorkingWithoutNeedsInput() {
    let projection = make([
      session("idle", minutesAgo: 0),
      session("working-old", minutesAgo: 10, active: true),
      session("working-new", minutesAgo: 5, active: true),
    ])
    #expect(projection?.headline?.sessionID == "working-new")
    #expect(projection?.activityContent?.status == .working)
  }

  @Test func noHeadlineWhenNothingIsActive() {
    let projection = make([session("idle", minutesAgo: 0)])
    #expect(projection?.headline == nil)
    #expect(projection?.activeCount == 0)
  }

  @Test func slotRunningOverridesThePolledFlag() {
    let sessions = [
      session("slot", minutesAgo: 5, active: false),
      session("other", minutesAgo: 1, active: true),
    ]
    let started = make(sessions, slotRunning: (id: "slot", running: true))
    #expect(started?.rows.first { $0.sessionID == "slot" }?.status == .working)
    #expect(started?.activeCount == 2)

    // The slot's turn ended before the poll caught up: the stale `isActive` is ignored.
    let stopped = make(
      [session("slot", minutesAgo: 5, active: true)], slotRunning: (id: "slot", running: false)
    )
    #expect(stopped?.rows.first?.status == .idle)
    #expect(stopped?.activeCount == 0)
  }

  /// A new chat the list hasn't fetched since it was created: the slot is its row while it
  /// runs or needs input, so the first turn counts at once. An idle unlisted slot adds nothing,
  /// and a listed slot is never duplicated.
  @Test func anUnlistedActiveSlotGetsARow() {
    let slot = Session(id: "new", preview: "first prompt")
    let running = make(
      [session("old", minutesAgo: 5)], slotRunning: (id: "new", running: true), slotSession: slot
    )
    #expect(running?.rows.map(\.sessionID) == ["new", "old"])
    #expect(running?.headline?.title == "first prompt")
    #expect(running?.headline?.status == .working)
    #expect(running?.activeCount == 1)

    let needsInput = make(
      [], needsInput: ["new"], slotRunning: (id: "new", running: false), slotSession: slot
    )
    #expect(needsInput?.headline?.status == .needsInput)

    let idle = make([], slotRunning: (id: "new", running: false), slotSession: slot)
    #expect(idle?.rows.isEmpty == true)

    let listed = make(
      [session("new", minutesAgo: 1)], slotRunning: (id: "new", running: true), slotSession: slot
    )
    #expect(listed?.rows.map(\.title) == ["Title new"])
  }

  /// An untitled new chat is named by its whole first prompt — a pasted log here. The rows keep
  /// its first line, cut, so the activity content stays far under ActivityKit's ~4 KB.
  @Test func aMultiKilobyteFirstPromptIsClampedForBothSurfaces() throws {
    let line = String(repeating: "error: build failed at step 42 ", count: 60)
    let prompt = line + "\n" + String(repeating: "stack frame\n", count: 300)
    #expect(prompt.utf8.count > 4096)
    let slot = Session(id: "new", preview: prompt, cwd: "/" + String(repeating: "deep", count: 500))
    let projection = make([], slotRunning: (id: "new", running: true), slotSession: slot)

    let headline = try #require(projection?.headline)
    #expect(headline.title.unicodeScalars.count == AgentStatusProjection.maxTextScalars)
    #expect(headline.title.hasPrefix("error: build failed"))
    #expect(headline.title.hasSuffix("…"))
    #expect(headline.workspace?.unicodeScalars.count == AgentStatusProjection.maxTextScalars)
    let content = try #require(projection?.activityContent)
    #expect(content.headlineTitle == headline.title)
    #expect(try JSONEncoder().encode(content).count < 1024)

    // A short first line is kept whole.
    let short = make(
      [], slotRunning: (id: "new", running: true),
      slotSession: Session(id: "new", preview: "fix it\nthen run tests")
    )
    #expect(short?.headline?.title == "fix it")
  }

  @Test func activityContentCarriesTheHeadline() {
    let projection = make([session("a", minutesAgo: 1, active: true)])
    expectNoDifference(
      projection?.activityContent,
      AgentActivityContent(
        activeCount: 1, headlineTitle: "Title a",
        headlineSessionID: "a", headlineProfile: "work",
        headlineServerID: ServerID.test.rawValue, status: .working
      )
    )
  }

  @Test func titleOmittedFromTheActivityWhenShowTitlesIsOff() {
    let projection = make([session("a", minutesAgo: 1, active: true)], showsTitles: false)
    #expect(projection?.activityContent?.headlineTitle == nil)
    // The Home Screen widgets keep the title.
    #expect(projection?.rows.first?.title == "Title a")
    // Flipping the pref is a projection change (the activity updates through the edge).
    #expect(projection != make([session("a", minutesAgo: 1, active: true)], showsTitles: true))
  }

  @Test func noActivityContentAtZeroActive() {
    #expect(make([session("idle", minutesAgo: 1)])?.activityContent == nil)
    #expect(make([])?.activityContent == nil)
  }
}

@MainActor
struct AppAgentStatusTests {
  private let connection = ServerConnection(
    baseURL: URL(string: "http://mac.tailnet:9119")!, token: "tok"
  )

  private func home(
    statusSessions: IdentifiedArrayOf<Session>?, profilesSupported: Bool = false
  ) -> SessionListFeature.State {
    SessionListFeature.State(
      connection: connection, statusSessions: statusSessions, profilesSupported: profilesSupported
    )
  }

  @Test func nilWithoutHomeOrBeforeTheFirstUnfilteredFetch() {
    #expect(AppFeature.State().agentStatus == nil)
    #expect(AppFeature.State(home: home(statusSessions: nil)).agentStatus == nil)
    #expect(AppFeature.State(home: home(statusSessions: [])).agentStatus != nil)
  }

  @Test func readsStatusSessionsNotTheSearchResults() {
    var list = home(statusSessions: [Session(id: "all", isActive: true)])
    list.sessions = [Session(id: "hit")]
    list.searchQuery = "hit"
    let status = AppFeature.State(home: list).agentStatus
    #expect(status?.rows.map(\.sessionID) == ["all"])
    #expect(status?.activeCount == 1)
  }

  @Test func pendingApprovalsAndTheSlotsCardNeedInput() {
    var state = AppFeature.State(
      home: home(statusSessions: [Session(id: "pushed"), Session(id: "slot")]),
      pendingApprovalSessionIDs: ["pushed"]
    )
    #expect(state.agentStatus?.activeCount == 1)
    var chat = ChatFeature.State(connection: connection, resumeStoredID: "slot")
    chat.present(.approval(ApprovalRequest(command: "rm foo", choices: ["once", "deny"])))
    state.liveChat = chat
    #expect(state.agentStatus?.activeCount == 2)
  }

  @Test func slotRunningOverridesOnlyItsOwnRow() {
    var chat = ChatFeature.State(connection: connection, resumeStoredID: "s1", profileName: "work")
    chat.isSending = true
    var state = AppFeature.State(
      home: home(
        statusSessions: [Session(id: .test("s1", profile: "work"), isActive: false)],
        profilesSupported: true
      ),
      liveChat: chat
    )
    #expect(state.agentStatus?.rows.map(\.status) == [.working])
    #expect(state.agentStatus?.rows.map(\.profile) == ["work"])

    // The same id opened under another profile is a different session.
    state.liveChat?.profileName = "personal"
    #expect(state.agentStatus?.rows.first { $0.profile == "work" }?.status == .idle)
  }

  /// A new chat goes to the last used server and profile, whose rows the list may not have yet.
  /// Its turn counts all the same, and its row links to the chat's own profile.
  @Test func aRunningChatOfAnotherProfileThanTheListCounts() {
    var chat = ChatFeature.State(connection: connection, resumeStoredID: "new", profileName: "work")
    chat.isSending = true
    var state = AppFeature.State(
      home: home(statusSessions: [Session(id: "old", isActive: true)], profilesSupported: true),
      liveChat: chat
    )
    #expect(state.agentStatus?.activeCount == 2)
    #expect(state.agentStatus?.rows.first { $0.sessionID == "new" }?.profile == "work")
    #expect(state.agentStatus?.rows.first { $0.sessionID == "old" }?.profile == "default")

    // Its turn ended: the list still doesn't carry it, so its row goes.
    state.liveChat?.isSending = false
    #expect(state.agentStatus?.rows.map(\.sessionID) == ["old"])

    // A chat on another server counts while that server is listed. This one has no profiles API,
    // so its row names no profile.
    var elsewhere = ChatFeature.State(
      connection: ServerConnection(
        serverID: .other, baseURL: connection.baseURL, auth: .token("tok-2")
      ),
      resumeStoredID: "new", profileName: nil
    )
    elsewhere.isSending = true
    state.liveChat = elsewhere
    #expect(state.agentStatus?.rows.map(\.sessionID) == ["old"])
    state.home?.servers.append(ListServer(server: Server(id: .other, address: "http://other:9119")))
    #expect(state.agentStatus?.activeCount == 2)
    #expect(state.agentStatus?.rows.first { $0.sessionID == "new" }?.status == .working)
    #expect(state.agentStatus?.rows.first { $0.sessionID == "new" }?.profile == nil)
  }

  /// A new chat's first turn: its session isn't in the list yet (the compact list doesn't poll
  /// while the chat is pushed), yet it counts and headlines, titled by its first prompt.
  @Test func aNewChatNotYetListedCountsWhileRunning() {
    var chat = ChatFeature.State(connection: connection, profileName: nil, composerText: "")
    chat.liveSessionID = "new"
    chat.transcript = [
      ChatRow(id: UUID(), kind: .message(role: .user, text: "  fix the build  ", isComplete: true)),
    ]
    chat.isSending = true
    let state = AppFeature.State(
      home: home(statusSessions: [Session(id: "old")]), liveChat: chat
    )
    #expect(state.agentStatus?.activeCount == 1)
    #expect(state.agentStatus?.headline?.sessionID == "new")
    #expect(state.agentStatus?.headline?.title == "fix the build")
  }

  @Test func showTitlesPrefFeedsTheProjection() {
    var state = AppFeature.State(home: home(statusSessions: [Session(id: "s1", title: "T", isActive: true)]))
    #expect(state.agentStatus?.activityContent?.headlineTitle == "T")
    state.liveActivityShowsTitles = false
    #expect(state.agentStatus?.activityContent?.headlineTitle == nil)
  }
}
