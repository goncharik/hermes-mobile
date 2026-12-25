import Foundation

/// What the widgets and the aggregate Live Activity show, derived purely from what the app
/// already knows: the session list's unfiltered rows, the needs-input set and the live slot's
/// running flag. The ONE source both surfaces sync from (`AppFeature.State.agentStatus`).
///
/// Carries no timestamps of its own (`freshUntil` and "now" are stamped at write time), so the
/// `agentStatus` edge fires only on a real change.
public struct AgentStatusProjection: Equatable, Sendable {
  /// The top `WidgetSessionSnapshot.maxRows` interactive sessions, in display order:
  /// needs-input, then working, then `updatedAt` newest first. Titles and workspaces are
  /// `clamped`, so neither the mirror nor the activity content grows with them.
  public var rows: [WidgetSessionRow]
  /// Interactive sessions that need input or are working — the whole list, not just `rows`.
  public var activeCount: Int
  /// The "Show session titles" pref. Kept here (not applied to `rows`) so flipping it is a
  /// projection change: the Live Activity drops the title, the Home Screen widgets don't.
  public var showsTitles: Bool

  public init(rows: [WidgetSessionRow], activeCount: Int, showsTitles: Bool) {
    self.rows = rows
    self.activeCount = activeCount
    self.showsTitles = showsTitles
  }

  /// The session the Live Activity headlines: the first row when it is active (rows sort
  /// needs-input, then working, first); `nil` when nothing is active.
  public var headline: WidgetSessionRow? {
    rows.first.flatMap { Self.isActive($0) ? $0 : nil }
  }

  /// Builds the projection from a known unfiltered list (an empty one included). "Unknown" —
  /// no unfiltered list yet — is decided before this, by `AppFeature.State.agentStatusInputs`.
  ///
  /// - Parameters:
  ///   - sessions: the list's rows of every server and profile, whatever the pills show
  ///     (`SessionListFeature.State.statusSessions`).
  ///   - needsInput: `AppFeature.State.needsInputSessionIDs`.
  ///   - slotRunning: the live slot's session id and running flag; it overrides that row's
  ///     polled `isActive` (the slot's events are authoritative). `nil` when there is no slot,
  ///     its id hasn't resolved, or its server is not listed.
  ///   - slotSession: the live slot as a row, used only when `sessions` doesn't carry its id
  ///     yet (a new chat the list hasn't fetched since it was created) and the slot is running
  ///     or needs input — so the first turn of a new chat counts at once.
  ///   - showsTitles: the "Show session titles" pref.
  ///   - profile: a chat's wire profile (`nil` on a server without the profiles API), stamped on
  ///     its row for the `openSession` link.
  ///   - finishedByPush: sessions a turn-complete / error push reported over while the app was
  ///     backgrounded (`AppFeature.State.pushFinishedSessionIDs`). Overrides the live slot's
  ///     running flag and its needs-input card, both stale with its socket down; the list row
  ///     was patched by the push itself.
  ///
  /// The two sets may hold a chat whose profile is not known (a push names only a session), so
  /// they are matched with `ChatID.matches`.
  public static func make(
    sessions: [Session],
    needsInput: Set<ChatID>,
    slotRunning: (id: ChatID, running: Bool)?,
    slotSession: Session? = nil,
    showsTitles: Bool,
    profile: (ChatID) -> String?,
    finishedByPush: Set<ChatID> = []
  ) -> AgentStatusProjection {
    var slotRunning = slotRunning
    if let slot = slotRunning, finishedByPush.containsMatch(slot.id) {
      slotRunning = (slot.id, false)
    }
    // A turn that ended has no prompt open either: the slot's card is as stale as its flag
    // (answered elsewhere while the socket was down).
    let needsInput = needsInput.filter { !finishedByPush.containsMatch($0) }
    var sessions = sessions
    if let slotSession, let slotRunning, slotSession.id == slotRunning.id,
      slotRunning.running || needsInput.containsMatch(slotSession.id),
      !sessions.contains(where: { $0.id == slotSession.id }) {
      sessions.append(slotSession)
    }
    let ranked = sessions.enumerated()
      .filter { !$0.element.isCron }
      .map { offset, session in
        let isWorking = slotRunning?.id == session.id
          ? slotRunning?.running == true
          : session.isActive == true
        let status = SessionStatus(
          needsInput: needsInput.containsMatch(session.id),
          isWorking: isWorking,
          // The widgets paint no unread state; leaving it out keeps a read/unread flip from
          // churning the mirror.
          isUnread: false
        )
        return (offset: offset, row: WidgetSessionRow(
          sessionID: session.sessionID,
          title: clamped(session.displayName),
          workspace: session.workspaceName.map(clamped),
          status: status,
          updatedAt: session.updatedAt,
          profile: profile(session.id),
          server: session.id.serverID.rawValue
        ))
      }
      .sorted { lhs, rhs in
        let lhsRank = rank(lhs.row.status), rhsRank = rank(rhs.row.status)
        if lhsRank != rhsRank { return lhsRank < rhsRank }
        let lhsDate = lhs.row.updatedAt ?? .distantPast
        let rhsDate = rhs.row.updatedAt ?? .distantPast
        if lhsDate != rhsDate { return lhsDate > rhsDate }
        return lhs.offset < rhs.offset  // server order breaks ties: deterministic
      }
      .map(\.row)
    return AgentStatusProjection(
      rows: Array(ranked.prefix(WidgetSessionSnapshot.maxRows)),
      activeCount: ranked.filter(isActive).count,
      showsTitles: showsTitles
    )
  }

  /// The aggregate Live Activity's content, or `nil` when nothing is active (the activity
  /// ends). The headline's title is omitted when "Show session titles" is off; the banner then
  /// shows only the status.
  public var activityContent: AgentActivityContent? {
    guard activeCount > 0, let headline else { return nil }
    return AgentActivityContent(
      activeCount: activeCount,
      headlineTitle: showsTitles ? headline.title : nil,
      headlineSessionID: headline.sessionID,
      headlineProfile: headline.profile,
      headlineServerID: headline.server,
      status: headline.status == .needsInput ? .needsInput : .working
    )
  }

  /// The most Unicode scalars a row's title or workspace keeps. ActivityKit refuses (start) or
  /// drops (update) content over ~4 KB, and an untitled session's name is its whole first
  /// prompt; a bounded scalar count bounds the encoded bytes whatever the text.
  static let maxTextScalars = 120

  /// `text`'s first line, cut to `maxTextScalars` (the last one an ellipsis when cut).
  static func clamped(_ text: String) -> String {
    let line = text.prefix { !$0.isNewline }
    guard line.unicodeScalars.count > maxTextScalars else { return String(line) }
    var scalars = String.UnicodeScalarView()
    scalars.append(contentsOf: line.unicodeScalars.prefix(maxTextScalars - 1))
    return String(scalars) + "…"
  }

  private static func isActive(_ row: WidgetSessionRow) -> Bool {
    row.status == .needsInput || row.status == .working
  }

  private static func rank(_ status: SessionStatus) -> Int {
    switch status {
    case .needsInput: 0
    case .working: 1
    case .unread, .idle: 2
    }
  }
}
