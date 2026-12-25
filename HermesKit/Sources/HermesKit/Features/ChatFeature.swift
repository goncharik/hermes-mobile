import ComposableArchitecture
import Foundation

/// Layout constants for the chat column (#80). Lives in HermesKit so the view and the
/// measured layout tests read ONE value.
public enum ChatLayout {
  /// The readable-width cap on full-width content in wide (iPad regular) layouts: the
  /// transcript, footer, cards, panels, and composer are wrapped in one OUTER container
  /// limited to this width and centered, and `ConnectionView`'s onboarding form uses the
  /// same cap for the same reason. Phone widths are below the cap, so compact rendering is
  /// unchanged. The cap is never applied to table cells — those stay under
  /// `CappedWidthLayout` (see `docs/features/markdown-rendering.md`).
  public static let readableMaxWidth: CGFloat = 760
}

/// The live chat surface for one session. Owns the WebSocket lifecycle, folds the
/// gateway event stream into a transcript, sends prompts, and reconnects with backoff.
///
/// Session bootstrap (unified): the first `gateway.ready` with no stored id sends
/// `session.create`; any ready *with* a stored id (resume entry, or a reconnect after
/// we've learned the id) sends `session.resume`. History is hydrated over REST.
///
/// Streaming fold rules are verified against the M0 probe: message events carry no id,
/// so a single in-flight assistant row is tracked; `session_id` is frame-level.
@Reducer
public struct ChatFeature {
  @ObservableState
  public struct State: Equatable {
    /// Rows rendered when the chat first opens / after a wholesale hydrate (the bottom window).
    static let initialWindow = 50
    /// Rows revealed per `.loadOlderRequested` (scroll-up).
    static let pageSize = 50

    public var connection: ServerConnection
    /// The profile this chat is scoped to, seeded from `SessionListFeature.State
    /// .scopedProfileName`: the literal selected name (including `"default"`, #114) whenever
    /// the agent has the profiles API, threaded verbatim into `session.create` and every
    /// session-scoped RPC (#212) — each built by `GatewayParams.session`, which adds `profile`
    /// only on methods whose Hermes contract declares it (incl. the #17 heal's resume and replay,
    /// and branch create). `nil` means the profiles API is unsupported (or not yet probed) —
    /// the `profile` param is omitted, so the server uses its launch profile and requests stay
    /// byte-identical for single-profile agents.
    public var profileName: String?
    public var title: String?
    public var transcript: IdentifiedArrayOf<ChatRow>
    /// Index of the oldest currently-rendered row — the top of the client-side rendering
    /// window over the full in-memory `transcript`. There is NO network pagination: the
    /// server returns the full history in one `session.resume` payload, so this is purely a
    /// client-side window to bound relayout cost on long chats. Defaults to the bottom window
    /// (`max(0, count - initialWindow)`), grows downward as the user pulls in older rows via
    /// `.loadOlderRequested`, and is reset to the bottom window on every wholesale transcript
    /// replace (hydrate). The view renders `visibleRows`, never `transcript` directly.
    ///
    /// This is the RAW start: `visibleRows` snaps it down to the containing turn's user row —
    /// at most one page (`snappedWindowStart`) — so a turn's fold header is not orphaned. Kept
    /// raw so the "parked at the bottom window" checks keep comparing like with like.
    public var windowStart: Int
    /// The user's turn-fold / run-summary choices (tool-call display plan, Phase B). In memory
    /// only, keyed by ordinals so a hydrate's id rewrite leaves them intact; a new slot (another
    /// session, logout) starts empty and `.teardown` clears it.
    public var fold: FoldExpansion
    public var composerText: String
    public var status: Status
    public var errorBanner: String?
    public var isSending: Bool
    /// True while a turn is in flight — the same signal that powers the `runningChanged`
    /// delegate (set on submit/`message.start`, cleared on complete/error/interrupt, and
    /// reconciled from the authoritative `session.resume` `running` flag on hydrate).
    /// The app-level slot policy reads this: a RUNNING chat keeps its slot (socket and
    /// streaming effects) across a nav pop; an idle one is torn down.
    public var isRunning: Bool { isSending }
    /// A blocking request from the agent (approval/clarify/secret). While set, `canSend` is
    /// false and a card is the focal point — and `ChatView` hands the keyboard back so the
    /// card gets the fixed region (the composer's *field* stays live for a draft; only
    /// sending is blocked).
    ///
    /// **Raise it through ``present(_:)``**, never by assigning here: the assignment alone
    /// leaves ``pendingInteractionToken`` behind, and a replacement card would then inherit
    /// the previous one's `@State` — its scroll offset, its "Approve all" toggle, or, worst,
    /// a typed sudo password. `internal(set)` so that is structural rather than a convention
    /// for everything outside HermesKit (the app target, where the view identity lives, now
    /// *cannot* assign one without the token). Assigning `nil` to dismiss is fine — a card
    /// that is gone has no identity to keep.
    public internal(set) var pendingInteraction: PendingInteraction?
    /// Does the standing card earn layout priority over the transcript? `ChatView` gives it to
    /// the cards built to absorb the squeeze AND tall enough to need it: an approval (its
    /// command) and a multi-question clarify (up to five sections) — priority buys their
    /// bounded region readable lines. A single-question clarify and the secret card hug a
    /// short form, so priority there would only take room from the transcript.
    public var isCompressibleCardPending: Bool {
      switch pendingInteraction {
      case .approval: return true
      case let .clarify(request): return request.isMultiQuestion
      case .secret, .none: return false
      }
    }
    /// Monotonic count of blocking requests *presented* — bumped by ``present(_:)`` every
    /// time a card is raised, never reset. The view uses it as the card's identity so a
    /// replacement always gets fresh `@State` (its "Approve all" toggle off, its command
    /// scrolled to the top, a secret prompt's typed value gone). Identity cannot come from
    /// the request itself: a queued replacement can be *equal* to the card it replaces — an
    /// agent retrying the same command — and a value-derived id would be unchanged for
    /// exactly that pair, which is the one case where the replacement does not pass through
    /// `nil` first. `internal(set)` so the invariant "every presentation bumps the token" is
    /// enforceable: outside HermesKit the only way to raise a card is ``present(_:)``.
    public internal(set) var pendingInteractionToken: Int
    /// Raise a blocking card, bumping ``pendingInteractionToken`` so the view rebuilds.
    /// Every presentation goes through here; dismissal is a plain `pendingInteraction = nil`
    /// (a card that is gone has no identity to keep).
    public mutating func present(_ interaction: PendingInteraction) {
      pendingInteraction = interaction
      pendingInteractionToken &+= 1
      // A raised card wins over a pending new-chat focus (#187): the card is the focal point
      // and the composer is about to resign anyway (`blockingCardToken`).
      composerFocusRequest = nil
    }
    /// Open v7 server requests (`PendingServerRequest`), oldest first — the `open_requests`
    /// order. **While non-empty, its head IS the presented card** (raised through
    /// ``present(_:)``); the rest wait their turn. A new arrival appends; answering it,
    /// `expired`, a matching `request.cancel` or turn end removes it, and the next head is
    /// presented with a fresh token. Every v7 hydrate reconciles it with the server's
    /// `open_requests` (absence is authoritative, whatever `running` says). Per slot,
    /// unpersisted.
    public internal(set) var serverRequests: IdentifiedArrayOf<PendingServerRequest>
    /// The srq id whose `request.answer` is in flight. The card stays up until the server
    /// confirms (`ok` / `expired`) so a failed answer leaves it answerable; this guards a
    /// second tap meanwhile from sending a second answer.
    var answeringServerRequestID: String?
    /// The echo rows of legacy `approval.respond`s sent in this turn. Emptied by
    /// `clearStalePrompts` (turn end, a `running == false` hydrate): the events that dismiss
    /// a standing approval card. A failed respond re-raises its card (#204) only while its
    /// row is still listed — never fenced on `isSending`, which a socket drop clears while
    /// the turn, and its approval, may still be open.
    var legacyApprovalAnswersThisTurn: Set<ChatRow.ID> = []
    /// The server request behind the presented card, if the card is one (`nil` for a legacy
    /// `*.request` card or the push-tap recovered approval).
    public var presentedServerRequest: PendingServerRequest? {
      pendingInteraction == nil ? nil : serverRequests.first
    }
    /// Replace the presented card's payload with a re-delivered copy of the SAME server
    /// request (same srq id) WITHOUT bumping ``pendingInteractionToken`` — the card keeps its
    /// `@State` (scroll offset, typed text, selections). **The one sanctioned exception to
    /// "raise a card through ``present(_:)``"**: it never raises a different card, so the
    /// token's identity contract holds. A no-op for any other id.
    mutating func refreshPresented(_ request: PendingServerRequest) {
      guard presentedServerRequest?.id == request.id else { return }
      pendingInteraction = request.kind
    }
    /// After the presented head left the queue: raise the new head (fresh token) or dismiss.
    mutating func presentNextServerRequest() {
      if let head = serverRequests.first {
        present(head.kind)
      } else {
        pendingInteraction = nil
      }
    }
    /// One-shot push-tap approval-recovery hint (client-side workaround for hermes-agent
    /// #30: on a legacy agent an `approval.request` that fired while the socket was down is
    /// gone — `session.resume` does not re-surface it; v7 replays it in `open_requests`). Set by
    /// `AppFeature` when an approval-typed push tap puts this session's chat on screen;
    /// consumed (reset to `false`) by the next hydrate. On a legacy server that hydrate
    /// synthesizes a generic command-less approval card when the turn is still `running` and
    /// no real blocking request arrived over the socket; on v7 the hydrate's `open_requests`
    /// replay restores the real card instead, and an empty replay means nothing to recover
    /// (no card). Transient: deliberately NOT persisted in
    /// `ChatSnapshotClient` (a snapshot repaint must never resurrect a card), and cleared
    /// by a real approval (`.approvalRequest` or a v7 `.serverRequest`), by answering one, and
    /// at turn end (the real event wins — no later re-synthesis).
    public var expectsPendingApproval: Bool
    /// The tool/skill row whose detail sheet is open, if any — opened from an expanded call
    /// body's "Show all" (`toolTapped`).
    public var presentedTool: ChatRow?
    /// Current model + reasoning effort (from `session.info`), shown in the composer chip.
    public var model: String?
    public var reasoningEffort: String?
    /// The profile-scoped approval policy shown by the composer lightning menu.
    public var approvalMode: ApprovalMode?
    public var displayedApprovalMode: ApprovalMode? {
      (desktopContract ?? 0) >= 3 ? approvalMode : nil
    }
    /// A single explicit write may be outstanding; scoped reads confirm passive updates.
    public var approvalModePending: Bool
    /// Latest server policy to restore if the single in-flight write fails.
    var approvalModeRollback: ApprovalMode?
    /// Rollback target for an in-flight `config.set`, keyed by config key — the value the
    /// SERVER last confirmed, captured before the FIRST optimistic pick of a run. A second
    /// same-key pick must NOT capture the first pick's still-unconfirmed value: when the first
    /// is superseded (`CancelID.configSet`) and the second is then rejected, rolling back to it
    /// would leave the chip showing a value the server never accepted. Written on a pick, and
    /// dropped again either by the rollback (`.configSetFailed`) or by the next authoritative
    /// confirmation of that key (`session.info` / hydrate), after which the chip IS the server's
    /// value and the next pick captures it fresh. Internal and unpersisted.
    var pendingConfigRollback: [String: String?]
    /// The live session's `session.mutate` fences on a session-authority host (#157), from the
    /// hydrate snapshot, `session.info` and mutation receipts. Nil until learned (or after a heal
    /// swapped the live id): the pick then reads them with a message-less `session.resume`.
    var sessionFences: SessionFences?
    /// A guarded model switch the host asked to confirm (`confirmation_required`, cost / data
    /// policy / large context). Re-picking the SAME model sends its one-time token. Never
    /// auto-confirmed.
    var pendingModelConfirmation: ModelConfirmation?

    struct ModelConfirmation: Equatable, Sendable {
      let model: String
      let provider: String?
      let token: String
    }
    /// Latest context-window usage (from `session.info` / `message.complete`), driving the
    /// composer's context pill. `nil` until the agent reports usage (old agents never do).
    public var usage: Usage?
    /// The model/reasoning picker sheet, when open (#81, #130). An `@Presents` child like
    /// `filePreview`: dismissing it cancels an in-flight `model.options` load via `.ifLet`.
    /// Selection stays here — the child forwards row taps as delegate actions. Transient and
    /// never persisted.
    @Presents public var modelPicker: ModelPickerFeature.State?
    /// The file preview sheet raised by a `hermes-file:` link tap, when open. A deliberately
    /// `@Presents` child of this feature: dismissing it must cancel an in-flight
    /// read or a multi-megabyte Share download, and `.ifLet` auto-cancellation gives exactly
    /// that. Transient and never persisted — `ChatSnapshot` carries no trace of it.
    @Presents public var filePreview: FilePreviewFeature.State?
    /// Draft text for the rename alert. `nil` = alert closed; non-nil = alert open
    /// with the in-progress title (Task 4).
    public var renameDraft: String?
    /// The ⋯ menu's Archive/Delete confirmation — the session list's destructive-actions
    /// idiom (`ConfirmationDialogState`, presented as a bottom action sheet).
    @Presents public var confirmationDialog: ConfirmationDialogState<Action.Dialog>?
    /// Mirror of the session list's `deleteSupported` (server-wide capability): seeded and
    /// kept in sync by `AppFeature`; a 404/405 from this chat's own delete flips it off here
    /// and `AppFeature` flips the list's flag (`sessionRemovalFinished`). Default `true`,
    /// like the list.
    public var deleteSupported: Bool = true
    /// The chat an Archive/Delete from the ⋯ menu is in flight for (the PARENT runs the
    /// REST call — see `Delegate.removeSession`). Kept as the id, not a flag, so the parent
    /// can route the reply to this chat even if the #17 heal recreated the session meanwhile
    /// (`chatID` no longer matches). Cleared when the parent re-injects a failure; on
    /// success the parent tears the slot down.
    public var removingSessionID: ChatID?
    /// Both ⋯ menu items disable while a removal is in flight, so a second confirmation
    /// can't double-fire.
    public var isRemovingSession: Bool { removingSessionID != nil }
    /// Token of the copy target most recently tapped — a code block (#9) or a whole
    /// message row (`ChatFeature.rowCopyToken(_:)`, #34) — for the transient "copied"
    /// checkmark. Cleared by a clock-driven effect; the latest copy owns the feedback.
    public var recentlyCopiedToken: String?
    /// Non-`nil` while the transient "Session ID copied" toast is showing. Purely transient
    /// confirmation state: raised by a copy, cleared by the timed expiry. It's a counter
    /// rather than a `Bool` so a re-copy while the toast is already up is still an
    /// observable change — that's what re-announces the copy to VoiceOver (a `Bool` would
    /// stay `true` and the announcement would be swallowed).
    public var copiedIDToastToken: Int?
    /// Voice-input recording lifecycle (#7).
    public var recording: RecordingState
    /// Rolling window of normalized (0...1) mic amplitudes driving the recording waveform.
    public var waveformLevels: [Float]
    /// Seconds elapsed while recording, for the composer's mm:ss readout.
    public var recordingSeconds: Int
    /// Seconds elapsed in the in-flight turn. Ticked by a cancellable `continuousClock` loop
    /// while a turn runs (seeded from the persisted turn anchor on a running hydrate); reset
    /// to 0 at every turn terminal. Turn-level, never row data.
    public var turnSeconds: Int
    /// The agent's latest spinner frame (`thinking.delta` — `ಠ_ಠ pondering…`, or a
    /// provider-wait line), trimmed; `nil` when empty. REPLACED by every frame, never
    /// appended, never persisted, never written into a row (it is not reasoning). Cleared on
    /// `tool.start`, `message.delta` and every turn terminal.
    public var turnActivityLabel: String?
    /// The latest `status.update` line (context-size / compaction notices) for the live
    /// turn. Transient: cleared at `message.start` and every turn terminal.
    public var turnStatus: String?
    /// Files staged for the next message (#8), uploaded on submit.
    public var attachments: [ComposerAttachment]
    /// Set once the agent rejects an attach RPC as unknown (`-32601`) — too old to support
    /// uploads. Hides the attach affordance for the rest of the session.
    public var attachmentsUnsupported: Bool
    /// The slash-command catalog (`commands.catalog`), fetched once per screen when the
    /// session becomes ready (#36). `nil` until loaded — a transient fetch failure leaves
    /// it `nil` and the next hydrate naturally retries.
    public var commandCatalog: CommandCatalog?
    /// Set once the agent rejects `commands.catalog` as unknown (`-32601`) — too old for
    /// slash commands. Suppresses future catalog fetches; typed `/text` then goes out as a
    /// plain prompt, byte-identical to the pre-feature behavior (backward-compat guard).
    public var commandsUnsupported: Bool
    /// Whether the agent accepts the extended reasoning levels `max`/`ultra` (upstream #62650,
    /// 2026-07-12). Optimistically `true`: unlike the attach/commands gates there is no probe —
    /// an older gateway answers a `config.set {key:"reasoning"}` with server error 4002
    /// `unknown reasoning value: <v>`, so this flips only on that verdict
    /// (`GatewayError.isUnknownReasoningValue`), never on a transport failure or any other
    /// server error. Per chat slot and unpersisted (same lifetime as `commandsUnsupported`): a
    /// fresh slot re-offers the levels, so an agent upgrade is picked up on the next chat (#81).
    public var extendedReasoningSupported: Bool
    /// True while a `slash.exec`/`command.dispatch` round-trip is outstanding (#36).
    ///
    /// A slash exec locks the composer (`isSending`) but is explicitly **NOT a turn**: no
    /// `message.start`/`complete` bracket it and the authoritative `running` flag stays
    /// false throughout. Without this flag a hydrate landing mid-exec (`.foreground`,
    /// `.reattached`, a reconnect `.ready`) would set `isSending = running == false` and
    /// UNLOCK the composer, letting a second command be submitted whose state the first
    /// exec's terminal action would then tear down. `applyActivate` therefore keeps the
    /// lock while this is set, and only the exec's own terminal action clears it.
    public var slashExecInFlight: Bool
    /// True while a branch `session.create` is in flight (#34) — the double-fire guard so
    /// a second tap on the branch button is a no-op until the RPC resolves. Public so the
    /// view can dim the affordance while it runs.
    public var isBranching: Bool

    /// Prompts queued while a turn (or slash exec) was running (#66), in send order.
    /// Client-side by design — see `QueuedPrompt`. Drained head-first by
    /// `drainQueueIfReady` when the session goes idle; rendered by `QueuedPromptsPanel`
    /// pinned above the composer (never in the transcript, so hydrates can't touch it).
    public var queuedPrompts: [QueuedPrompt]
    /// True when auto-drain is suspended (#66): set by a manual Stop (auto-firing a queued
    /// prompt right after would un-stop the agent — desktop park-on-explicit-stop parity)
    /// and by a turn `.error` (auto-firing into whatever just failed could burn the whole
    /// queue against a broken server). Parked entries wait for an explicit per-entry
    /// Send-now, which clears this.
    public var isQueueParked: Bool
    /// The entry currently being submitted by a drain (#66) — set when the drain pops the
    /// head, cleared once the submit demonstrably reached the server (`message.start`, a
    /// turn terminal, `.attachmentsSubmitted`, or the slash exec's own terminal). A submit
    /// FAILURE with this standing re-inserts it at the head + parks (never silently lost).
    var drainingEntry: QueuedPrompt?
    /// The optimistic echo row `submitDraft` appended for the draining entry, so a failed
    /// drain can remove it again (the entry goes back to the panel — leaving the bubble too
    /// would show the text twice).
    var drainingRowID: ChatRow.ID?
    /// A drained entry a LEGACY host held (`{status: "queued"}`) for the turn after the one it
    /// was already running (an accepted steer's undelivered follow-up, a compression accept).
    /// The server owns it, but a Stop before it runs clears the server's `queued_prompt`
    /// (`_interrupt_session_turn`), so the client keeps it until its own turn shows: re-parked
    /// on that Stop or on an idle hydrate without it, released by the `message.start` after a
    /// turn end or by a running hydrate whose `inflight.user` is it. Holds the drain meanwhile.
    var heldDrain: HeldDrain?
    /// One-shot Send-now override (#66): the next drain attempt ignores (and clears)
    /// `isQueueParked`, and the interrupted turn's terminal `.error` skips re-parking.
    /// Cleared by the drain that consumes it and by a manual Stop (stop intent wins).
    var sendNowArmed: Bool
    /// The queued entry whose `session.steer` is in flight (desktop `steerQueuedNow`). The
    /// entry stays in `queuedPrompts` (its place and its text are safe whatever the answer)
    /// and the whole drain waits on it: a turn end racing the RPC must not fire the entry
    /// behind it first. Cleared by `.queuedPromptSteerResult`.
    public internal(set) var steeringEntryID: UUID?
    /// Capability gate for Steer now: flips off on `-32601` (no `session.steer`) and on 4010
    /// (`agent does not support steer`). Per slot, unpersisted.
    public var steerSupported: Bool
    /// Queued entries a `session.steer` went out for. A running hydrate whose
    /// `inflight.corrections` carries one's text with no bubble here drops it: its accept was
    /// lost on the way back, and draining it would deliver it twice.
    var steerAttemptedEntryIDs: Set<UUID>

    // MARK: Read replies aloud (#74)

    /// The "Read replies aloud" toggle — a DEVICE-LOCAL pref (`PreferencesClient`), never the
    /// server's `voice.auto_tts`. Read once on the slot's first `.task`; default off.
    public var autoSpeakReplies: Bool
    /// Capability gate: flips off on the first missing-endpoint verdict (404/405) from
    /// `POST /api/audio/speak` and hides both read-aloud controls. Per slot, unpersisted.
    public var ttsSupported: Bool
    /// The one read-aloud clip this slot is preparing or playing.
    public var ttsPlayback: TTSPlayback
    /// The auto-speak anchor: how many COMPLETED final replies (`completedReplies`) are
    /// already consumed (spoken, skipped, or pre-existing when armed). A reply is pending only
    /// while `completedReplyCount > spokenAssistantCount`; interim commentary never counts.
    /// Armed on toggle-on, on the `.task` pref load, and on the slot's first hydrate;
    /// RE-BASED on every later hydrate. Unpersisted.
    var spokenAssistantCount: Int
    /// Barge-in latch: when a user submit/mic tap silenced playback. The next regular
    /// `prompt.submit` within 120 s carries `interrupted: true` and clears it.
    var readAloudInterruptedAt: Date?
    /// The app scene went to the background: auto-speak holds until `.foreground`.
    var isSceneBackgrounded: Bool
    /// The chat view is on screen (set on `.task`/`.reattached`, cleared on
    /// `.viewDisappeared`): gates auto-speak and keep-awake — a detached slot stays silent,
    /// and a reply that completed off screen is consumed when the chat comes back.
    var isOnScreen: Bool

    /// Read-aloud playback state for one slot.
    public enum TTSPlayback: Equatable, Sendable {
      case idle
      /// `POST /api/audio/speak` is synthesizing this row's text.
      case preparing(ChatRow.ID)
      /// The clip for this row is playing.
      case speaking(ChatRow.ID)

      /// Preparing or speaking.
      public var isActive: Bool { self != .idle }
    }

    /// What a completed assistant reply's "Read aloud" action-bar button shows, derived by
    /// `readAloudState(for:)`.
    public enum ReadAloudButtonState: Equatable, Sendable {
      /// No TTS route on this agent (404/405 verdict): no button at all.
      case hidden
      /// Tappable: reads this reply.
      case idle
      /// Another reply's clip is preparing or playing (one clip at a time).
      case disabled
      /// This reply's audio is being synthesized.
      case preparing
      /// This reply is playing; a tap stops it.
      case speaking
    }

    /// Keep-awake (#74): the screen must not auto-lock during the hands-off loop — while a
    /// clip is preparing/playing, while a turn runs with auto-speak on against an agent that
    /// can speak (its reply is about to be read), or while the mic is busy — and only while
    /// the chat is on screen. The reducer reports each edge to `IdleTimerClient` via
    /// `.onChange`; `AppFeature` releases it when it drops an awake slot.
    public var wantsScreenAwake: Bool {
      isOnScreen
        && (ttsPlayback.isActive || (autoSpeakReplies && ttsSupported && isSending) || recording.isBusy)
    }

    /// The turn the agent is still working on — the newest one — while a turn is live
    /// (`isTurnLive`), else `nil`. Ordinal scale of ``turnSpans(_:runningTurnOrdinal:)``.
    var runningTurnOrdinal: Int? {
      guard isTurnLive else { return nil }
      return transcript.count(where: Self.isUserMessage) - 1
    }

    /// The transcript's turns (see ``TurnSpan``); offsets index `transcript` directly.
    var turns: [TurnSpan] { turnSpans(transcript, runningTurnOrdinal: runningTurnOrdinal) }

    /// Every finished turn's FINAL reply row id (its last assistant message). Interim
    /// commentary sealed mid-turn — and every segment of the running turn — is not in it: only
    /// final replies get the action bar (copy / branch / read aloud) and are read aloud.
    var finalReplyRowIDs: Set<ChatRow.ID> {
      Set(turns.compactMap { $0.finalReplyIndex.map { transcript[$0].id } })
    }

    /// The COMPLETED final replies, oldest first — the auto-speak anchor's scale (see
    /// `spokenAssistantCount`). A still-streaming row and interim commentary never count.
    var completedReplies: [ChatRow] {
      turns.compactMap { span in
        span.finalReplyIndex.map { transcript[$0] }.flatMap {
          Self.isCompletedAssistantMessage($0) ? $0 : nil
        }
      }
    }

    /// Number of completed final replies — what the auto-speak anchor counts.
    var completedReplyCount: Int { completedReplies.count }

    static func isCompletedAssistantMessage(_ row: ChatRow) -> Bool {
      if case .message(.assistant, _, true) = row.kind { return true }
      return false
    }

    /// Any assistant message row, streaming or complete.
    static func isAssistantMessage(_ row: ChatRow) -> Bool {
      if case .message(.assistant, _, _) = row.kind { return true }
      return false
    }

    static func isUserMessage(_ row: ChatRow) -> Bool {
      if case .message(.user, _, _) = row.kind { return true }
      return false
    }

    /// The text of the first user message in the transcript — a new chat's stand-in title (the
    /// list's preview) until the server names it.
    var firstUserMessageText: String? {
      guard case let .message(.user, text, _) = transcript.first(where: Self.isUserMessage)?.kind
      else { return nil }
      return text
    }

    /// The turn `rowID` belongs to: how many user message rows precede it. Survives a
    /// hydrate's rebuild, which renames rows and may split one live assistant row in several.
    func turnOrdinal(of rowID: ChatRow.ID) -> Int? {
      guard let index = transcript.index(id: rowID) else { return nil }
      return transcript[..<index].count(where: Self.isUserMessage)
    }

    /// How many completed final replies precede `rowID` — its position on the auto-speak
    /// anchor's scale (see `spokenAssistantCount`). `nil` unless `rowID` is itself a completed
    /// final reply.
    func completedReplyOrdinal(of rowID: ChatRow.ID) -> Int? {
      completedReplies.firstIndex { $0.id == rowID }
    }

    /// The newest COMPLETED assistant message row of turn `ordinal` (see `turnOrdinal`).
    func newestCompletedAssistantRow(inTurn ordinal: Int) -> ChatRow? {
      var turn = 0
      var match: ChatRow?
      for row in transcript {
        if Self.isUserMessage(row) {
          turn += 1
          if turn > ordinal { break }
        } else if turn == ordinal, Self.isCompletedAssistantMessage(row) {
          match = row
        }
      }
      return match
    }

    /// The per-message "Read aloud" button for `rowID` (desktop `ReadAloudButton` parity):
    /// hidden once the agent proved it has no TTS route; `preparing`/`speaking` when the one
    /// clip targets this row; `disabled` while any OTHER row's clip is active (one clip at a
    /// time) or the mic is busy (it owns the audio session) — `.readAloudTapped` re-guards
    /// both; otherwise `idle`. The view shows the bar only under completed final replies
    /// (`finalReplyRowIDs`), so row kind is not re-checked here.
    public func readAloudState(for rowID: ChatRow.ID) -> ReadAloudButtonState {
      guard ttsSupported else { return .hidden }
      switch ttsPlayback {
      case .idle: return recording.isBusy ? .disabled : .idle
      case let .preparing(id): return id == rowID ? .preparing : .disabled
      case let .speaking(id): return id == rowID ? .speaking : .disabled
      }
    }

    /// Mid-turn counterpart to `canSend` (#66): whether `.composerSubmitted` while
    /// `isSending`/`slashExecInFlight` will queue the draft. Same gates as `canSend`
    /// minus the two turn-lock flags (which are the whole point). The view's send arrow
    /// is enabled by `canSend || canQueue`.
    public var canQueue: Bool {
      let hasContent = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !attachments.isEmpty
      return hasContent
        && (isSending || slashExecInFlight)
        && liveSessionID != nil
        // The first-send pipeline (r11) is sending THIS draft — never queue it a second time.
        && firstSendPhase == nil
        && pendingInteraction == nil
        && !isBranching
        && pendingPasteCount == 0
    }

    /// See `heldDrain`. `sawTurnEnd`: the turn it was held behind has ended, so the next
    /// `message.start` is its own (and a Stop from then on stops it, never drops it).
    struct HeldDrain: Equatable {
      var entry: QueuedPrompt
      var rowID: ChatRow.ID?
      var sawTurnEnd: Bool
    }

    /// True while the queue still owes work — entries waiting OR one mid-drain. The
    /// app-level slot policy reads this alongside `isRunning`: a detached slot with
    /// queued work must not be torn down at turn end (the drain fires the next turn
    /// into it), and an idle pop must not destroy a parked queue.
    public var hasQueuedWork: Bool {
      !queuedPrompts.isEmpty || drainingEntry != nil || heldDrain != nil
    }

    /// Whether Steer now is offered for a steerable queued entry (`SteerEligibility`): a real
    /// turn is running (`isSending`, but not a slash exec — `slash.exec` never marks the
    /// session running, so the server would only answer `rejected`), no card stands (the
    /// #97 card queue gates it like queuing and the drain), and no other steer is in flight.
    /// The panel and the reducer both read this. Not on a session-authority host: its
    /// `session.steer` requires the running claim's `execution_generation` and answers
    /// `invalid_params` without it, so the action is hidden there (like `steerSupported` off).
    public var canSteerQueued: Bool {
      steerSupported && !isSessionAuthority
        && isSending && !slashExecInFlight
        && steeringEntryID == nil
        && liveSessionID != nil
        && status == .ready
        && pendingInteraction == nil
        && !isBranching
        && !isReplayReadPending
    }

    /// No prompt has been sent yet — but the composer may hold a draft. This chat was
    /// created as a NEW session (`resumesStoredSession` false, no branch attach), nothing is
    /// rendered, no turn is in flight, no prompts are queued. The app-level "new session"
    /// policy reads this: filling a fresh chat over one that has never been prompted would
    /// tear down and redial a socket for an identical result, so it clears the composer
    /// draft instead — the draft and staged attachments are exactly what that no-op clears.
    /// A connected-but-unprompted chat still qualifies: it has no server session at all — its
    /// `session.create` handshake runs on the first send (r11) — and even one created early (a
    /// chip tap the agent couldn't serve session-less, or a first send whose prompt then
    /// failed) holds nothing worth keeping (the server creates the DB row lazily, on the first
    /// prompt). That handshake is also why the test is `resumesStoredSession`, not
    /// `storedSessionID == nil` — the handle carries a `stored_session_id`, so the id alone
    /// stops telling a fresh seat from a resumed session.
    public var isUnpromptedNewChat: Bool {
      isNewChatWithoutRows && !isSending && !hasQueuedWork
    }

    /// A chat created as a new session with nothing in its transcript yet, whatever is in
    /// flight. Besides an `isUnpromptedNewChat` this is the first send while its attachments
    /// upload: the server has no row for the session until the prompt lands.
    private var isNewChatWithoutRows: Bool {
      !resumesStoredSession && attachLiveSessionID == nil && branchSeed == nil
        && transcript.isEmpty
    }

    /// The chat the composer text is saved under as a draft (#183). `nil` = no draft: a new
    /// chat with no saved session could never be reopened to show it. Nor is one kept once the
    /// slot's profile was deleted.
    var draftID: ChatID? {
      isNewChatWithoutRows || isProfileDeleted ? nil : chatID
    }

    /// The server confirmed the delete of this slot's profile while the chat was live. Its
    /// sessions are gone, so the slot must not save a draft under that name again (#183). Set by
    /// `AppFeature`.
    var isProfileDeleted = false

    /// Whitespace only counts as blank — such text is never sent and never saved as a draft.
    var isComposerBlank: Bool { composerText.trimmedNonEmpty == nil }

    /// Nothing typed, staged, sent, or still arriving — an `isDiscardableNewChat` with an
    /// empty composer and no attachments, i.e. the regular-width detail seat exactly as it
    /// was seated. Narrowing to the stack drops such a seat instead of pushing an empty chat
    /// over the session list.
    public var isPristineNewChat: Bool {
      isDiscardableNewChat && composerText.isEmpty && attachments.isEmpty
    }

    /// Composer input still resolving outside the draft itself: a clipboard load whose batch
    /// lands later (#54, paired by `pendingPasteCount`), a photo / camera / file pick that is
    /// still open or loading, or voice input mid permission/recording/transcription. Clearing
    /// `composerText`/`attachments` under any of them is not a reset — the in-flight result
    /// appends into the supposedly fresh composer, and the mic keeps running; tearing the chat
    /// down loses the result outright (the paste's pairing token is per-`State`, the slot's
    /// nil-out cancels a pick, and `.teardown` releases the mic).
    public var hasInFlightComposerInput: Bool {
      pendingPasteCount > 0 || pendingPickCount > 0 || recording.isBusy
    }

    /// Picks whose effect has not finished: the picker is open, or its files are loading.
    var pendingPickCount = 0

    /// The seat holds nothing the user would lose: an `isUnpromptedNewChat` whose composer
    /// input has all landed. This is the single predicate every app-level "this seat can be
    /// reused, dropped, or replaced" decision is built on (`isPristineNewChat` and
    /// `canSwitchNewChat` here; the "New session" reuse shortcut in `AppFeature`), so they
    /// cannot judge the same seat differently.
    public var isDiscardableNewChat: Bool {
      isUnpromptedNewChat && !hasInFlightComposerInput
    }

    // MARK: Where a new chat goes (#63)

    /// The server (and profile) this new chat was given, by a menu or by where it was opened
    /// from; `nil` follows the last used pair. `AppFeature` resolves it (`newChatTarget`).
    var newChatChoice: NewChatChoice?
    /// The added servers, for the server menu. Empty with one server: nothing to choose.
    /// `AppFeature` keeps this and `newChatProfiles` up to date.
    var newChatServers: [Server] = []
    /// The profiles of this chat's server, for the profile menu. Empty until they are loaded.
    var newChatProfiles: [Profile] = []

    /// A chat opened as a new one that the server has nothing of yet. A first message that
    /// landed (`awaitsFirstPersist` went off) ends it for good: an emptied chat (`/undo`) is an
    /// existing one.
    var isUnsentNewChat: Bool {
      isNewChatWithoutRows && (sessionKey == nil || awaitsFirstPersist)
    }

    /// Whether the server and profile can change now. Fixed while composer input is loading (the
    /// switch would lose it), while the first send runs, under the open model picker, and after
    /// the first message. A first send that FAILED leaves them open: the server that does not
    /// answer may be the reason to pick another.
    var canSwitchNewChat: Bool {
      isUnsentNewChat && isDiscardableNewChat && firstSendPhase == nil
        && modelPicker == nil && !isCreatingPickerSession
    }

    /// What the empty hero asks in a new chat; `nil` in an existing chat without messages, which
    /// keeps the tagline.
    public var newChatPrompt: NewChatPrompt? {
      guard isUnsentNewChat else { return nil }
      var profiles = newChatProfiles
      if let profileName, !profiles.contains(where: { $0.name == profileName }) {
        profiles.append(Profile(
          name: profileName, isDefault: profileName == ProfileKey.defaultName
        ))
      }
      return NewChatPrompt(
        profileName: profileName, profiles: profiles,
        server: newChatServers.first { $0.id == connection.serverID }, servers: newChatServers,
        isEnabled: canSwitchNewChat
      )
    }

    /// Whether the transcript REGION renders the empty-chat hero (#80) instead of the
    /// transcript. True only when there is provably nothing to show: no rows, no turn in
    /// flight, no streaming row — and, for a RESUMED session (`storedSessionID != nil`),
    /// only once its first hydrate has landed. A resumed chat opened without a snapshot
    /// cache has an empty transcript for the round-trip before history arrives; without
    /// the `hasHydrated` clause the hero would flash and be replaced by the history. A
    /// resumed session whose server history is genuinely empty shows the hero after the
    /// hydrate (correct). A brand-new chat (`storedSessionID == nil`) shows it at once, and
    /// keeps it until the first send: its `session.create` handshake runs on that send (r11),
    /// and when it lands `hasHydrated` is set so its `stored_session_id` can't hide the hero.
    /// Pure state — `CollectionTranscriptView` stays the only transcript renderer; the
    /// view swaps the region, it never derives this.
    public var showsEmptyHero: Bool {
      transcript.isEmpty && !isSending && streamingRowID == nil
        && (storedSessionID == nil || hasHydrated)
    }

    /// Pastes whose clipboard providers are still loading (#54) — a counter, not a flag,
    /// because two pastes in quick succession chain in the view's coordinator and both must
    /// be outstanding at once.
    ///
    /// It holds `canSend` down. A paste is the one attachment source with no modal sheet over
    /// it, so the user is looking at a composer that already holds their typed text while the
    /// load runs: submitting in that window sent the message *without* the image, which then
    /// reappeared, orphaned, in the next draft. Every load is
    /// deadline-bounded and the coordinator delivers its batch unconditionally, so
    /// `attachmentsPasting` / `attachmentsPasted` are a balanced pair and this cannot leak.
    ///
    /// It is also the **pairing token** that keeps a paste in the chat it was made in: the
    /// load runs outside TCA's effect lifecycle, so its batch can arrive after the live-chat
    /// slot has been replaced. A `0` here means this state never saw the paste's
    /// `attachmentsPasting` half, and `attachmentsPasted` ignores the batch (see the reducer).
    public var pendingPasteCount: Int

    /// Whether the branch affordance is enabled (#34): the session must have a PERSISTED
    /// id (`parent_session_id` has to match a REST list row id for the branch to nest —
    /// a live-only handle would stamp a parent link no list row ever matches, so the
    /// branch would render flat forever; old agents that return no `stored_session_id`
    /// at create simply can't branch) that has an actual DB ROW — an unpersisted branch
    /// (`attachLiveSessionID != nil`) holds only the create's row-less `session_key`, so
    /// a grandchild branched from it would stamp that never-materializing key as its
    /// parent (the slot replacement tears the never-prompted middle branch down for the
    /// server to reap, so its row never lands) and render flat forever. A standing
    /// `branchSeed` also blocks branching even when `attachLiveSessionID` has already
    /// been nilled by an interrupted seed replay (socket blip mid-reap-recovery,
    /// c35fd59): the seed keeps `storedSessionID` pointing at the OLD, now-dead session
    /// id for the several seconds until the replay's fresh `session.create` lands, so a
    /// branch stamped from it during that window would dangle the same way. No turn may
    /// be streaming and no other branch RPC may be in flight. Also requires
    /// `status == .ready` (review finding 2): `.gatewayClosed` finalizes a mid-stream
    /// row as `isComplete` and clears `isSending` the moment the socket drops (so a
    /// truncated reply would otherwise look branchable while `.reconnecting`), and the
    /// branch RPC itself would just fail against the dead socket — gate on connected
    /// instead of relying on that failure to surface the problem. The view mirrors this;
    /// the reducer re-guards it.
    public var canBranch: Bool {
      storedSessionID != nil && attachLiveSessionID == nil && branchSeed == nil
        && !isSending && !isBranching && status == .ready
    }

    /// A branch's client-held reconstruction seed (#34): the assistant text seeded into
    /// the branch `session.create` plus the parent's persisted id. Carried by the branch
    /// chat while it is UNPERSISTED so a server-side reap of the never-prompted live
    /// session (detached socket past the ~20s orphan grace) can be healed by replaying
    /// the seeded create — the seed is only gone server-side, never client-side.
    public struct BranchSeed: Equatable, Sendable {
      public var text: String
      public var parentSessionID: String

      public init(text: String, parentSessionID: String) {
        self.text = text
        self.parentSessionID = parentSessionID
      }
    }

    /// Voice-input state machine: tap mic → permission → record (waveform) → stop →
    /// transcribe → text appended to the composer.
    public enum RecordingState: Equatable, Sendable {
      case idle
      case requestingPermission
      case recording
      case transcribing

      /// Anything other than `.idle` means the composer is in voice mode.
      public var isBusy: Bool { self != .idle }
    }

    // Bookkeeping (internal).
    var liveSessionID: String?
    var storedSessionID: String?
    /// This chat was opened to RESUME an existing session (a list tap, a push tap, a branch
    /// primed from its create) rather than created as a new chat. Fixed at init from
    /// `resumeStoredID` and never mutated — `storedSessionID` can't answer the question
    /// after the fact, because a new chat's `session.create` handshake writes one too.
    /// Read only by `isUnpromptedNewChat` (and through it the regular-width seat policy).
    let resumesStoredSession: Bool
    /// Opened by a session id from outside the list (a push or widget tap), so the profile can be
    /// a guess. Until the first hydrate confirms it, a "session not found" must not start a new
    /// session in the chat's place, and the chat is not cached under that profile. Set by
    /// `AppFeature`.
    var isOpenedByID = false
    /// With `isOpenedByID`: the list's profile, asked when `profileName` does not have the session
    /// (the profile was renamed on another device). Set by `AppFeature`; `nil` = the same one.
    var fallbackProfileName: String?
    /// The last hydrate of a chat opened by id found no session in any profile asked. The next tap
    /// then looks the session up again instead of matching this chat (`AppFeature`).
    var wasNotFound = false
    /// Set when this chat was opened from a branch `session.create` (#34): the session is
    /// live in server memory but has NO DB row until its first prompt (the server creates
    /// it lazily), so every hydrate must attach by THIS live id via `session.activate` —
    /// which re-binds the session's transport to the current socket (also cancelling the
    /// server's orphan reap of parked WS sessions) and returns the seeded history —
    /// instead of `session.resume` by stored id, which hard-fails "session not found"
    /// without a DB row and would self-heal into an unrelated fresh session. Cleared on
    /// the first `message.start` (the first prompt persisted the row), after a heal
    /// re-bound fresh ids, and when a not-found self-heal recreates the session.
    var attachLiveSessionID: String?
    /// The unpersisted branch's seed (#34), set alongside `attachLiveSessionID` when the
    /// parent primes this chat from the branch create. A "session not found" while it is
    /// set means the server reaped the never-prompted live session — replay the SEEDED
    /// `session.create` from this (rebuilding context + nesting) instead of silently
    /// degrading to a bare, context-less session under the still-painted seed. This is
    /// the DURABLE fact branch recovery keys on (`attachLiveSessionID` is transient —
    /// the replay trigger consumes it before the replayed create resolves). Cleared
    /// with `attachLiveSessionID` on the first `message.start` (the seed is durable
    /// server-side now) and whenever recovery degrades to the bannered fresh create —
    /// a stale seed must never survive onto a plain session (it would mis-arm
    /// attach-by-live-id in `liveSessionIDRefreshed`); a TRANSPORT-interrupted replay
    /// keeps it (the seed is the only copy of the branch).
    var branchSeed: BranchSeed?
    /// This slot's session (minted by a `session.create` handshake) has (as far as the client
    /// can prove) no server DB row yet (#132). `session.create` mints the stored key, but the
    /// server writes the row lazily on the first prompt ("A draft has no row yet"), so on
    /// agents without `_resume_materialize_minted` a `session.resume(stored)` of a reaped
    /// never-prompted session answers 4007 — the #17 heal's resume fails itself. This is the
    /// fact the heal's resume→create fallback keys on: recreating loses nothing while it holds.
    /// The plain-chat analogue of the #34 branch bookkeeping (`attachLiveSessionID` /
    /// `branchSeed`), which owns a branch's unpersisted window. Starts false; set only by
    /// every `session.create` handshake (`.sessionResult`, incl. a new chat's, the not-found
    /// recreate and the branch degrade — a fresh key has no row); cleared only on positive
    /// evidence of a row: the first `message.start` (the prompt persisted it) or a hydrate
    /// carrying server history or a running turn. An empty hydrate or a heal's
    /// `.liveSessionIDRefreshed` keeps it — upstream's `_resume_live_unpersisted` answers a
    /// still-live row-less session too.
    var awaitsFirstPersist: Bool

    /// A model pick made before a new chat's first send (r11): there is no session to write it
    /// to yet, so it is held here (the chip already shows it) and goes out through the normal
    /// `selectModel` routing right after the first-send `session.create`. Per slot, never
    /// persisted. Cleared when routed, never by a failed create (the retry still carries it).
    var pendingModelPick: PendingModelPick?
    /// The reasoning-effort counterpart of `pendingModelPick`, routed after the model.
    var pendingReasoningPick: String?
    /// Where the first-send pipeline (r11) stands, nil when none runs: `session.create` →
    /// (a command-shaped draft with no catalog yet) `commands.catalog` → the pending model
    /// write → the pending effort write → `submitDraft`. `isSending` holds the composer for the
    /// whole run; this says which step's result advances it (`.firstSendAdvance`).
    var firstSendPhase: FirstSendPhase?
    /// The draft as it stood when Send was tapped on a new chat's first send (r11): the
    /// composer stays editable while the session is created, so the pipeline submits THIS,
    /// never a later read of the composer. Set with `firstSendPhase`, taken at the submit.
    var firstSendDraft: FirstSendDraft?
    /// What the user typed or attached while the first send ran (r11#04), held aside while the
    /// saved draft occupies the composer for its submit; it comes back into the composer when
    /// that submit clears it (or, merged with the draft, when the submit fails). Raw text.
    var firstSendLateEdits: FirstSendLateEdits?

    struct FirstSendLateEdits: Equatable, Sendable {
      /// The saved draft's text, which the submit sends.
      let sentText: String
      let text: String
      let attachments: [ComposerAttachment]
    }
    /// A chip-tap `session.create` is in flight (r11): the agent refused the session-less
    /// `model.options`, so the picker needs a session before the first send.
    var isCreatingPickerSession: Bool

    struct PendingModelPick: Equatable, Sendable {
      let model: String
      let providerSlug: String?
    }

    struct FirstSendDraft: Equatable, Sendable {
      let text: String
      let attachments: [ComposerAttachment]
    }

    enum FirstSendPhase: Equatable, Sendable {
      case creating, loadingCatalog, applyingModel, applyingReasoning
    }

    /// A new plain chat that is connected but has no server session yet (r11): the
    /// `session.create` waits for the first send (or a chip tap the agent can't serve
    /// session-less). `isUnpromptedNewChat` excludes a resumed session, an attached branch and
    /// a standing branch seed, so each of those still needs a live id to send.
    public var needsFirstCreate: Bool {
      status == .ready && liveSessionID == nil && isUnpromptedNewChat
    }

    /// What the #17 heal needs to obtain a fresh live id, captured once per outbound op so
    /// every heal call site applies the same rules: an unpersisted branch (#34) hides its
    /// row-less stored id (the heal recreates from the seed instead of resuming), and
    /// `fallbackToCreate` is `awaitsFirstPersist` (#132, see `healLiveSessionID`).
    struct HealTarget: Equatable, Sendable {
      let storedSessionID: String?
      let branchSeed: BranchSeed?
      let profile: String?
      let fallbackToCreate: Bool
    }

    /// The heal inputs for an op issued now, built under the #34/#132 rules.
    var healTarget: HealTarget {
      HealTarget(
        storedSessionID: attachLiveSessionID == nil ? storedSessionID : nil,
        branchSeed: branchSeed,
        profile: profileName,
        fallbackToCreate: awaitsFirstPersist
      )
    }

    /// One-shot guard for the seed replay: at most ONE replayed `session.create` per
    /// successful hydrate (reset in `applyActivate` and on `message.start`), so a server
    /// answering "session not found" even for a just-recreated session can't loop
    /// replay → attach → replay forever — the bounded fallback is the bannered fresh
    /// create. A replay interrupted by transport (disconnect/timeout — no server
    /// verdict) REFUNDS the budget so the post-reconnect hydrate can replay again.
    var hasReplayedBranchSeed: Bool
    /// STRUCTURAL INVARIANT (2026-07-24 review, replacing a one-shot `hasProbedBranchResume`
    /// spend/refund flag): before ever discarding a branch's real history via a bare seed
    /// replay, `.activateResult(.failure)` probes `session.resume` against the branch's
    /// PERSISTED `storedSessionID` (server calls it `session_key`) — NOT the live
    /// `attachLiveSessionID` `session.activate` just answered "not found" for. The server
    /// persists the DB row in `prompt.submit` (`_ensure_session_db_row` +
    /// `_persist_branch_seed`) BEFORE `message.start` reaches the client, under
    /// `session_key` (`session.create`'s `stored_session_id`) — a DIFFERENT value from the
    /// live runtime `session_id` `attachLiveSessionID` holds (probing by the live id always
    /// 404s even when the row exists). `session.activate` is live-only (no DB fallback) and
    /// 404s regardless; `session.resume` DOES fall back to the DB by `session_key`, so it
    /// recovers the persisted branch without losing the real turn.
    ///
    /// There is deliberately NO budget field here anymore: the probe is a read-only
    /// `session.resume`, safe to re-issue on EVERY not-found as long as this hydrate
    /// hasn't already replayed the seed (`!hasReplayedBranchSeed` alone gates it). The old
    /// `hasProbedBranchResume` flag was spent BEFORE the probe effect fired and only
    /// refunded from inside `.branchResumeProbeResult(.failure)` — so a cancelled probe
    /// (superseded by `.foreground`/`.reattached`/`.teardownSocketOnly`, all sharing
    /// `CancelID.hydrate`; TCA drops a cancelled task's trailing `send`) or a non-not-found
    /// server rejection (session cap, internal error, malformed payload) left the budget
    /// permanently spent with no result ever landing to refund it — silently arming a LATER
    /// not-found to skip the probe and replay the bare seed over what could be a persisted
    /// turn. Removing the budget removes the bug class: ONLY a genuine not-found returned
    /// BY THE PROBE ITSELF (`.branchResumeProbeResult(.failure)` falling through to
    /// `handleActivateFailure`'s `error.isSessionNotFound` branch) is positive evidence the
    /// row is absent and may replay the seed; every other probe outcome — cancelled,
    /// `.disconnected`/`.notConnected`/`.timedOut`, or any other server error — re-arms
    /// (status-only / self-redial) so the next `.ready`/`.foreground`/`.reattached` retries
    /// the probe from scratch. A probe success is treated exactly like `message.start`
    /// (clears `attachLiveSessionID`/`branchSeed`, hydrates wholesale via the normal path).
    ///
    /// The companion half of the fix lives in `canSend`: the stale `liveSessionID` a
    /// hydrate just 404'd on is nilled the INSTANT the probe decision is made — before the
    /// probe's result is even awaited — so a concurrent submit can't race this recovery
    /// with its own independent self-heal `session.create` (two live sessions born from one
    /// seed, the typed message landing in the untracked one).
    /// The PARENT side of a branch in flight: the seed stashed at `.branchFromMessage`
    /// and handed to `Delegate.branchCreated` on success (so the replacement chat can
    /// carry it as `branchSeed`). Distinct from `branchSeed`, which lives on the CHILD.
    var pendingBranchSeed: BranchSeed?
    /// The stable session id this chat is addressed by on its server (`storedSessionID ??
    /// liveSessionID`). `nil` until a brand-new chat's `session.create` resolves. Public
    /// (read-only) so the app target can mirror `fillLiveChat`'s marker construction (demo
    /// mode).
    public var sessionKey: String? { storedSessionID ?? liveSessionID }
    /// `sessionKey` on this chat's server and profile — what the parent's slot routing
    /// (re-open compare, archive matching, status sets) and the chat store key on.
    public var chatID: ChatID? {
      sessionKey.map {
        ChatID(serverID: connection.serverID, profileName: profileName, sessionID: $0)
      }
    }
    var streamingRowID: ChatRow.ID?
    /// The open reasoning burst reasoning deltas append to — only while it is still the LAST
    /// row; anything appended after it ends the burst.
    var reasoningRowID: ChatRow.ID?
    /// A server turn is live on this slot: set at `message.start` and by a running hydrate,
    /// cleared at every turn terminal. The slash pipeline's "a REAL turn began while the
    /// exec was in flight" guard reads it. Public so demo mode can seed a live turn.
    public var isTurnLive: Bool
    var toolRowIDs: [String: ChatRow.ID]
    /// Every reasoning burst row the live fold created this turn (open AND closed) — the
    /// reasoning counterpart of `toolRowIDs`, with the same lifecycle (cleared at
    /// `message.complete` / `.error`, restored by a running hydrate). A running hydrate (#26)
    /// preserves these rows: `inflight` carries no reasoning, so they exist only client-side.
    var liveReasoningRowIDs: Set<ChatRow.ID>
    /// Every interim-commentary segment `message.interim` sealed this turn — the commentary
    /// counterpart of `liveReasoningRowIDs`, same lifecycle: `inflight` carries the turn's
    /// streamed text only as one run-together string, so a running hydrate (#26) preserves
    /// these rows and seeds the streaming row with the text after them.
    var liveCommentaryRowIDs: Set<ChatRow.ID>
    /// The user bubbles of steers accepted into the running turn — same lifecycle as
    /// `liveCommentaryRowIDs`, so a running hydrate keeps them where they arrived.
    var liveCorrectionRowIDs: Set<ChatRow.ID>
    /// The streamed text an accepted steer sealed (desktop `interimBoundaryPending`): the
    /// model keeps streaming the SAME segment after the accept, so the segment's next
    /// `message.interim` / `message.complete` repeats this text and is cut past it
    /// (`textAfterSealedSegments`). Consumed by that event; dropped at `message.start`, a turn
    /// error and an idle hydrate (a running hydrate keeps it: the segment is still open).
    var steerSealedTexts: [String]
    /// The wire identity of one sealed `message.interim` segment.
    struct SealedSegment: Hashable, Sendable {
      var turnID: String
      var segment: Int
    }
    /// Segments this turn already sealed (stamped `message.interim`s only — both `turn_id`
    /// and `segment` present, desktop parity). A re-sent seal (a superseded attempt
    /// re-streaming, a second delivery) is a no-op instead of a second bubble. Reset at
    /// `message.start`.
    var sealedSegments: Set<SealedSegment>
    var reconnectAttempt: Int
    var hasRequestedSession: Bool
    /// Set by the first `.task` (the initial connect). The view's `.task` fires on EVERY
    /// appearance — including re-appearing over a LIVE slot after a nav pop — and an
    /// unconditional `connect` there would cancel-and-redial a healthy socket (the dial
    /// gap drops streamed events). Once started, later appearances are routed by
    /// `AppFeature` through `.reattached`, which guards the live socket.
    var hasStarted: Bool
    /// One-shot "do this as soon as this chat opens" request from an App Intent (#93) or a
    /// widget / control deep link (#138): start the mic, open the camera, or open the photo
    /// picker. Consumed — cleared whatever happens — at the slot's first `.task`, so it can
    /// never fire later (after a reconnect, or once the user has started typing). Dictation
    /// starts recording only from `.idle`.
    /// Per-slot, unpersisted.
    var pendingLaunchAction: LaunchAction?
    /// One-shot "focus the composer" request (#187), set only when the user deliberately
    /// starts a new, empty chat (`AppFeature.reduceCreateSession(focusesComposer: true)`):
    /// the "New session" button and a plain new-chat App Intent. Never set by opening a
    /// session, a push tap, a widget `.openSession`, or any regular-width detail seat.
    /// Cleared by ``present(_:)`` (a raised card wins), by `.teardown`, and by the view's
    /// `composerFocusRequestHandled(token:)` report for the matching value. Values come from
    /// ``composerFocusRequestSerial`` so a repeat request never reuses one the view has
    /// already acted on. Per-slot, unpersisted. The view reads ``composerFocusToken`` only.
    ///
    /// Quoting an agent reply into the composer (`.quoteText` / `.quoteRow`) raises the same
    /// request with ``ComposerFocusReason/quote`` — see ``composerFocusReason``.
    public internal(set) var composerFocusRequest: Int?
    /// The counter behind ``composerFocusRequest``: bumped by every request, never reset.
    var composerFocusRequestSerial: Int
    /// Where the pending ``composerFocusRequest`` came from; decides which check
    /// ``composerFocusToken`` applies. Meaningless while the request is `nil`.
    var composerFocusReason: ComposerFocusReason
    /// Why the composer was asked to take focus.
    enum ComposerFocusReason: Equatable, Sendable {
      /// A deliberate new, empty chat (#187) — focuses only while still pristine.
      case newChat
      /// A quote just landed in the draft — focuses whatever the draft holds.
      case quote
    }
    /// Ask the composer to take focus once, with a value it has not seen before.
    mutating func requestComposerFocus(for reason: ComposerFocusReason = .newChat) {
      composerFocusRequestSerial &+= 1
      composerFocusRequest = composerFocusRequestSerial
      composerFocusReason = reason
    }
    /// What the composer acts on, else `nil`. Never while a blocking card stands. A new-chat
    /// request (#187) counts only while the chat is still a pristine new chat — a prefilled
    /// chat (push "Ask agent") is not pristine, so it never focuses. A quote request counts
    /// on any chat: the draft it just filled is the reason to focus.
    public var composerFocusToken: Int? {
      guard pendingInteraction == nil else { return nil }
      switch composerFocusReason {
      case .newChat: guard isPristineNewChat else { return nil }
      case .quote: break
      }
      return composerFocusRequest
    }
    /// Set when the gated session died (`.authExpired`): reconnect backoff is paused and the
    /// trailing `.gatewayClosed` (the finished stream) is ignored until re-auth resumes us.
    var awaitingReauth: Bool
    /// True while the single same-socket hydrate retry after a `.timedOut` failure is
    /// outstanding. A timeout over a live-but-slow socket (huge history, busy gateway) is
    /// indistinguishable from a HALF-OPEN one, so the first timeout retries `session.resume`
    /// over the SAME socket; only a second consecutive timeout concludes half-open and
    /// redials. Reset on hydrate success and at every fresh hydrate issuance.
    var hydrateRetriedAfterTimeout: Bool
    /// Set once this slot's first server handshake has landed: a successful
    /// `activateResult` (the `session.resume`/`session.activate` hydrate — `applyActivate`)
    /// or the fresh-session `session.create` handle (`sessionResult`). Never cleared —
    /// per-slot lifetime, unpersisted. Only `showsEmptyHero` reads it: "the transcript is
    /// empty because the server said so" vs "empty because history hasn't arrived yet".
    var hasHydrated: Bool
    /// The server's prompt-wire generation (`info.desktop_contract`; `>= 7` = server→client
    /// requests, 6 = the legacy `*.request` / `*.respond` wire). Recorded from every hydrate
    /// (`applyActivate`) and from `session.info` events that carry it. Receiving needs no
    /// gate (the two wires never coexist on one server); this is for proactive choices only
    /// (push-tap recovery, legacy clearing). Per-slot, unpersisted.
    var desktopContract: Int?
    /// This connection's `client.capabilities` failure (`.serverRequestsUnavailable`): the
    /// server won't route prompts to the phone until the next connect. The ready/hydrate
    /// "stale connection banner" clears restore it instead of wiping it, so the notice
    /// outlives the hydrate that lands right after it. Reset by `.ready` (a new socket
    /// re-advertises; the client yields its failure only after that `.ready`).
    var serverRequestsUnavailable: String?

    /// The last server event sequence number this slot has seen for one live session (#98).
    struct ReplayCursor: Equatable, Sendable {
      var sessionID: String
      var seq: Int
    }

    /// Lossless reconnect watermark (#98): advanced by every stamped frame (`seq` present)
    /// for the slot's session; a frame for another session id replaces it (the slot follows
    /// one session, a re-minted live id starts over). In memory only, per slot: it survives
    /// drops, the backoff redial, and `.teardownSocketOnly`, and dies with the slot. Never
    /// persisted (a cold launch always hydrates). A seq-less frame (agent < v2026.8.27)
    /// never starts one, so older agents never see a replay RPC.
    var replayCursor: ReplayCursor?
    /// The server process's `gateway.ready.replay_epoch`. A different epoch on a later ready
    /// (gateway restart) clears `replayCursor` before it is adopted; a ready without one
    /// (older agent) leaves it untouched.
    var replayEpoch: String?
    /// False once `session.events.since` answered `-32601` (pre-ring agent). Per slot,
    /// unpersisted.
    var replaySupported: Bool
    /// This connection's ready said `session_authority: true` (canonical session authority
    /// host, v0.22.3+): replay is skipped there. Reset by every ready frame.
    var isSessionAuthority: Bool
    /// True only while a replay batch is being folded. Turn-boundary events in the batch
    /// describe the past, so the fold suppresses their present-tense side effects: the queue
    /// drain and park, `runningChanged`, per-event turn-anchor writes, and assistant text
    /// (the hydrate re-seeds or rebuilds it). The hydrate's `running` is the authority.
    var isFoldingReplay: Bool
    /// True from the replay read's issue until its result (or a cancelling drop/teardown).
    /// The new socket is unattached until the trailing hydrate, so a healthy-socket
    /// `.foreground`/`.reattached` defers to that hydrate and sending/draining waits for it
    /// (a `prompt.submit` would attach the socket mid-read), as does answering a prompt card
    /// (an answer unblocks the agent, whose next events would land after the read's snapshot
    /// and before the resume attaches the socket).
    var isReplayReadPending: Bool

    public enum Status: Equatable, Sendable {
      case connecting
      case ready
      case reconnecting
    }

    /// A blocking interactive request the agent is waiting on (the models-layer enum, shared
    /// with `PendingServerRequest`).
    public typealias PendingInteraction = HermesKit.PendingInteraction

    public init(
      connection: ServerConnection,
      resumeStoredID: String? = nil,
      profileName: String? = nil,
      title: String? = nil,
      transcript: IdentifiedArrayOf<ChatRow> = [],
      composerText: String = "",
      status: Status = .connecting
    ) {
      self.connection = connection
      self.profileName = profileName
      self.storedSessionID = resumeStoredID
      self.resumesStoredSession = resumeStoredID != nil
      self.title = title
      self.transcript = transcript
      self.composerText = composerText
      self.status = status
      self.errorBanner = nil
      self.isSending = false
      self.liveSessionID = nil
      self.attachLiveSessionID = nil
      self.branchSeed = nil
      self.awaitsFirstPersist = false
      self.pendingModelPick = nil
      self.pendingReasoningPick = nil
      self.firstSendPhase = nil
      self.firstSendDraft = nil
      self.firstSendLateEdits = nil
      self.isCreatingPickerSession = false
      self.hasReplayedBranchSeed = false
      self.pendingBranchSeed = nil
      self.streamingRowID = nil
      self.reasoningRowID = nil
      self.isTurnLive = false
      self.toolRowIDs = [:]
      self.liveReasoningRowIDs = []
      self.liveCommentaryRowIDs = []
      self.liveCorrectionRowIDs = []
      self.steerSealedTexts = []
      self.sealedSegments = []
      self.reconnectAttempt = 0
      self.hasRequestedSession = false
      self.hasStarted = false
      self.pendingLaunchAction = nil
      self.composerFocusRequest = nil
      self.composerFocusRequestSerial = 0
      self.composerFocusReason = .newChat
      self.awaitingReauth = false
      self.hydrateRetriedAfterTimeout = false
      self.hasHydrated = false
      self.desktopContract = nil
      self.serverRequestsUnavailable = nil
      self.replayCursor = nil
      self.replayEpoch = nil
      self.replaySupported = true
      self.isSessionAuthority = false
      self.isFoldingReplay = false
      self.isReplayReadPending = false
      self.pendingInteraction = nil
      self.pendingInteractionToken = 0
      self.serverRequests = []
      self.answeringServerRequestID = nil
      self.expectsPendingApproval = false
      self.presentedTool = nil
      self.model = nil
      self.reasoningEffort = nil
      self.approvalMode = nil
      self.approvalModePending = false
      self.approvalModeRollback = nil
      self.pendingConfigRollback = [:]
      self.sessionFences = nil
      self.pendingModelConfirmation = nil
      self.usage = nil
      self.modelPicker = nil
      self.filePreview = nil
      self.renameDraft = nil
      self.recentlyCopiedToken = nil
      self.copiedIDToastToken = nil
      self.recording = .idle
      self.waveformLevels = []
      self.recordingSeconds = 0
      self.turnSeconds = 0
      self.turnActivityLabel = nil
      self.turnStatus = nil
      self.attachments = []
      self.attachmentsUnsupported = false
      self.commandCatalog = nil
      self.commandsUnsupported = false
      self.extendedReasoningSupported = true
      self.slashExecInFlight = false
      self.isBranching = false
      self.pendingPasteCount = 0
      self.queuedPrompts = []
      self.isQueueParked = false
      self.drainingEntry = nil
      self.drainingRowID = nil
      self.heldDrain = nil
      self.sendNowArmed = false
      self.steeringEntryID = nil
      self.steerSupported = true
      self.steerAttemptedEntryIDs = []
      self.autoSpeakReplies = false
      self.ttsSupported = true
      self.ttsPlayback = .idle
      self.spokenAssistantCount = 0
      self.readAloudInterruptedAt = nil
      self.isSceneBackgrounded = false
      self.isOnScreen = false

      // Instant paint: read the non-authoritative snapshot synchronously so the chat shows
      // its cached tail + model/usage immediately, before `session.resume` lands. The
      // server always wins on hydrate (these rows are replaced wholesale in `applyActivate`).
      // Only paint when the caller didn't already supply a transcript and we have a stored
      // session id to look up.
      //
      // NOTE: this and the draft read below are the *only* init-time dependency reads in
      // HermesKit — a deliberate exception for `\.chatSnapshot`. It relies on TCA propagating
      // the dependency context into `State.init` (the store/preview supplies the client), which
      // only holds for this synchronous path. Do NOT copy this pattern into other feature inits;
      // everywhere else, read dependencies from the reducer (`@Dependency`), not from `init`.
      let storedID = resumeStoredID.map {
        ChatID(serverID: connection.serverID, profileName: profileName, sessionID: $0)
      }
      var resolvedTranscript = transcript
      if transcript.isEmpty, let storedID,
         let snapshot = Dependency(\.chatSnapshot).wrappedValue.loadSnapshot(storedID) {
        resolvedTranscript = IdentifiedArrayOf(uniqueElements: snapshot.rows)
        self.transcript = resolvedTranscript
        self.model = snapshot.model
        self.reasoningEffort = snapshot.reasoningEffort
        self.usage = snapshot.usage
      }

      // The unsent draft (#183), on its own read: a session can have one without a cached
      // snapshot. Text passed by the caller wins. No focus request — a prefilled composer
      // never raises the keyboard.
      if composerText.isEmpty, let storedID,
         let draft = Dependency(\.chatSnapshot).wrappedValue.loadDraft(storedID) {
        self.composerText = draft
      }

      // Open at the bottom window over whatever transcript we ended up with (instant-paint
      // snapshot or a caller-supplied one). Hydrate later resets this again — server wins.
      self.windowStart = State.bottomWindowStart(count: resolvedTranscript.count)
      self.fold = FoldExpansion()
    }

    /// The bottom (newest) rendering window over a transcript of `count` rows.
    static func bottomWindowStart(count: Int) -> Int { max(0, count - initialWindow) }

    /// True when older rows exist above the current window — drives the scroll-up "load more"
    /// sentinel in the view.
    public var hasMoreAbove: Bool { snappedWindowStart > 0 }

    /// `windowStart` (clamped) snapped DOWN to the user row of the turn it falls in, so a
    /// turn's header (which hangs off its user row) and its ordinal are in view together. A
    /// start inside the preamble (rows before the first user row) snaps to 0. The snap walks
    /// back at most one page: a turn longer than that keeps the raw start and shows without
    /// its header until older rows are loaded, so the window stays bounded.
    var snappedWindowStart: Int {
      let count = transcript.count
      let start = min(max(0, windowStart), count)
      guard start < count else { return start }
      let floor = max(0, start - Self.pageSize)
      var index = start
      while index > floor, !Self.isUserMessage(transcript[index]) { index -= 1 }
      return index == 0 || Self.isUserMessage(transcript[index]) ? index : start
    }

    /// The window's rows (from `snappedWindowStart`) and the absolute ordinal of the first turn
    /// it shows (the user rows before it).
    private var window: (rows: ArraySlice<ChatRow>, ordinalOffset: Int) {
      let start = snappedWindowStart
      return (
        transcript.elements[start..<transcript.count],
        transcript.elements[..<start].count(where: Self.isUserMessage)
      )
    }

    /// The view boundary: the windowed slice of `transcript` from `snappedWindowStart` to the
    /// end. Newly appended (streaming) rows always fall after it, so they stay visible.
    public var visibleRows: ArraySlice<ChatRow> {
      let count = transcript.count
      guard count > 0 else { return [] }
      return transcript.elements[snappedWindowStart..<count]
    }

    /// The RAW window's row ids (from `windowStart`, not snapped) — what the renderer classifies
    /// a row change on (`TranscriptDiffKind`). At the bottom the raw window keeps its fixed size
    /// across a live append, so a live turn reads as a `.slide` (#125). The snapped window
    /// shrinks whenever its start moves past a user row, which would read as a hydrate re-trim
    /// (`.reset`) and jump a scrolled-up reader to the bottom.
    public var windowRowIDs: [ChatRow.ID] {
      let count = transcript.count
      return transcript.elements[min(max(0, windowStart), count)..<count].map(\.id)
    }

    /// The window laid out as display items — turn headers, run summaries, call lines and plain
    /// rows (see ``TranscriptFold``) — what the transcript renders. Turn ordinals are absolute
    /// (counted from the transcript start, not the window's), so they match the `fold` keys and
    /// `runningTurnOrdinal`. A live turn shows its label + timer on its header, or — when it
    /// has no header (no user row of ours) — on a trailing ``TranscriptItem/liveIndicator``.
    public var transcriptItems: [TranscriptItem] {
      let window = self.window
      let running = runningTurnOrdinal
      // The spinner label only reaches the items as a COLLAPSED running header's live line —
      // read it only then, so its frames don't re-lay the transcript out otherwise.
      let isRunningCollapsed = running.map { !fold.isTurnExpanded(ordinal: $0, isRunning: true) } ?? false
      return TranscriptFold.items(
        rows: window.rows,
        expansion: fold,
        runningTurnOrdinal: running,
        liveLine: isRunningCollapsed ? turnActivityLabel : nil,
        ordinalOffset: window.ordinalOffset
      )
    }

    /// ``finalReplyRowIDs`` restricted to the window (`visibleRows`) — what the transcript's
    /// cells read, computed over the window only.
    public var visibleFinalReplyRowIDs: Set<ChatRow.ID> {
      let (rows, ordinalOffset) = window
      let running = runningTurnOrdinal.map { $0 - ordinalOffset }
      return Set(turnSpans(rows, runningTurnOrdinal: running).compactMap { span in
        span.finalReplyIndex.map { rows[rows.startIndex + $0].id }
      })
    }

    public var canSend: Bool {
      let hasContent = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        || !attachments.isEmpty
      return hasContent
        // `liveSessionID` is `nil` both before the first successful attach/hydrate AND
        // for the whole duration of a branch reap-recovery probe/replay (2026-07-24
        // review, finding 1) — `.activateResult(.failure)` nils it the instant a
        // not-found starts the recovery, before the probe's result is even awaited, so a
        // concurrent submit can't race the reducer's own recovery with an independent
        // self-heal `session.create` (two live sessions born from one seed).
        // The ONE exception is `needsFirstCreate` (r11): a new plain chat creates its session
        // on this send. A branch (attached or seeded) or a resumed chat never qualifies, so the
        // race above stays closed.
        && (liveSessionID != nil || (needsFirstCreate && !isCreatingPickerSession))
        // The first-send pipeline (r11) owns this draft until it submits or stops.
        && firstSendPhase == nil
        && pendingInteraction == nil
        // The visible send button becomes the interrupt button mid-turn, so this is
        // defence-in-depth against a `.composerSubmitted` that races the swap (a tap already
        // in flight, a stale view). A second submit while a turn streams must be a no-op (it
        // would corrupt `isSending` and, if it later failed, emit a spurious
        // `runningChanged(false)` that tears down a detached slot whose first turn is still
        // genuinely running).
        && !isSending
        // A slash exec locks the composer via `isSending` too, but `isSending` can be
        // cleared out from under it — an interrupt tap (`.interruptTapped`) or a socket
        // finalization clears `isSending` while the `slash.exec`/`command.dispatch`
        // round-trip is still outstanding. Guarding on the dedicated in-flight flag as well
        // blocks a SECOND submission in that window, whose state the first command's
        // completion (`finishSlashExec`) would otherwise clear (#36).
        && !slashExecInFlight
        // Review finding 3: a branch `session.create` in flight must not let a NEW parent
        // turn start — when `branchResult` lands, `AppFeature` tears down this whole slot
        // to open the replacement chat, and a just-submitted turn would be silently lost
        // (its socket/effects cancelled with no server response ever observed).
        && !isBranching
        // A paste whose providers are still loading (#54). Unlike the three pickers there is
        // no sheet in the way, so Send is right there and reachable — and a submit that wins
        // the race ships the typed text without the image the user pasted to send it with,
        // stranding the chip on the *next* message. Bounded by the loader's per-provider
        // deadline, so the lock is always released.
        && pendingPasteCount == 0
        // The reconnect replay read (#98): a submit would attach the socket mid-read.
        && !isReplayReadPending
    }

    /// Rename is only meaningful once we have a live session id (otherwise `confirmRename`
    /// silently no-ops) — drives whether the toolbar Rename control is enabled.
    public var canRename: Bool { liveSessionID != nil }
    /// Whether the ⋯ menu may offer Archive/Delete: the chat addresses a session the server
    /// has a ROW for. A new chat before its first prompt (no stored id, or a minted key with
    /// no row yet — `awaitsFirstPersist`) and an unpersisted branch (#34) have nothing to
    /// archive or delete.
    public var canArchiveOrDelete: Bool {
      storedSessionID != nil && !awaitsFirstPersist && attachLiveSessionID == nil
        && branchSeed == nil
    }

    /// Rows for the slash-command autocomplete panel (#36), derived PURELY from
    /// `composerText` + the cached catalog on every keystroke — no stored suggestion
    /// state, nothing to keep in sync. Empty when the catalog isn't loaded yet or the
    /// agent predates slash commands (`commandsUnsupported`), so the panel simply never
    /// appears on old agents.
    ///
    /// Also empty while a **blocking card stands** (#65): the panel is a fixed slab (up to 5.5
    /// rows) in the same non-scrolling region as the card and the composer, so a slash draft
    /// left in the composer when a card is raised mid-turn — or typed into it afterwards, since
    /// the card only resigns the field, never disables it — stacked the two and pushed the
    /// Deny/Approve row off screen on a small phone (measured: the composer's bottom at 431pt in
    /// a 352pt window). Nothing is lost: `composerText` is untouched, so the draft and its panel
    /// come straight back when the card is answered, and the command the panel completes could
    /// not have been submitted meanwhile anyway — `canSend` is false while `pendingInteraction`
    /// is non-nil. Gated here rather than in the view so the whole derivation stays one pure
    /// rule with no stored suggestion state.
    public var slashSuggestions: [SlashSuggestion] {
      guard !commandsUnsupported, pendingInteraction == nil else { return [] }
      return SlashSuggestionFilter.suggestions(for: composerText, catalog: commandCatalog)
    }
  }

  public enum Action: BindableAction {
    case binding(BindingAction<State>)
    case delegate(Delegate)
    /// The empty hero's menus in a new chat (#63): another profile, another server.
    case newChatProfileTapped(name: String)
    case newChatServerTapped(ServerID)
    case task
    /// The chat VIEW left the screen (forwarded by `AppFeature.chatViewDisappeared`, which
    /// guards a nil slot — the view never sends into this scope directly). Releases
    /// view-session resources only (the mic / voice recording) — the socket and streaming
    /// effects are owned by the app-level live-chat slot and torn down separately via
    /// `.teardown` (an `AppFeature` policy).
    case viewDisappeared
    /// Full slot teardown (sent by `AppFeature`, never the view): cancel every
    /// long-running effect — socket, reconnect backoff, voice, turn ticker, debounced
    /// persist — and release the mic. `AppFeature` flushes the snapshot (`.persistNow`)
    /// before this where the pending debounce matters.
    case teardown
    /// Background-grace expiry (sent by `AppFeature`, never the view): the finite
    /// background window ran out while still backgrounded — cancel the socket + reconnect
    /// backoff CLEANLY but keep ALL chat state in memory (transcript, live reasoning/tool
    /// row pointers, composer draft), so the next `.foreground` reconnect re-hydrates with
    /// the #26 live-row preservation intact. Status flips to `.reconnecting` (the socket
    /// is genuinely gone), so a later `.reattached` reconnects instead of hydrating a
    /// dead socket.
    case teardownSocketOnly
    /// Scroll-up reached the top of the current window: reveal another `pageSize` of older
    /// rows from the in-memory transcript (client-side only — no network call).
    case loadOlderRequested
    /// The user tapped turn `ordinal`'s fold header: show / hide its folded content.
    case turnHeaderTapped(Int)
    /// The user tapped a run's summary line: list / fold its calls.
    case runSummaryTapped(RunKey)
    /// The user tapped a call line: expand its body in place below it, or fold it back.
    case toolCallTapped(CallKey)
    case turnTick
    /// One event to fold, bypassing the replay cursor. Sent by tests; the socket effect
    /// sends `.gatewayFrame` and the replay fold calls `reduceGatewayEvent` directly, so all
    /// three reduce through the same path.
    case gatewayEvent(GatewayEvent)
    /// One inbound socket frame (#98): applies the ready rules (replay epoch, session
    /// authority) and advances the replay cursor, then reduces exactly as `.gatewayEvent`.
    case gatewayFrame(GatewayFrame)
    /// The reconnect replay read (#98, `session.events.since`) answered: fold the gap's
    /// events (or take a fallback), then hydrate.
    case eventReplayResult(Result<ReplayBatch, GatewayError>)
    case gatewayClosed
    case reconnectTick
    /// Re-auth succeeded for the *same* user (`AppFeature`): swap in the fresh `AuthSession`
    /// and reconnect the (previously paused) socket so the chat resumes in place.
    case resumeAfterReauth(ServerConnection)
    /// Fires after the persist debounce window — writes a fresh snapshot to the cache.
    case persistSnapshotTick
    /// App is backgrounding/inactivating — flush the snapshot to the cache IMMEDIATELY
    /// (cancel the pending debounce, write now) and reaffirm the turn-start anchor while a
    /// turn is in flight, so a process kill doesn't lose the latest paint or timer anchor.
    case persistNow
    /// App returned to the foreground — re-`hydrate` (re-read running/inflight/usage) via
    /// the same unified path used by open/cold-launch, reconnecting the socket only if it
    /// isn't `.ready` (a socket the background grace window kept alive must NOT be
    /// cancel-and-redialed — the dial gap would drop streamed events). Shares its handler
    /// with `.reattached`.
    case foreground
    /// The slot's own session was re-opened over LIVE, surviving chat state (`AppFeature`'s
    /// re-open policy — a re-pushed marker in compact, a plain sidebar tap on the detail
    /// column's session in regular): always re-hydrate (server authority; `applyActivate`'s
    /// #26 path preserves a still-running turn's live reasoning/tool rows), but do NOT
    /// cancel-and-redial a healthy socket — the dial gap would drop streamed events.
    /// Only a dead/dialing socket reconnects (then `.ready` re-hydrates). Shares its
    /// handler with `.foreground`.
    case reattached
    case sessionResult(Result<SessionHandle, GatewayError>)
    /// The `session.create` a new chat's first send runs (r11, `needsFirstCreate`). Success
    /// does the `.sessionResult` bookkeeping, then walks the rest of the first-send pipeline
    /// (`firstSendPhase`); a failure banners and keeps the draft.
    case firstSendCreated(Result<SessionHandle, GatewayError>)
    /// A first-send step finished (the catalog fetch, or a pending model / effort write that
    /// the server accepted): run the next one, ending in `submitDraft`.
    case firstSendAdvance
    /// The `session.create` a model-chip tap runs when the agent refused the session-less
    /// `model.options` (r11). Success does the `.sessionResult` bookkeeping and reloads the
    /// picker with the new id.
    case pickerSessionCreated(Result<SessionHandle, GatewayError>)
    /// Result of the `session.resume` hydration call — the server-authoritative
    /// re-hydration payload (messages + info + running + inflight). (The associated
    /// `ActivateResponse` type keeps its name; the RPC used is `session.resume`.)
    case activateResult(Result<ActivateResponse, GatewayError>)
    case usageResponse(Usage)
    case composerSubmitted
    case promptSubmitFailed(message: String)
    /// A queue drain's `prompt.submit` answered `{status: "queued"}` (see `promptSubmitParams`'
    /// `queued`). Carries the drained entry so a late receipt clears only its own entry.
    case drainedEntryHeld(entry: QueuedPrompt, rowID: ChatRow.ID?)
    /// A self-heal re-resume/recreate landed a fresh live session id for an outbound RPC that
    /// failed with "session not found" (#17). Apply it WITHOUT a wholesale transcript rebuild
    /// (unlike `activateResult`) so the optimistic user/attachment row stays put while the
    /// retried RPC replays. Carries the fresh stored id too when the heal learned one.
    case liveSessionIDRefreshed(liveSessionID: String, storedSessionID: String?)
    case interruptTapped
    // Queued-prompt panel interactions (#66)
    /// Remove a queued entry (no confirmation — it's a draft).
    case queuedPromptDeleted(id: UUID)
    /// Lift a queued entry back into the composer for editing (`/undo`-prefill style).
    /// Guarded to an EMPTY composer so it can never clobber a draft mid-typing.
    case queuedPromptEditTapped(id: UUID)
    /// Fire this entry next, immediately: idle → submit now (ahead of any parked
    /// entries); mid-turn → interrupt-then-send (desktop semantics — stop the current
    /// turn, the entry fires as the next one). Un-parks the queue.
    case queuedPromptSendNow(id: UUID)
    /// Steer now (desktop `steerQueuedNow`): deliver this entry into the RUNNING turn via
    /// `session.steer`, without interrupting it. Offered while `canSteerQueued` and the entry
    /// is `SteerEligibility.isSteerable`; the reducer re-checks both.
    case queuedPromptSteer(id: UUID)
    /// The `session.steer` outcome for the in-flight `steeringEntryID`.
    case queuedPromptSteerResult(id: UUID, outcome: SteerOutcome)
    /// Deterministic drain re-check, sent by the Send-now effect after its
    /// `session.interrupt` resolves — covers a turn whose terminal event never arrives
    /// (already over, or lost on a reconnecting socket). Safe to send any time; every
    /// precondition is re-checked in `drainQueueIfReady`.
    case maybeDrainQueue
    /// The card answers (`respondToApproval`, `submitClarify`, `skipClarify`,
    /// `respondToSecret`, `skipSecret`) carry the `pendingInteractionToken` of the card that
    /// sent them; one whose token is not the presented card's is dropped, so a tap reduced
    /// after a cancel or hydrate replaced the card never answers its successor.
    case respondToApproval(token: Int, approve: Bool, all: Bool)
    /// Outcome of the LEGACY `approval.respond`. `resolved == 0` patches the optimistic row
    /// to "Already handled elsewhere". Successful answers need no action (the optimistic row
    /// is already correct); a throw is `legacyRespondFailed`.
    case approvalRespondResult(rowID: ChatRow.ID, resolved: Int)
    /// Outcome of a v7 `request.answer {id, result}`: `.ok` → the entry leaves the queue
    /// with the `echo` row; `.expired` → it leaves with "Already handled elsewhere"; a
    /// failure → `errorBanner`, and the card stays (the request is still open server-side).
    case serverRequestAnswered(id: String, echo: AnswerEcho, Result<AnswerStatus, GatewayError>)
    /// Answer the presented clarify card, keyed by qid (`""` for the `nil`-qid question of
    /// the intermediate / legacy single forms). The reducer builds the wire shape from the
    /// request's `answerShape`: v7 → `request.answer` (`{answers}` or `{answer}`), legacy →
    /// `clarify.respond`. A question missing from `answers` (and not locked) is skipped;
    /// replayed locks are re-sent with the final set and win over `answers`.
    case submitClarify(token: Int, answers: [String: ClarifyAnswer])
    /// Skip the whole clarify card: v0.21.6+ `{}` (cancel all), intermediate single
    /// `{answer: ""}`, legacy an empty `clarify.respond`.
    case skipClarify(token: Int)
    /// A legacy `*.respond` send threw: patch its optimistic echo row to "Failed to send",
    /// banner, and re-raise the `interaction` it answered so it can be answered again (#204;
    /// the legacy path is optimistic, so the card went before the send).
    case legacyRespondFailed(rowID: ChatRow.ID, interaction: PendingInteraction, banner: String)
    /// Answer the presented sudo / secret card with the typed value: v7 →
    /// `request.answer {value}`; legacy → `sudo.respond {password}` / `secret.respond
    /// {value}`. The value is never stored, logged or echoed into the transcript.
    case respondToSecret(token: Int, value: String)
    /// Skip the presented sudo / secret card: v7 `{value: ""}`; legacy the same respond with
    /// an empty value.
    case skipSecret(token: Int)
    case copyRow(id: ChatRow.ID)
    /// Quote a passage the user selected in agent prose into the composer as a Markdown
    /// blockquote (`QuoteComposer`), then ask the composer to take focus. Blank text is a no-op.
    case quoteText(String)
    /// Quote a whole reply (the row's `copyText`, the same guard as `.copyRow`) into the
    /// composer, then ask the composer to take focus.
    case quoteRow(id: ChatRow.ID)
    case copyCode(text: String, token: String)
    case copyFeedbackExpired(token: String)
    /// Branch this assistant message into a new chat (#34): a one-shot `session.create`
    /// seeded with ONLY that message's text + `parent_session_id` — desktop parity; no
    /// dedicated branch RPC exists. Old agents silently ignore the extra params (the
    /// method exists, so no `-32601`) and degrade to a plain empty chat.
    case branchFromMessage(id: ChatRow.ID)
    case branchResult(Result<SessionHandle, GatewayError>)
    /// A session-authority host's `session.mutate` branch answered (#159): the persisted
    /// child's id, opened like any stored session.
    case branchMutated(Result<String, GatewayError>)
    /// The replayed seeded `session.create` after the server reaped an unpersisted
    /// branch's live session (#34) — re-arms the attach bookkeeping on success rather
    /// than emitting a second `branchCreated` slot replacement.
    case branchReplayResult(Result<SessionHandle, GatewayError>)
    /// Result of the resume PROBE (review finding 1) tried once before ever replaying the
    /// branch seed on a `session.activate` not-found: `session.resume` by the SAME id —
    /// which, unlike `session.activate`, falls back to the DB — either finds the branch's
    /// real persisted history (success, applied like any other hydrate) or confirms it
    /// truly has no row (failure, falls through to the existing not-found/degrade
    /// handling).
    case branchResumeProbeResult(Result<ActivateResponse, GatewayError>)
    /// Result of the second `session.resume` of a chat opened by id, in `fallbackProfileName`
    /// (carried, as only a success moves the chat there).
    case fallbackActivateResult(profileName: String, Result<ActivateResponse, GatewayError>)
    /// Put this chat's session id (`sessionKey`) on the pasteboard and raise the transient
    /// confirmation toast. A no-op before the session resolves (`sessionKey == nil`).
    case copySessionIDTapped
    /// The copy toast's dwell time elapsed — hide it.
    case copiedIDToastExpired
    // Voice input (#7)
    case voiceButtonTapped
    /// Run a launch action (dictation, camera, photos) now — on an already-started slot, which
    /// no first `.task` will reach (sent by `AppFeature` when an App Intent or a widget deep
    /// link reuses the new-chat seat, #93 / #138). Dictation starts the mic only if idle.
    /// Never sent by the view.
    case startLaunchAction(LaunchAction)
    /// The composer acted on focus request `token` (#187) — whatever `becomeFirstResponder()`
    /// returned. Clears ``State/composerFocusRequest`` only when it still holds `token`; a
    /// stale report (a newer request already replaced it) is ignored.
    case composerFocusRequestHandled(token: Int)
    case recordingPermission(Bool)
    case recordingStarted
    case recordingLevel(Float)
    case recordingTick
    case recordingStopped(RecordedAudio)
    case transcriptionSucceeded(String)
    case voiceInputFailed(message: String)
    case recordingCancelled
    // Read replies aloud (#74)
    /// The composer's auto-speak toggle: flip + persist the device-local pref; arms the
    /// anchor when turned on so only replies completing from now on are read.
    case autoSpeakToggled
    /// The per-message "Read aloud" action on a completed assistant reply.
    case readAloudTapped(id: ChatRow.ID)
    /// The pill's / action bar's Stop: silence the clip, back to idle.
    case stopReadAloud
    /// Synthesis landed; the clip started playing (for the row `ttsPlayback` points at — a
    /// hydrate may have re-pointed it since the request).
    case ttsSpeaking
    /// The clip played to the end (or was empty after sanitizing) — a playback-idle edge.
    case ttsFinished
    /// Synthesis or playback failed — also a playback-idle edge (not an interruption).
    case ttsFailed(ReadAloudFailure)
    /// The app scene went to the background (`AppFeature`, idle AND running slots): stop the
    /// clip — there is no background-audio entitlement, yet the ~30 s grace keeps a running
    /// turn's process alive — and hold auto-speak until `.foreground`.
    case sceneBackgrounded
    /// Open a call's detail sheet (`presentedTool`) — the expanded body's "Show all".
    case toolTapped(id: ChatRow.ID)
    case toolDetailDismissed
    case modelChipTapped
    case approvalModeSelected(ApprovalMode)
    case approvalModeResponse(Result<ApprovalMode, GatewayError>)
    case approvalModeReadResponse(profile: String?, Result<ApprovalMode, GatewayError>)
    /// The picker sheet. Its `.delegate(.modelSelected(model:provider:))` carries the provider
    /// SLUG of the section the row was tapped in (nil when there is none), appended to the
    /// `config.set` value as `--provider <slug>` so the gateway routes the model to the
    /// provider the picker showed it under, instead of guessing from the model id (a `openai/…`
    /// OpenRouter row would otherwise resolve to the direct OpenAI provider and fail on its key).
    case modelPicker(PresentationAction<ModelPickerFeature.Action>)
    /// A `config.set` that failed for good (the #17 heal has already had its single replay).
    /// Carries the rejected `value` so the latch banner can name it and `previousValue` so the
    /// optimistic picker write can roll back (`previousProvider`: the sheet's provider, `model`
    /// key only). One path serves both keys (#81).
    case configSetFailed(
      key: String, value: String, previousValue: String?, previousProvider: String?, error: GatewayError
    )
    /// Fresh `session.mutate` fences (#157): adopted only if they don't move backwards.
    case sessionFencesLearned(SessionFences)
    /// The host refused a guarded model switch until confirmed (#157): nothing was written.
    case modelSwitchNeedsConfirmation(
      model: String, provider: String?, token: String, message: String,
      previousValue: String?, previousProvider: String?
    )
    /// A `hermes-file:` link in the transcript was tapped (routed by `ChatView`'s one
    /// `OpenURLAction`). Raises the preview sheet for `path`; a no-op while one is already up.
    case fileReferenceTapped(path: String)
    case filePreview(PresentationAction<FilePreviewFeature.Action>)
    case renameButtonTapped
    case confirmRename
    case renameFailed(previousTitle: String?)
    case cancelRename
    // Archive / Delete from the ⋯ menu: confirm → the PARENT runs the REST call under the
    // chat's OWN profile (`Delegate.removeSession`) and tears the slot down only on the
    // server's acknowledgement; a failure comes back here while the slot still holds it.
    case archiveButtonTapped
    case deleteButtonTapped
    case confirmationDialog(PresentationAction<Dialog>)
    case archiveFailed(id: ChatID, error: RESTError)
    case deleteFailed(id: ChatID, error: RESTError)
    // Attachments (#8)
    case attachPhotosTapped
    case attachCameraTapped
    case attachFilesTapped
    case attachmentAdded(ComposerAttachment)
    /// Images pasted into the composer (#54) — the fourth attachment source, entering at the
    /// same point as the three pickers. The view's paste coordinator already resolved the
    /// clipboard's `NSItemProvider`s into `PickedItem`s (the implicit pasteboard grant is
    /// scoped to the paste command, so the load cannot be deferred into an effect), which is
    /// why this arrives pre-loaded rather than as an `attachPastedTapped`-style trigger.
    /// One action per paste — one user act, one capability check, one ordering assertion.
    /// An **empty** batch is meaningful: the clipboard advertised an image (that is the only
    /// reason the view claims **Paste**) and none of it could be loaded → error banner. A
    /// batch with a non-zero `droppedCount` is just as meaningful: some of a multi-image paste
    /// survived and the rest did not, which the user has to be told before sending what looks
    /// like the complete set. Only honoured by the state that sent the matching
    /// `attachmentsPasting` — a batch reaching a replacement chat is dropped.
    case attachmentsPasted(PickedBatch)
    /// A paste was claimed and its providers are loading. Sent synchronously from the view's
    /// paste coordinator, and always followed by exactly one `attachmentsPasted`; the pair
    /// brackets the window in which `canSend` must stay down (see `pendingPasteCount`) and
    /// identifies the chat the batch belongs to.
    case attachmentsPasting
    /// A picker returned fewer files than the user chose (an iCloud original that never
    /// downloaded, an unreadable file, a type that could not be re-encoded). A **cancel**
    /// never sends this — `PickedBatch.droppedCount` is what separates the two — so the
    /// banner only ever fires on something the user actually asked for and lost.
    case attachmentsDropped(count: Int)
    /// A picker closed and everything it returned is staged (`pendingPickCount`).
    case attachmentPickFinished
    case removeAttachment(id: ComposerAttachment.ID)
    /// `fromQueue` marks a drained entry's upload+submit (#66): the echo row still lands,
    /// but the live composer must NOT be cleared (it belongs to whatever the user typed
    /// since) and the standing `drainingEntry` is consumed instead.
    case attachmentsSubmitted(displayText: String, images: [Data], rowID: UUID, fromQueue: Bool)
    case attachmentUploadFailed(message: String)
    case attachmentsUnsupportedDetected
    // Slash commands (#36)
    case commandCatalogLoaded(CommandCatalog)
    case commandsUnsupportedDetected
    /// A row in the suggestion panel was tapped — put its insertion text in the composer
    /// ("/cmd " trailing-space ready for args, or "/cmd sub"). Nothing else changes; the
    /// computed `slashSuggestions` updates/clears automatically and the keyboard stays up.
    case slashSuggestionTapped(SlashSuggestion)
    /// The slash pipeline produced its ephemeral output (`slash.exec` or an
    /// `exec`/`plugin` directive): append the bubble-less `commandOutput` row, unlock the
    /// composer, then fire the full server-authoritative refresh (`session.resume` →
    /// `applyActivate` via `.slashHistoryRefreshed`, carrying the ephemeral output row
    /// across the wholesale replace). The output is local-only, desktop parity — a normal
    /// hydrate drops it (never in server history).
    case slashCommandOutput(String)
    /// A `send` directive's `notice` (e.g. "⊙ Goal set …" from `/goal`) — the backend's
    /// only user feedback before the directive's message is submitted. Renders the output
    /// row ONLY: no lock/turn-state changes (the `prompt.submit` that follows owns the
    /// turn lifecycle). Desktop parity (`slash.ts` renders the notice before submitting).
    case slashCommandNotice(String)
    /// A `skill`/`send` directive's `prompt.submit` landed: the slash round-trip is over
    /// (releasing the mid-exec hydrate guard) but a real turn now owns the composer lock,
    /// so nothing else changes.
    case slashCommandHandedOff
    /// A `prefill` directive (`/undo`): the server rewound history and hands back the
    /// undone message for editing. Drop it into the composer, render the notice as the
    /// output row, unlock. `notice` arrives pre-trimmed-or-nil.
    case slashCommandPrefill(message: String, notice: String?)
    /// The slash pipeline failed outright: banner + unlock (never a swallowed `try?`).
    case slashCommandFailed(message: String)
    /// The post-command refresh landed — the FULL server-authoritative `session.resume`
    /// payload, applied through `applyActivate` (slash commands mutate history: `/undo`
    /// rewinds, `/compress` rewrites, `/retry` truncates). The ephemeral `commandOutput`
    /// rows are carried across the wholesale replace by the reducer.
    case slashHistoryRefreshed(ActivateResponse)

    /// The ⋯ menu's destructive confirmations.
    public enum Dialog: Equatable, Sendable {
      case confirmArchive
      case confirmDelete
    }

    /// Signals the parent (`AppFeature`) routes: the dead-session signal that raises the
    /// re-auth modal (reconnect backoff is paused for it), and the authoritative
    /// working-state change that drives the session-list glow.
    @CasePathable
    public enum Delegate: Equatable, Sendable {
      /// The gated session is fully dead (ws-ticket `401`). Re-auth is required — do **not**
      /// keep retrying the socket.
      case sessionExpired
      /// The agent's authoritative working state for this session changed — emitted on
      /// `message.start` (running), `message.complete`/`error` (stopped), and from the
      /// `session.resume` `running` flag on hydrate. The parent routes this to the
      /// session list so the row's working glow clears/sets INSTANTLY (event-driven),
      /// rather than waiting for the next poll. Always server-confirmed — never a cached
      /// guess (the SQLite `running-guess` must never start a glow on its own).
      case runningChanged(sessionID: ChatID, running: Bool)
      /// A new chat's first send (r11) stopped before any turn started — its `session.create`
      /// failed, or a pending model/effort write failed or needs confirmation. `isSending`
      /// just cleared, but there may be no session id for `runningChanged`, so the parent gets
      /// this id-less signal instead and applies the same detached-slot teardown policy.
      case firstSendStopped
      /// A menu of the empty hero picked another server or profile for this unsent chat
      /// (`canSwitchNewChat`). The parent replaces the slot; a nil profile is the one last used
      /// on that server.
      case newChatSwitched(server: ServerID, profileName: String?)
      /// A branch `session.create` resolved (#34) — the parent replaces the slot with a
      /// chat PRIMED from the create response (the full `SessionHandle`: stored id for
      /// list/marker identity + live id for `session.activate` attach). The new session
      /// has no DB row until its first prompt, so it must NOT be opened through the
      /// resume-by-stored-id flow — `session.resume` hard-fails "session not found".
      /// Also carries the SEED (text + parent id) the parent copies onto the replacement
      /// chat's `branchSeed`, so a server-side reap of the never-prompted branch can be
      /// healed by replaying the seeded create.
      case branchCreated(BranchCreation)
      /// The user CONFIRMED Archive/Delete from this chat's ⋯ menu. The PARENT runs the REST
      /// round-trip in its own effect — a slot effect is cancelled when the user navigates
      /// away or picks another chat (`.ifLet`), which would drop a server-applied removal's
      /// cleanup — and on success applies the list contract (row/pin/seen drop, teardown;
      /// for Delete the snapshot wipe and badge entry too).
      case removeSession(SessionRemoval)

      /// The `removeSession` payload: everything the parent needs to run the call after the
      /// slot is gone — the session, the chat's connection and its OWN profile (never the
      /// list's: the slot survives a sidebar profile switch).
      public struct SessionRemoval: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case archive, delete }
        public var kind: Kind
        public var id: ChatID
        public var connection: ServerConnection
        public var profileName: String?

        public init(kind: Kind, id: ChatID, connection: ServerConnection, profileName: String?) {
          self.kind = kind
          self.id = id
          self.connection = connection
          self.profileName = profileName
        }
      }

      /// The `branchCreated` payload: the create response's handle plus the client-held
      /// seed that can rebuild the branch wholesale after an orphan reap.
      public struct BranchCreation: Equatable, Sendable {
        public var handle: SessionHandle
        /// Nil for a session-authority branch (#159): the child is a persisted copy of the
        /// parent's history, so it resumes by stored id and has nothing to rebuild.
        public var seed: State.BranchSeed?

        public init(handle: SessionHandle, seed: State.BranchSeed?) {
          self.handle = handle
          self.seed = seed
        }
      }
    }
  }

  /// What an answered server request leaves behind: the transcript status row appended on
  /// `ok` (never a secret value), and the banner shown when the answer fails to send.
  public struct AnswerEcho: Equatable, Sendable {
    public var kind: String
    public var text: String
    public var failureBanner: String

    public init(kind: String, text: String, failureBanner: String) {
      self.kind = kind
      self.text = text
      self.failureBanner = failureBanner
    }
  }

  private enum CancelID: Hashable {
    case socket, reconnect, hydrate, copyFeedback, copyIDToast, voiceLevels, voiceTimer,
         turnTimer, persist
    /// The reconnect `session.events.since` read (#98): one outstanding; a deliberate
    /// teardown or a socket drop cancels it (the next `.ready` re-runs it).
    case eventReplay
    case approvalModeRead
    /// One id per `config.set` key so a newer pick for that key supersedes the in-flight
    /// one: a cancelled effect never emits `.configSetFailed`, so a stale rejection can't
    /// roll the newer value back. The two keys never cancel each other.
    case configSet(String)
    /// The one read-aloud clip (#74): synthesis + playback. A new read supersedes it.
    case ttsPlayback
  }

  /// Why a read-aloud clip failed (#74): the `speak` REST call, or the player.
  public enum ReadAloudFailure: Error, Equatable, Sendable {
    case rest(RESTError)
    case playback(TTSPlaybackError)
  }

  /// Debounce window for write-back so heavy streaming doesn't thrash SQLite.
  private static let persistDebounce: Duration = .seconds(1)

  /// How long a copy confirmation stays up. Shared by the code-block checkmark and the
  /// "Session ID copied" toast so the two can't visually desync.
  static let copiedFeedbackDuration: Duration = .seconds(1.5)

  /// How long a read-aloud barge-in stamp stays valid (#74; desktop `INTERRUPT_TTL_MS`).
  private static let readAloudInterruptTTL: TimeInterval = 120

  @Dependency(\.hermesGateway) var gateway
  @Dependency(\.hermesREST) var rest
  @Dependency(\.chatSnapshot) var chatSnapshot
  @Dependency(\.preferences) var preferences
  @Dependency(\.date.now) var now
  @Dependency(\.continuousClock) var clock
  @Dependency(\.uuid) var uuid
  @Dependency(\.pasteboard) var pasteboard
  @Dependency(\.audioRecorder) var audioRecorder
  @Dependency(\.tts) var tts
  @Dependency(\.idleTimer) var idleTimer
  @Dependency(\.attachmentPicker) var attachmentPicker
  @Dependency(\.debugLog) var debugLog
  @Dependency(\.filePreview) var filePreviewClient

  public init() {}

  public var body: some ReducerOf<Self> {
    // The two draft edges (#183) wrap the WHOLE feature, `BindingReducer` included: the user
    // emptying the composer is a binding write.
    core
      .onChange(of: \.sessionKey) { oldKey, newKey in
        Reduce { state, _ in
          moveDraft(from: oldKey, to: newKey, &state)
          return .none
        }
      }
      .onChange(of: \.isComposerBlank) { _, isBlank in
        // The ONE place a draft is cleared, whatever emptied the composer (a send, a queued
        // submit, a slash command, a landed attachment send, the user).
        Reduce { state, _ in
          if isBlank, let id = state.chatID { chatSnapshot.deleteDraft(id) }
          return .none
        }
      }
      .onChange(of: \.awaitsFirstPersist) { awaited, awaits in
        // A new chat's first message landed: the server has the session now. The ONE place the
        // last used server and profile are written, so a menu choice alone, or a first send that
        // failed, never moves them.
        Reduce { state, _ in
          if awaited, !awaits, !state.resumesStoredSession {
            preferences.rememberNewChat(
              on: state.connection.serverID, profileName: state.profileName
            )
          }
          return .none
        }
      }
  }

  @ReducerBuilder<State, Action>
  private var core: some ReducerOf<Self> {
    BindingReducer()
    Reduce { state, action in
      switch action {
      case .binding:
        return .none

      case .delegate:
        // Bubbled to the parent (AppFeature) — no local state change.
        return .none

      case let .newChatProfileTapped(name):
        guard state.canSwitchNewChat, name != state.profileName else { return .none }
        return .send(.delegate(.newChatSwitched(
          server: state.connection.serverID, profileName: name
        )))

      case let .newChatServerTapped(id):
        guard state.canSwitchNewChat, id != state.connection.serverID else { return .none }
        return .send(.delegate(.newChatSwitched(server: id, profileName: nil)))

      case .task:
        // History is now hydrated server-authoritatively from the `session.resume`
        // response on `.ready` — see `hydrate`. No separate
        // REST `loadHistory` call: the activate response carries `messages` + `info` +
        // `running` + `inflight`, and rebuilding the transcript wholesale from it is what
        // keeps model/usage/status correct on every re-open (the core state-sync fix).
        //
        // The view's `.task` fires on EVERY appearance — including re-appearing over a
        // live slot after a nav pop. Only the slot's FIRST appearance performs the
        // initial connect; re-opens are routed by `AppFeature` through `.reattached`,
        // which must not cancel-and-redial a healthy socket.
        //
        // Every appearance puts the chat back on screen (#74: auto-speak + keep-awake gate).
        guard !state.hasStarted else {
          returnOnScreen(&state)
          return .none
        }
        state.isOnScreen = true
        state.hasStarted = true
        // The read-aloud toggle is device-local (#74): one synchronous read per slot. Armed
        // when on, so the replies already painted (instant-paint snapshot) are never read.
        state.autoSpeakReplies = preferences.loadAutoSpeakReplies()
        if state.autoSpeakReplies { arm(&state) }
        // The launch action's one-shot (#93 / #138) is consumed HERE, at first start — never
        // on a later `.ready`. Recording is REST-transcribed and attachments upload at send
        // time, so none of them needs to wait for the socket.
        return .merge(connect(state.connection), consumePendingLaunchAction(&state))

      case .viewDisappeared:
        // View-only cleanup: the screen left, but the slot (socket, streaming fold,
        // turn ticker, persist debounce) lives on — `AppFeature` decides teardown. Off
        // screen, a detached slot never starts reading (#74).
        state.isOnScreen = false
        return releaseVoiceResources(&state)

      case .teardown:
        resetPendingApprovalMode(&state)
        state.isReplayReadPending = false
        state.composerFocusRequest = nil
        state.fold = FoldExpansion()
        // `filePreview` and `modelPicker` (the `@Presents` children) are deliberately NOT in
        // this list: their load and download effects are wrapped by `.ifLet`, which cancels
        // them when the sheet is dismissed and when `AppFeature` nils the whole slot
        // (`.clearLiveChat` — the mandatory nil-out) — the same `ifLet` cancellation this
        // feature's own un-ID'd one-shot effects rely on. There is no child `CancelID` to
        // name here. (The picker's `config.set`s are the PARENT's `CancelID.configSet`
        // effects, which outlive the sheet on purpose — a pick still applies.) The preview's
        // finished Share download (`downloadedURL`, a file, not an effect) is removed by
        // `AppFeature` at the nil-out (`releaseSlotFilePreviewTemp`).
        return .merge(
          releaseVoiceResources(&state),
          .cancel(id: CancelID.socket),
          .cancel(id: CancelID.reconnect),
          .cancel(id: CancelID.hydrate),
          .cancel(id: CancelID.eventReplay),
          .cancel(id: CancelID.turnTimer),
          .cancel(id: CancelID.persist),
          .cancel(id: CancelID.configSet("approvals.mode")),
          .cancel(id: CancelID.approvalModeRead)
        )

      case .teardownSocketOnly:
        resetPendingApprovalMode(&state)
        // Cancelling the socket effect drops its trailing `await send(.gatewayClosed)`
        // (TCA discards sends from a cancelled task), so no backoff reconnect is
        // scheduled while suspended — `.foreground` owns the redial. Everything else
        // (streaming fold pointers, turn ticker, debounced persist) stays untouched:
        // the state must survive intact for the foreground hydrate's #26 preservation of
        // a still-running turn's live reasoning/tool rows.
        //
        // Also cancel any pending hydrate: socket cancellation resumes its RPC with
        // `.disconnected`, and a stale `.activateResult` reducing AFTER this deliberate
        // teardown could otherwise act on a socket we just chose to drop (e.g. redial
        // while backgrounded after grace expiry, wasting a single-use ws-ticket). The same
        // goes for a pending replay read (#98): the foreground `.ready` re-runs it from the
        // untouched cursor.
        //
        // Read aloud (#74): reached only while backgrounded, so `.sceneBackgrounded` has
        // normally stopped the clip already — stop it explicitly anyway (this path does not
        // run `releaseVoiceResources`).
        state.status = .reconnecting
        state.hasRequestedSession = false
        state.isReplayReadPending = false
        return .merge(
          stopReadAloudPlayback(&state),
          .cancel(id: CancelID.socket),
          .cancel(id: CancelID.reconnect),
          .cancel(id: CancelID.hydrate),
          .cancel(id: CancelID.eventReplay),
          .cancel(id: CancelID.configSet("approvals.mode")),
          .cancel(id: CancelID.approvalModeRead)
        )

      case .loadOlderRequested:
        // Reveal another page of older rows, clamped at the top of the transcript. Purely a
        // window move over the already-fetched in-memory transcript (no network). Pages from
        // the SNAPPED start — what is actually showing — so each request reveals a full page.
        state.windowStart = max(0, state.snappedWindowStart - State.pageSize)
        return .none

      case let .turnHeaderTapped(ordinal):
        state.fold.toggleTurn(ordinal: ordinal, isRunning: ordinal == state.runningTurnOrdinal)
        return .none

      case let .runSummaryTapped(key):
        state.fold.toggleRun(key)
        return .none

      case let .toolCallTapped(key):
        state.fold.toggleCall(key)
        return .none

      case .turnTick:
        state.turnSeconds += 1
        return .none

      case let .gatewayEvent(event):
        return reduceGatewayEvent(event, into: &state)

      case let .gatewayFrame(frame):
        if case .ready = frame.event {
          applyReadyReplayRules(frame, into: &state)
        }
        advanceReplayCursor(frame, into: &state)
        return reduceGatewayEvent(frame.event, into: &state)

      case let .eventReplayResult(result):
        return applyEventReplayResult(result, into: &state)

      case .gatewayClosed:
        resetPendingApprovalMode(&state)
        state.hasRequestedSession = false
        // Finalize anything mid-stream so a dropped socket doesn't leave a row
        // spinning forever; the transcript itself persists across the reconnect.
        finalizeInFlight(into: &state)
        // A replay read in flight on the dead socket (#98) is moot: the next `.ready`
        // re-runs it from the same cursor.
        state.isReplayReadPending = false
        // A dead session already paused us (see `.authExpired`): the stream finishing is just
        // the tail of that — don't schedule a backoff reconnect, wait for re-auth.
        guard !state.awaitingReauth else {
          return .merge(.cancel(id: CancelID.turnTimer), .cancel(id: CancelID.eventReplay),
                        .cancel(id: CancelID.configSet("approvals.mode")), .cancel(id: CancelID.approvalModeRead))
        }
        state.status = .reconnecting
        state.reconnectAttempt += 1
        let delay = backoffDelay(attempt: state.reconnectAttempt)
        return .merge(
          .cancel(id: CancelID.turnTimer),
          .cancel(id: CancelID.eventReplay),
          .cancel(id: CancelID.configSet("approvals.mode")),
          .cancel(id: CancelID.approvalModeRead),
          .run { [clock] send in
            try await clock.sleep(for: delay)
            await send(.reconnectTick)
          }
          .cancellable(id: CancelID.reconnect, cancelInFlight: true)
        )

      case .reconnectTick:
        return connect(state.connection)

      case let .resumeAfterReauth(connection):
        // The re-auth modal minted a fresh session for the same user. Swap in the new auth
        // regime (fresh cookies), lift the pause, and reconnect — the socket re-mints a
        // ws-ticket from the new cookies and the transcript resumes in place.
        state.connection = connection
        state.awaitingReauth = false
        state.status = .reconnecting
        state.reconnectAttempt = 0
        return .merge(
          .cancel(id: CancelID.reconnect),
          connect(connection)
        )

      case let .sessionResult(.success(handle)):
        return applySessionCreated(handle, into: &state)

      case let .firstSendCreated(.success(handle)):
        guard state.firstSendPhase == .creating else { return .none }
        // A command-shaped draft routes by the catalog (#36), so when the open-time
        // session-less fetch brought none, load it for the new session FIRST and route after.
        let draft = state.firstSendDraft
        let waitsForCatalog = SlashSuggestionFilter.isCommandShaped(draft?.text ?? "")
          && draft?.attachments.isEmpty == true
          && state.commandCatalog == nil && !state.commandsUnsupported
        let bookkeeping = applySessionCreated(handle, fetchCatalog: !waitsForCatalog, into: &state)
        guard waitsForCatalog else { return .merge(bookkeeping, advanceFirstSend(&state)) }
        state.firstSendPhase = .loadingCatalog
        return .merge(
          bookkeeping,
          commandCatalogEffect(state, sessionID: handle.sessionID, advancesFirstSend: true)
        )

      case let .firstSendCreated(.failure(error)):
        guard state.firstSendPhase == .creating else { return .none }
        // No session, no row, no submit: the draft and the pending picks stay for a retry
        // (the next tap runs the create again). Never retried automatically.
        state.firstSendPhase = nil
        keepFirstSendDraft(&state)
        state.isSending = false
        state.errorBanner = error.isDisconnected || error == .notConnected || error.isTimedOut
          ? "Couldn’t start the chat — the connection dropped. Try again."
          : error.message
        return .send(.delegate(.firstSendStopped))

      case .firstSendAdvance:
        guard state.firstSendPhase != nil else { return .none }
        return advanceFirstSend(&state)

      case let .pickerSessionCreated(.success(handle)):
        guard state.isCreatingPickerSession else { return .none }
        state.isCreatingPickerSession = false
        let bookkeeping = applySessionCreated(handle, into: &state)
        // Picks held for the first send now have a session to go to.
        let picks = flushPendingPicks(&state)
        guard state.modelPicker != nil else { return .merge(bookkeeping, picks) }
        return .merge(
          bookkeeping, picks, .send(.modelPicker(.presented(.sessionCreated(handle.sessionID))))
        )

      case let .pickerSessionCreated(.failure(error)):
        guard state.isCreatingPickerSession else { return .none }
        state.isCreatingPickerSession = false
        state.modelPicker?.error = error.message
        return .none

      case let .usageResponse(usage):
        state.usage = usage
        return .none

      case let .sessionResult(.failure(error)):
        // A dropped socket (e.g. lock/unlock) reconnects on its own — the `.reconnecting`
        // status conveys it; don't raise a banner that would linger past reconnect. Surface
        // only real protocol/server failures.
        if error.isDisconnected {
          state.status = .reconnecting
        } else {
          state.errorBanner = error.message
        }
        return .none

      case let .activateResult(.success(response)):
        return applyActivate(response, into: &state)

      case let .activateResult(.failure(error)):
        // Structural fix (2026-07-24 review) — see the `hasReplayedBranchSeed`/probe doc
        // comment on `State` for the full invariant. Before ever assuming an unpersisted
        // branch was never prompted, probe once PER NOT-FOUND EVENT (no spend/refund
        // budget — see the State doc comment): `session.activate` (attach-by-live-id) is
        // live-only — no DB fallback — so its "not found" does NOT prove the branch has no
        // history: the server persists the DB row in `prompt.submit`
        // (`_ensure_session_db_row` + `_persist_branch_seed`) BEFORE `message.start`
        // reaches the client, under the row's PERSISTED key (`storedSessionID`, the
        // server's `session_key` / `session.create`'s `stored_session_id`) — a DIFFERENT
        // value from the live `attachLiveSessionID` (`session.create`'s `session_id`)
        // `session.activate` just 404'd on (probing with `attachLiveSessionID` always
        // 404s, fully defeating this guard). `session.resume` DOES fall back to the DB by
        // `session_key`, so try it, by `storedSessionID`, first — only a not-found from
        // the PROBE proves the branch is truly unpersisted. Gated only on
        // `!hasReplayedBranchSeed` (once a replay this hydrate has already established
        // there's nothing to find, re-probing the fresh replayed session is pointless —
        // its own not-found falls straight through to the degrade below).
        if error.isSessionNotFound, state.attachLiveSessionID != nil,
           let storedID = state.storedSessionID, !state.hasReplayedBranchSeed {
          // The stale live id this hydrate just 404'd on is no longer trustworthy — nil
          // it NOW (before the probe's result is even awaited) so `canSend` blocks a
          // concurrent submit's own independent self-heal from racing this recovery with
          // a second, untracked `session.create`.
          state.liveSessionID = nil
          return probeBranchResume(sessionID: storedID, profile: state.profileName)
        }
        if Self.isNotFoundByID(error, state),
           let storedID = state.storedSessionID, let fallback = state.fallbackProfileName {
          return hydrateInFallbackProfile(sessionID: storedID, profileName: fallback)
        }
        return handleActivateFailure(error, into: &state)

      case let .fallbackActivateResult(profileName, .success(response)):
        // The profile is confirmed: the chat, and its draft, go there before anything is keyed
        // on it.
        moveToProfile(profileName, &state)
        return applyActivate(response, into: &state)

      case let .fallbackActivateResult(_, .failure(error)):
        // A not-found here ends the search; the chat keeps the profile it was opened with.
        return handleActivateFailure(error, into: &state)

      case let .branchResumeProbeResult(.success(response)):
        // The probe found what `session.activate` couldn't: a persisted DB row under
        // the branch's stored key. Treat this exactly like `message.start` clearing the
        // unpersisted-branch bookkeeping — it's now a normal persisted session with real
        // history, hydrated via the standard authoritative path.
        state.attachLiveSessionID = nil
        state.branchSeed = nil
        state.hasReplayedBranchSeed = false
        return applyActivate(response, into: &state)

      case let .branchResumeProbeResult(.failure(error)):
        // Structural fix (2026-07-24 review): there is no budget to refund here (see the
        // `State` doc comment) — a transport-shaped interruption (socket drop / deliberate
        // teardown while the probe was in flight, or a cancellation from a superseding
        // `.foreground`/`.reattached`/`.teardownSocketOnly`) is simply no server verdict,
        // so it re-arms status-only; the next not-found re-probes from scratch (nothing
        // was ever spent). Mirrors `.branchReplayResult(.failure)`'s transport handling.
        if error.isDisconnected || error == .notConnected {
          state.status = .reconnecting
          // The companion `.gatewayClosed` owns the backoff redial — don't stack one.
          return .none
        }
        if error.isTimedOut {
          // A HALF-OPEN socket may never surface `.gatewayClosed` — schedule the redial
          // ourselves so the chat isn't stranded in `.reconnecting`; the fresh `.ready`
          // re-hydrates and, on a repeat not-found, re-probes.
          state.status = .reconnecting
          guard !state.awaitingReauth else { return .none }
          state.hasRequestedSession = false
          return .merge(
            .cancel(id: CancelID.reconnect),
            connect(state.connection)
          )
        }
        // A genuine rejection: either the positive evidence a real not-found provides
        // (falls through to `handleActivateFailure`'s `error.isSessionNotFound` seed-replay
        // branch — the ONLY place the seed is ever replayed) or some other server error
        // (session cap, internal error, malformed payload) that is NOT proof of absence and
        // so does NOT replay — it surfaces via `errorBanner` there instead, leaving the
        // seed/attach bookkeeping standing for the next retry. Either way, nothing here
        // needs a budget to protect: a non-not-found error simply isn't matched by the
        // replay branch's `error.isSessionNotFound` gate.
        return handleActivateFailure(error, into: &state)

      case .persistSnapshotTick:
        // Debounced write-back landed: persist a fresh non-authoritative snapshot.
        return persistSnapshotNow(state)

      case .persistNow:
        // App backgrounding: don't wait for the 1s debounce — cancel it and write the
        // snapshot synchronously now. Reaffirm the turn-start anchor while a turn is in
        // flight so a kill mid-turn doesn't lose the elapsed-timer start instant.
        let anchor = state.isSending ? setTurnAnchor(state) : .none
        return .merge(
          .cancel(id: CancelID.persist),
          persistSnapshotNow(state),
          anchor
        )

      case .foreground:
        // Read aloud (#74): returning to the app is a speak edge — a reply that completed
        // LIVE while backgrounded was held, and is read now whatever the socket is doing
        // (so the check runs before the redial / pending-read early returns).
        state.isSceneBackgrounded = false
        let speak = autoSpeakIfReady(&state)
        return .merge(speak, reattach(&state))

      case .reattached:
        // A re-push of the chat is not a speak edge (#74): navigating back never starts
        // reading — it only puts the chat back on screen.
        returnOnScreen(&state)
        return reattach(&state)

      case .composerSubmitted:
        // Mid-turn the draft QUEUES instead of submitting (#66): the send arrow returns as
        // soon as the composer has content (empty composer keeps Stop), and nothing goes on
        // the wire until the turn ends — the server's `busy_input_mode` policy deliberately
        // never engages from mobile (its queued slot is merge-only with no edit/delete API).
        // The queue entry freezes the whole draft; the drain replays it through the normal
        // submit pipeline (attachments, slash routing, #17 heal) once the session is idle.
        // The first-send pipeline (r11) is already sending this very draft: a second tap
        // (double tap) must neither queue it nor start a second create.
        guard state.firstSendPhase == nil else { return .none }
        if state.isSending || state.slashExecInFlight {
          guard state.canQueue else { return .none }
          let queuedText = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
          // Degenerate "/" or "/ <payload>" fails the same local check the idle path runs —
          // WITHOUT consuming the draft (queuing it would only fail at drain time, out of
          // sight of the typo).
          if SlashSuggestionFilter.isCommandShaped(queuedText), state.commandCatalog != nil,
             parseSlashCommand(queuedText).name.isEmpty {
            state.errorBanner = "Command failed: empty command"
            return .none
          }
          state.queuedPrompts.append(
            QueuedPrompt(id: uuid(), text: queuedText, attachments: state.attachments)
          )
          state.composerText = ""
          state.attachments = []
          // Typing barge-in (#74): the queued entry's eventual `prompt.submit` carries it.
          return stopReadAloudPlayback(&state, bargeIn: true)
        }
        guard state.canSend else { return .none }
        if state.liveSessionID == nil, state.needsFirstCreate {
          // A new plain chat creates its server session on its first send (r11), never on
          // open. `isSending` holds the composer (one create per tap); the draft and the
          // attachments stay put until `submitDraft` takes them, so a failed create loses
          // nothing. Same params as the old open-time create: the slot's profile only.
          // The draft is saved NOW: what goes out is the composer as it was on this tap,
          // whatever is typed, attached or cleared while the session is created.
          state.isSending = true
          state.errorBanner = nil
          state.firstSendPhase = .creating
          state.firstSendDraft = State.FirstSendDraft(
            text: state.composerText.trimmingCharacters(in: .whitespacesAndNewlines),
            attachments: state.attachments
          )
          let profile = state.profileName
          return .run { [gateway] send in
            await send(.firstSendCreated(createSessionRPC(fields: [:], profile: profile, gateway: gateway)))
          }
        }
        guard let sessionID = state.liveSessionID else { return .none }
        // Typing barge-in (#74): a user send silences the clip and stamps the latch, which
        // this very submit consumes (`interrupted: true` on its `prompt.submit`).
        let bargeIn = stopReadAloudPlayback(&state, bargeIn: true)
        // Trim stray leading/trailing whitespace/newlines (soft-wrap, dictation, accidental
        // returns) before submitting; interior formatting is preserved (#31). `canSend`
        // already rejects whitespace-only input with no attachments, so the text can only be
        // empty here when attachments carry the send.
        let text = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        return .merge(bargeIn, submitDraft(
          text: text, attachments: state.attachments, fromQueue: false,
          sessionID: sessionID, state: &state
        ))

      case let .drainedEntryHeld(entry, rowID):
        // The server owns the entry now: consumed, never re-drained. Only its OWN draining
        // slot is cleared: a late receipt (authority hosts answer separately from the event
        // stream) must not clear the next entry's, or that one's failure couldn't re-park it.
        if state.drainingEntry?.id == entry.id { clearDrainingEntry(into: &state) }
        // A session-authority host answers `queued` to EVERY admission (rows are inserted
        // queued) and its Stop never drops a queued admission: nothing more to track.
        guard !state.isSessionAuthority else { return .none }
        // A legacy host was running another turn and holds this one for the turn after.
        // Its echo row stays (desktop keeps the input on a `queued` receipt); it sits above
        // the running turn's answer until the next hydrate rebuilds the transcript.
        state.heldDrain = State.HeldDrain(entry: entry, rowID: rowID, sawTurnEnd: false)
        return .none

      case let .promptSubmitFailed(message):
        state.errorBanner = "Prompt failed: \(message)"
        state.isSending = false
        // A drained entry's submit failed (#66) — back to the panel's head, parked, so the
        // queued message is never silently lost (echo row removed with it).
        reparkDrainingEntry(into: &state)
        // The anchor was written on submit; a failed submit never starts a turn (no
        // `message.start`/`complete` to clear it), so clear it here. This keeps every
        // `setTurnAnchor` paired with a clear, so anchors can't accumulate for sessions that
        // never produce a snapshot row (those aren't counted by the LRU sweep, which only
        // evicts `sessions` rows).
        // This is also a CLIENT-SIDE turn end — no server event will ever follow — so emit
        // `runningChanged(false)` like `.messageComplete`/`.error` do: a DETACHED slot kept
        // alive only while running would otherwise leak forever (`AppFeature`'s teardown
        // policy keys off this delegate). Harmless to the list glow (it only lights on
        // `message.start`).
        return .merge(clearTurnAnchor(state), runningChanged(false, state))

      case let .liveSessionIDRefreshed(liveSessionID, storedSessionID):
        // Self-heal landed a fresh runtime id (#17). Swap it in so subsequent RPCs target the
        // valid session; do NOT touch the transcript (the retried RPC's events repaint it, and a
        // wholesale replace here would wipe the optimistic user/attachment row mid-retry).
        if liveSessionID != state.liveSessionID { state.sessionFences = nil } // the old id's (#157)
        state.liveSessionID = liveSessionID
        state.storedSessionID = storedSessionID ?? state.storedSessionID
        if state.branchSeed != nil {
          // The heal replayed the SEEDED create for a reaped unpersisted branch (#34):
          // the fresh session is again live-only (its DB row lands when the replayed
          // submit's `message.start` fires moments later), so keep attaching by live id
          // and keep the seed for a further reap.
          state.attachLiveSessionID = liveSessionID
        } else {
          // The heal bound this chat to a real resumed/recreated session — any
          // unpersisted-branch bookkeeping (#34) is stale now and must not redirect
          // later hydrates.
          state.attachLiveSessionID = nil
        }
        state.status = .ready
        return .none

      case .interruptTapped:
        guard let sessionID = state.liveSessionID else { return .none }
        state.isSending = false
        // A manual Stop PARKS the queue (#66): auto-firing a queued prompt right after
        // would un-stop the agent the user just stopped (desktop park-on-explicit-stop
        // parity). Stop intent also wins over a not-yet-consumed Send-now arm.
        state.sendNowArmed = false
        if !state.queuedPrompts.isEmpty { state.isQueueParked = true }
        // The server's Stop also clears a legacy host's held `queued_prompt`: a held drain
        // that hasn't run goes back to the panel (#66: never silently lost).
        if let held = state.heldDrain, !held.sawTurnEnd { reparkHeldDrain(into: &state) }
        // Freeze the live turn + stop the elapsed timer (mirrors the `.error` /
        // socket-drop turn-ending paths) so an interrupt doesn't leave it shimmering forever.
        // Not consumed for read-aloud (#74): the interrupted turn's `message.complete` still
        // follows, and its final reply is read like any other.
        freezeTurn(into: &state)
        let profile = state.profileName
        return .merge(
          .cancel(id: CancelID.turnTimer),
          // Interrupt ends the turn — drop the anchor so it can't resurrect on hydrate.
          clearTurnAnchor(state),
          .run { [gateway] _ in
            _ = try? await gateway.send(
              "session.interrupt",
              GatewayParams.session("session.interrupt", sessionID: sessionID, profile: profile)
            )
          }
        )

      case let .queuedPromptDeleted(id):
        // The entry being steered is out of the user's hands until the server answers: its
        // text may already be in the turn, and an accept needs it for the echo row.
        guard id != state.steeringEntryID else { return .none }
        state.queuedPrompts.removeAll { $0.id == id }
        return .none

      case let .queuedPromptEditTapped(id):
        // Lift the entry back into the composer (`/undo`-prefill style) — only into an
        // EMPTY composer (no text, no staged attachments), so an edit can never clobber a
        // draft mid-typing. The panel disables the item on the same condition; this guard
        // is the authoritative one.
        guard id != state.steeringEntryID,
              state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              state.attachments.isEmpty,
              let index = state.queuedPrompts.firstIndex(where: { $0.id == id })
        else { return .none }
        let entry = state.queuedPrompts.remove(at: index)
        state.composerText = entry.text
        state.attachments = entry.attachments
        return .none

      case let .queuedPromptSendNow(id):
        guard id != state.steeringEntryID, let index = state.queuedPrompts.firstIndex(where: { $0.id == id }) else { return .none }
        // Promote to the head (the drain always fires the head) and un-park: an explicit
        // Send-now is the queue's resume signal after a Stop/error park.
        let entry = state.queuedPrompts.remove(at: index)
        state.queuedPrompts.insert(entry, at: 0)
        state.isQueueParked = false
        // Idle: fires immediately, ahead of everything else that was waiting.
        if !state.isSending, !state.slashExecInFlight {
          return drainQueueIfReady(into: &state)
        }
        // Busy: arm the one-shot override so the terminal event drains the promoted head
        // even where it would otherwise park (the interrupted turn's `.error`).
        state.sendNowArmed = true
        // A slash exec can't be interrupted (`session.interrupt` stops TURNS; the exec
        // round-trip finishes on its own) — the exec's terminal action drains the armed head.
        guard !state.slashExecInFlight, let sessionID = state.liveSessionID else { return .none }
        // Interrupt-then-send (desktop semantics): stop the current turn optimistically
        // (mirrors `.interruptTapped`, minus its park). The terminal event drains the
        // head — plus a deterministic re-check once the interrupt RPC resolves, covering
        // a turn that was already over or whose terminal was lost on a dropping socket.
        state.isSending = false
        freezeTurn(into: &state)
        let profile = state.profileName
        return .merge(
          .cancel(id: CancelID.turnTimer),
          clearTurnAnchor(state),
          .run { [gateway] send in
            _ = try? await gateway.send(
              "session.interrupt",
              GatewayParams.session("session.interrupt", sessionID: sessionID, profile: profile)
            )
            await send(.maybeDrainQueue)
          }
        )

      case .maybeDrainQueue:
        return drainQueueIfReady(into: &state)

      case let .queuedPromptSteer(id):
        // The entry stays queued while the RPC runs (`steeringEntryID` holds the drain), so a
        // refusal or a failure leaves it exactly where it was.
        guard state.canSteerQueued, let sessionID = state.liveSessionID,
              let entry = state.queuedPrompts.first(where: { $0.id == id }),
              SteerEligibility.isSteerable(entry)
        else { return .none }
        state.steeringEntryID = id
        state.steerAttemptedEntryIDs.insert(id)
        // Steering is a keep-it-moving intent, like Send-now: it lifts an earlier park. A Stop
        // while the RPC runs parks again, and the result leaves that park alone. It does not
        // barge in on read-aloud (#74): it is not a `prompt.submit`, and the queued entry
        // already silenced any clip when it was typed.
        state.isQueueParked = false
        let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Resume-only heal target: none for an attached or seeded branch (#34), whose stored
        // id has no row to resume.
        let storedSessionID = state.branchSeed == nil ? state.healTarget.storedSessionID : nil
        let profile = state.profileName
        return .run { [gateway] send in
          let outcome = await steerQueuedEntry(
            text: text, sessionID: sessionID, storedSessionID: storedSessionID,
            profile: profile, gateway: gateway, send: send
          )
          await send(.queuedPromptSteerResult(id: id, outcome: outcome))
        }

      case let .queuedPromptSteerResult(id, outcome):
        guard state.steeringEntryID == id else { return .none }
        state.steeringEntryID = nil
        switch outcome {
        case .accepted:
          // The live turn owns the text now: it leaves the queue and shows as the user's
          // bubble where it arrived (desktop `sealAcceptedCorrection`).
          // The queue was unparked when the steer went out; a Stop since then parked it
          // again on purpose, so it stays parked (stop intent wins, as with Send-now).
          if let index = state.queuedPrompts.firstIndex(where: { $0.id == id }) {
            let entry = state.queuedPrompts.remove(at: index)
            appendAcceptedSteer(entry.text, into: &state)
          }
        case .undelivered:
          // `rejected` (the session went idle first), `voice_stopped`, an unknown status, or
          // a stale id with nothing to resume: the entry stays put and drains as the next
          // prompt — the gateway's documented `rejected` contract. The server said no, so a
          // later hydrate must never take it for a lost accept.
          state.steerAttemptedEntryIDs.remove(id)
        case .unsupported:
          state.steerSupported = false
          state.steerAttemptedEntryIDs.remove(id)
        case let .failed(error):
          // A timeout or a drop leaves its fate unknown: it stays attempted, so a hydrate that
          // finds it in the turn drops it (and one that already did needs no banner). A server
          // error is a definite no.
          if !error.isDisconnected, !error.isTimedOut { state.steerAttemptedEntryIDs.remove(id) }
          if !error.isDisconnected, state.queuedPrompts.contains(where: { $0.id == id }) {
            state.errorBanner = "Couldn't steer: \(error.message)"
          }
        }
        // The drain waited on the steer. Every precondition is re-checked there (a running
        // turn, a park, a #98 replay read), so this is safe after any outcome.
        return drainQueueIfReady(into: &state)

      case let .respondToApproval(token, approve, all):
        // Narrow, never widen: Approve needs `once` in the server's choice set, and
        // "approve all" falls back to `once` when `session` is not offered.
        guard token == state.pendingInteractionToken, !state.isReplayReadPending,
              let interaction = state.pendingInteraction, case let .approval(request) = interaction,
              !approve || request.allowsOnce
        else { return .none }
        // Choice vocabulary matches `tools/approval.py`: "deny" blocks; "once" allows
        // just this command; "session" persists the pattern for the rest of the session.
        // Newer gateways require request-bound responses and ignore `all` when a
        // request id is present. Older gateways retain the session FIFO wire shape.
        let effectiveChoice = approve
          ? (all && request.allowsSessionChoice ? "session" : "once")
          : "deny"
        // Answering ANY approval moots the push-tap recovery hint (#30 workaround) — an
        // armed hint left behind (e.g. a tap whose consuming hydrate raced past it) must
        // not make a later, unrelated hydrate synthesize a phantom card.
        state.expectsPendingApproval = false
        // v7 server request: `request.answer`, and the card stays until the server
        // acknowledges — only `ok` / `expired` remove it (`serverRequestAnswered`).
        if let pending = state.presentedServerRequest {
          return answerServerRequest(
            pending,
            result: .object(["choice": .string(effectiveChoice)]),
            echoText: approve ? "Approved" : "Denied",
            failureBanner: Self.approvalFailureBanner,
            state: &state
          )
        }
        guard let sessionID = state.liveSessionID else { return .none }
        state.pendingInteraction = nil
        let rowID = uuid()
        state.transcript.append(
          ChatRow(id: rowID, kind: .status(kind: interaction.statusKind, text: approve ? "Approved" : "Denied"))
        )
        let fields: [String: JSONValue]
        if let requestID = request.requestID {
          fields = [
            "request_id": .string(requestID),
            "choice": .string(effectiveChoice),
            "all": .bool(false),
          ]
        } else {
          let choice = approve ? (all ? "session" : "once") : "deny"
          fields = [
            "choice": .string(choice),
            "all": .bool(all),
          ]
        }
        let heal = state.healTarget
        state.legacyApprovalAnswersThisTurn.insert(rowID)
        return .run { [gateway] send in
          func respond(_ targetID: String) async throws -> JSONValue {
            try await gateway.send(
              "approval.respond",
              GatewayParams.session("approval.respond", sessionID: targetID, profile: heal.profile, fields)
            )
          }
          do {
            // A stale live id self-heals once and replays (#17). The server resolves a
            // request-bound respond by its `request_id` on its own; the FIFO shape (older
            // agents, the push-tap recovered card) needs the healed id.
            let result = try await withSessionHeal(
              respond, sessionID: sessionID, heal: heal, gateway: gateway, send: send
            )
            // The server answers `{"resolved": n}` — the count of queue entries this
            // respond resolved. `0` means the queue was already empty (handled on another
            // client, or a recovered-card blind respond after the fact), so the optimistic
            // row must stop claiming "Approved"/"Denied". A missing key (older agent) is
            // treated as success — decode leniently, only actionable outcomes feed back.
            if result["resolved"]?.intValue == 0 {
              await send(.approvalRespondResult(rowID: rowID, resolved: 0))
            }
          } catch {
            await send(.legacyRespondFailed(
              rowID: rowID, interaction: interaction, banner: Self.approvalFailureBanner
            ))
          }
        }

      case let .serverRequestAnswered(id, echo, result):
        if state.answeringServerRequestID == id { state.answeringServerRequestID = nil }
        // A settled answer for the presented card takes down an earlier attempt's failure
        // banner (never another one, and never from a card already gone — the banner may be
        // the presented card's own).
        if case .success = result, state.presentedServerRequest?.id == id,
           state.errorBanner == echo.failureBanner {
          state.errorBanner = nil
        }
        switch result {
        case .success(.ok):
          state.transcript.append(ChatRow(id: uuid(), kind: .status(kind: echo.kind, text: echo.text)))
          removeServerRequest(id: id, into: &state)
        case .success(.expired):
          // Another surface answered first (or it timed out): say so, never a false
          // "Approved"/"Denied".
          state.transcript.append(
            ChatRow(id: uuid(), kind: .status(kind: echo.kind, text: "Already handled elsewhere"))
          )
          removeServerRequest(id: id, into: &state)
        case .failure:
          // The request is still open server-side, so the card stays answerable.
          state.errorBanner = echo.failureBanner
          return .none
        }
        // A card raised on an idle turn (a stopped snapshot's open request) was holding the
        // #66 queue back; its leaving is an idle edge.
        return drainQueueIfReady(into: &state)

      case let .approvalRespondResult(rowID, resolved):
        // Nothing was resolved server-side (verified no-op) — the approval was already
        // handled elsewhere. Patch the optimistic status row honestly; the next hydrate
        // replaces it wholesale with deterministic ids anyway (server wins), and a row
        // already replaced by such a hydrate is a silent nil-lookup no-op. The effect never
        // feeds back a resolved >= 1 (the optimistic row is already correct).
        if resolved == 0, case let .status(kind, _) = state.transcript[id: rowID]?.kind {
          state.transcript[id: rowID]?.kind = .status(kind: kind, text: "Already handled elsewhere")
        }
        return .none

      case let .submitClarify(token, answers):
        guard token == state.pendingInteractionToken else { return .none }
        return answerClarify(answers, into: &state)

      case let .skipClarify(token):
        guard token == state.pendingInteractionToken else { return .none }
        return answerClarify(nil, into: &state)

      case let .legacyRespondFailed(rowID, interaction, banner):
        // The optimistic echo row must stop claiming an answer the server never got.
        if case let .status(kind, _) = state.transcript[id: rowID]?.kind {
          state.transcript[id: rowID]?.kind = .status(kind: kind, text: "Failed to send")
        }
        state.errorBanner = banner
        // #204: the request is still open server-side, so bring its card back (fresh token)
        // rather than leave it to time out unanswerable. Never over a card that arrived
        // meanwhile, and never an approval once its turn ended (its row left
        // `legacyApprovalAnswersThisTurn`): turn end dismisses a standing approval card, and
        // one must not outlive its turn and lock the composer. A socket drop alone does not
        // end it. A re-answer the server had already received comes back `resolved: 0`
        // ("Already handled elsewhere").
        let approvalTurnEnded = if case .approval = interaction {
          state.legacyApprovalAnswersThisTurn.remove(rowID) == nil
        } else {
          false
        }
        if state.pendingInteraction == nil, !approvalTurnEnded {
          state.present(interaction)
        }
        return .none

      case let .respondToSecret(token, value):
        guard token == state.pendingInteractionToken else { return .none }
        return answerSecret(value, into: &state)

      case let .skipSecret(token):
        guard token == state.pendingInteractionToken else { return .none }
        return answerSecret(nil, into: &state)

      case let .copyRow(id):
        guard let text = state.transcript[id: id]?.copyText, !text.isEmpty else { return .none }
        return copyWithFeedback(text, token: Self.rowCopyToken(id), state: &state)

      case let .quoteText(text):
        return quote(text, into: &state)

      case let .quoteRow(id):
        guard let text = state.transcript[id: id]?.copyText, !text.isEmpty else { return .none }
        return quote(text, into: &state)

      case let .copyCode(text, token):
        guard !text.isEmpty else { return .none }
        return copyWithFeedback(text, token: token, state: &state)

      case let .copyFeedbackExpired(token):
        if state.recentlyCopiedToken == token { state.recentlyCopiedToken = nil }
        return .none

      // MARK: Branch a message into a new chat (#34)

      case let .branchFromMessage(id):
        // Only a COMPLETED final reply with actual text can seed a branch. The view hides
        // the button on other rows, but the reducer stays the authority — a streaming,
        // empty, non-message, or interim-commentary row is a silent no-op.
        guard case let .message(role, text, isComplete)? = state.transcript[id: id]?.kind,
              role == .assistant, isComplete,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              state.finalReplyRowIDs.contains(id)
        else { return .none }
        // Double-fire guard: one branch RPC at a time — a second tap is a no-op.
        guard !state.isBranching else { return .none }
        // Desktop parity: the running turn must be stopped before branching.
        if state.isSending {
          state.errorBanner = "Stop the current turn before branching."
          return .none
        }
        // Only a PERSISTED id with an actual DB ROW may parent a branch:
        // `parent_session_id` must match a REST list row id for the branch to nest — a
        // live-only handle would stamp a link no list row ever matches, and an
        // UNPERSISTED branch (`attachLiveSessionID != nil`) holds only the row-less
        // `session_key`; branching from it would dangle the grandchild's parent link
        // forever (the slot replacement tears the never-prompted middle branch down for
        // the server to reap, so its row never lands). A standing `branchSeed` is the
        // same hazard even once `attachLiveSessionID` has been nilled by an interrupted
        // reap-recovery replay — `storedSessionID` still points at the dead pre-reap
        // session for several seconds until the replay's fresh create lands. The view
        // disables the button via `canBranch`; a race still gets honest feedback, not a
        // silent no-op. Also requires a connected socket (review finding 2) — a
        // `.gatewayClosed` finalizes a mid-stream row as complete and clears `isSending`
        // the instant the socket drops, so without this the bar would look branchable
        // (from a possibly-truncated reply) while `.reconnecting`, and the RPC would
        // just fail against the dead socket instead of being blocked up front.
        guard let parentID = state.storedSessionID, state.attachLiveSessionID == nil,
              state.branchSeed == nil, state.status == .ready
        else {
          state.errorBanner = "This chat can’t be branched yet."
          return .none
        }
        if state.isSessionAuthority {
          // v0.22.3+ refuses the seeded `session.create` (closed key set) and has no
          // `session.activate`: a branch is the parent's `session.mutate {operation:"branch"}`,
          // copying its history through the tapped reply (Hermes Desktop parity).
          guard let liveID = state.liveSessionID,
                let tapped = state.transcript.index(id: id)
          else {
            state.errorBanner = "This chat can’t be branched yet."
            return .none
          }
          // Which same-text row, counted from the newest over EVERY later assistant message row
          // (commentary included), the same set `branchBoundaryRowID` matches in the snapshot.
          let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
          let later = state.transcript[(tapped + 1)...].filter {
            guard case let .message(role, other, _) = $0.kind, role == .assistant else { return false }
            return other.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
          }.count
          state.isBranching = true
          return mutateBranch(
            sessionID: liveID, replyText: text, occurrenceFromEnd: later, profile: state.profileName
          )
        }
        let seed = State.BranchSeed(text: text, parentSessionID: parentID)
        state.pendingBranchSeed = seed
        state.isBranching = true
        return branchSession(seed: seed, profile: state.profileName)

      case let .branchMutated(.success(childID)):
        state.isBranching = false
        return .send(.delegate(.branchCreated(.init(
          handle: SessionHandle(sessionID: childID, storedSessionID: childID), seed: nil
        ))))

      case let .branchMutated(.failure(error)):
        state.isBranching = false
        state.errorBanner = branchFailureBanner(error)
        return .none

      case let .branchResult(.success(handle)):
        state.isBranching = false
        // Hand the parent the full handle — the stored id is the branch's list/marker
        // identity, and the live id is what the replacement chat attaches to
        // (`session.activate`; the branch has no DB row until its first prompt, so it
        // cannot be opened via `session.resume` by stored id) — plus the stashed seed,
        // which the replacement chat carries so an orphan-reaped branch can be rebuilt.
        guard let seed = state.pendingBranchSeed else { return .none }
        state.pendingBranchSeed = nil
        return .send(.delegate(.branchCreated(.init(handle: handle, seed: seed))))

      case let .branchResult(.failure(error)):
        // Surface the failure — never a swallowed `try?` (project convention).
        state.isBranching = false
        state.pendingBranchSeed = nil
        state.errorBanner = "Couldn’t branch the chat: \(error.message)"
        return .none

      case let .branchReplayResult(.success(handle)):
        // The reaped branch was rebuilt from the client-held seed (#34): bind the FRESH
        // live session — still unpersisted (no DB row until its first prompt), so re-arm
        // the attach-by-live-id bookkeeping and KEEP the seed for a further reap — then
        // attach for the authoritative seeded history. `hasReplayedBranchSeed` stays set
        // until that attach lands (`applyActivate` resets it), bounding a pathological
        // replay → attach-fail → replay loop to one round before the bannered degrade.
        state.liveSessionID = handle.sessionID
        state.storedSessionID = handle.storedSessionID ?? state.storedSessionID
        state.attachLiveSessionID = handle.sessionID
        return attachLive(sessionID: handle.sessionID, profile: state.profileName)

      case let .branchReplayResult(.failure(error)):
        // A transport-shaped interruption (socket drop / deliberate teardown while the
        // seeded create was in flight) is no server verdict, and the client-held seed is
        // the ONLY copy of the branch — KEEP it and refund the replay budget so the
        // post-reconnect hydrate's not-found replays it again. Mirrors
        // `.sessionResult(.failure(.disconnected))`: status-only, no destructive side
        // effect, and never a `createSession` fired into a dead socket (it would fail
        // `.notConnected`, overwrite the banner, and the eventual `.ready` clears
        // banners anyway).
        if error.isDisconnected || error == .notConnected {
          state.hasReplayedBranchSeed = false
          state.status = .reconnecting
          // The companion `.gatewayClosed` owns the backoff redial — don't stack one.
          return .none
        }
        if error.isTimedOut {
          // A HALF-OPEN socket may never surface `.gatewayClosed` (see the hydrate
          // timeout arm) — schedule the redial ourselves so the chat isn't stranded in
          // `.reconnecting` with the seed parked forever; the fresh `.ready` re-runs
          // the recovery and replays the kept seed.
          state.hasReplayedBranchSeed = false
          state.status = .reconnecting
          guard !state.awaitingReauth else { return .none }
          state.hasRequestedSession = false
          return .merge(
            .cancel(id: CancelID.reconnect),
            connect(state.connection)
          )
        }
        // A genuine server rejection: the rebuild itself failed — degrade to a fresh
        // session so the chat still works, but NEVER silently: the on-screen seeded
        // message is not in the fresh session's context, and the user must know before
        // asking follow-ups about it.
        state.errorBanner = "Couldn’t restore the branch — starting a fresh chat."
        state.branchSeed = nil
        return createSession(profile: state.profileName)

      case .copySessionIDTapped:
        // No session yet (brand-new chat before `session.create` resolves) — nothing to
        // copy, and no toast to promise one.
        guard let sessionID = state.sessionKey else { return .none }
        state.copiedIDToastToken = (state.copiedIDToastToken ?? 0) + 1
        // Copy now; hide the confirmation after a beat. A second copy while the toast is
        // up restarts the dwell (cancelInFlight) so the latest copy owns the countdown.
        return .merge(
          .run { [pasteboard] _ in pasteboard.copy(sessionID) },
          .run { [clock] send in
            try await clock.sleep(for: Self.copiedFeedbackDuration)
            await send(.copiedIDToastExpired)
          }
          .cancellable(id: CancelID.copyIDToast, cancelInFlight: true)
        )

      case .copiedIDToastExpired:
        state.copiedIDToastToken = nil
        return .none

      // MARK: Voice input (#7)

      case .voiceButtonTapped:
        switch state.recording {
        case .idle:
          return startVoiceRecording(&state)
        case .recording:
          // Stop and hand the audio off to transcription.
          state.recording = .transcribing
          return .merge(
            .cancel(id: CancelID.voiceLevels),
            .cancel(id: CancelID.voiceTimer),
            .run { [audioRecorder] send in
              await send(.recordingStopped(try await audioRecorder.stopRecording()))
            } catch: { _, send in
              await send(.voiceInputFailed(message: "Couldn’t finish recording."))
            }
          )
        case .requestingPermission, .transcribing:
          return .none
        }

      case let .startLaunchAction(action):
        return runLaunchAction(action, &state)

      case let .composerFocusRequestHandled(token):
        if state.composerFocusRequest == token {
          state.composerFocusRequest = nil
        }
        return .none

      case let .recordingPermission(granted):
        guard granted else {
          state.recording = .idle
          state.errorBanner = "Microphone access is off. Enable it in Settings to use voice input."
          return autoSpeakIfReady(&state) // the mic released the session: a speak edge (#74)
        }
        return .run { [audioRecorder] send in
          try await audioRecorder.startRecording()
          await send(.recordingStarted)
        } catch: { _, send in
          await send(.voiceInputFailed(message: "Couldn’t start recording."))
        }

      case .recordingStarted:
        state.recording = .recording
        state.waveformLevels = []
        state.recordingSeconds = 0
        return .merge(
          .run { [audioRecorder] send in
            for await level in audioRecorder.levels() {
              await send(.recordingLevel(level))
            }
          }
          .cancellable(id: CancelID.voiceLevels, cancelInFlight: true),
          .run { [clock] send in
            while true {
              try await clock.sleep(for: .seconds(1))
              await send(.recordingTick)
            }
          }
          .cancellable(id: CancelID.voiceTimer, cancelInFlight: true)
        )

      case let .recordingLevel(level):
        state.waveformLevels.append(level)
        let maxBars = 48
        if state.waveformLevels.count > maxBars {
          state.waveformLevels.removeFirst(state.waveformLevels.count - maxBars)
        }
        return .none

      case .recordingTick:
        state.recordingSeconds += 1
        return .none

      case let .recordingStopped(audio):
        return .run { [rest, connection = state.connection] send in
          do {
            let text = try await rest.transcribe(connection, audio.dataURL, audio.mimeType)
            await send(.transcriptionSucceeded(text))
          } catch {
            let message = (error as? RESTError)?.message ?? "Couldn’t transcribe the audio."
            await send(.voiceInputFailed(message: message))
          }
        }

      case let .transcriptionSucceeded(text):
        state.recording = .idle
        state.waveformLevels = []
        state.recordingSeconds = 0
        let transcript = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !transcript.isEmpty {
          // Append to whatever's already typed, with a single separating space.
          if state.composerText.isEmpty {
            state.composerText = transcript
          } else {
            state.composerText += (state.composerText.hasSuffix(" ") ? "" : " ") + transcript
          }
        }
        // Read aloud (#74): the mic held the audio session, so a reply that completed while
        // it was busy waited — the mic going idle is a speak edge.
        return autoSpeakIfReady(&state)

      case let .voiceInputFailed(message):
        state.recording = .idle
        state.waveformLevels = []
        state.recordingSeconds = 0
        state.errorBanner = message
        return .merge(
          .cancel(id: CancelID.voiceLevels),
          .cancel(id: CancelID.voiceTimer),
          autoSpeakIfReady(&state)
        )

      case .recordingCancelled:
        state.recording = .idle
        state.waveformLevels = []
        state.recordingSeconds = 0
        return .merge(
          .cancel(id: CancelID.voiceLevels),
          .cancel(id: CancelID.voiceTimer),
          .run { [audioRecorder] _ in await audioRecorder.cancel() },
          autoSpeakIfReady(&state)
        )

      // MARK: Read replies aloud (#74)

      case .autoSpeakToggled:
        // A local `UserDefaults` write cannot fail — no banner, no revert. Turning it on
        // arms the anchor: only replies that complete from now on are read.
        state.autoSpeakReplies.toggle()
        preferences.saveAutoSpeakReplies(state.autoSpeakReplies)
        if state.autoSpeakReplies { arm(&state) }
        return .none

      case let .readAloudTapped(id):
        // One clip at a time, and never while the mic holds the audio session: such a tap is
        // a no-op (the action bar disables it). Only a COMPLETED final reply is readable —
        // interim commentary never is.
        guard state.ttsSupported, !state.ttsPlayback.isActive, !state.recording.isBusy,
              let ordinal = state.completedReplyOrdinal(of: id)
        else { return .none }
        // The row counts as read: bump the anchor past it (never lower it), so a later idle
        // edge does not read it again — while a NEWER pending reply stays pending.
        state.spokenAssistantCount = max(state.spokenAssistantCount, ordinal + 1)
        return speakRow(id, into: &state)

      case .stopReadAloud:
        // Cancelling the effect drops its trailing `.ttsFinished` — a Stop is not a speak edge.
        // It also consumes a reply that completed during the clip, so no later edge reads it.
        let stop = stopReadAloudPlayback(&state)
        arm(&state)
        return stop

      case .sceneBackgrounded:
        // No background audio: stop the clip (not a barge-in — no latch) and hold auto-speak
        // until `.foreground`. A reply completing LIVE meanwhile (grace socket) stays pending.
        state.isSceneBackgrounded = true
        return stopReadAloudPlayback(&state)

      case .ttsSpeaking:
        // `.preparing` → `.speaking`, keeping the row the state points at: a hydrate between
        // the request and the clip may have re-pointed it to the rebuilt row's id.
        guard case let .preparing(rowID) = state.ttsPlayback else { return .none }
        state.ttsPlayback = .speaking(rowID)
        return .none

      case .ttsFinished:
        state.ttsPlayback = .idle
        return autoSpeakIfReady(&state)

      case let .ttsFailed(failure):
        state.ttsPlayback = .idle
        switch failure {
        case let .rest(error) where error.isMissingEndpointVerdict:
          // This agent has no `POST /api/audio/speak` (404, or an older agent's GET-only
          // catch-all 405): hide both controls silently, like every capability gate.
          state.ttsSupported = false
        case let .rest(error):
          state.errorBanner = error.message // a 400 carries the server's detail verbatim
        case .playback(.stalled):
          state.errorBanner = "Playback stalled."
        case .playback(.failed):
          state.errorBanner = "Couldn’t play the audio."
        case .playback(.unsupportedFormat):
          state.errorBanner = "This agent’s voice format (Ogg) isn’t supported on this device."
        case .playback(.interrupted):
          // A call/Siri owns the audio session: no banner, and NOT a speak edge — a pending
          // reply could not activate the session now. `.foreground` reads it.
          return .none
        }
        // A playback-idle edge. The failed reply stays consumed (unlike the desktop's
        // `releaseUnplayedSpokenReply`), so this edge can never retry it in a loop.
        return autoSpeakIfReady(&state)

      // MARK: Attachments (#8)

      case .attachPhotosTapped:
        return pick(&state) { [attachmentPicker] in await attachmentPicker.pickPhotos() }

      case .attachCameraTapped:
        return pick(&state) { [attachmentPicker] in await attachmentPicker.capturePhoto() }

      case .attachFilesTapped:
        return pick(&state) { [attachmentPicker] in await attachmentPicker.pickFiles() }

      case .attachmentPickFinished:
        state.pendingPickCount = max(0, state.pendingPickCount - 1)
        return .none

      case let .attachmentAdded(attachment):
        // A pick that worked takes the stale banner down with it, exactly as a successful
        // paste does — a "Couldn’t add the selected item." left hanging over the chip the
        // *next* pick just staged reads as a verdict on that chip. `stagePicked` stages every
        // surviving item before reporting the shortfall, so a partial loss still ends with its
        // own banner up.
        state.errorBanner = nil
        state.attachments.append(attachment)
        return .none

      case .attachmentsPasting:
        state.pendingPasteCount += 1
        return .none

      case let .attachmentsPasted(batch):
        // **Pairing check, not a defensive clamp.** The paste load is the one attachment
        // source that runs outside TCA's effect lifecycle — the three pickers are `.run`
        // effects, which `ifLet` cancels when `AppFeature` nils the live-chat slot, but the
        // load lives in the view coordinator's own `Task` and delivers unconditionally
        // through the store `ChatView` captured. An ordinary `store.send` on an invalidated
        // child store is still forwarded to the root, where `.ifLet(\.liveChat)` applies it
        // to WHATEVER chat now occupies the slot — and the window is the whole load (seconds
        // for a Universal Clipboard item, up to `clipboardLoadTimeout` for a hung one), long
        // enough for an idle pop + open, a push tap for another session (#32), or a branch
        // creation to have replaced it. Without this guard the image silently appears in a
        // conversation it was never pasted into, and uploads there on Send.
        //
        // A zero count means this state never saw the paste's `attachmentsPasting` half, so
        // the batch is not ours: drop it. Sound because `attachmentsPasting` is sent
        // SYNCHRONOUSLY inside `paste(_:)` (it always lands on the state that owns the
        // paste), a replacement slot is a fresh `State` and therefore starts at `0`, and
        // hydrate mutates state in place rather than rebuilding it — nothing else anywhere
        // writes `pendingPasteCount`.
        guard state.pendingPasteCount > 0 else { return .none }
        // Released first and unconditionally from here on: every branch below is a terminal
        // outcome for this paste, and a `return` that skipped the decrement would lock the
        // composer for the rest of the session.
        state.pendingPasteCount -= 1
        // The view already refuses to claim **Paste** without the capability
        // (`ComposerInputTextView.acceptsPastedImages`), so this is the backstop for the
        // async window it can't cover: the providers load asynchronously, and an
        // `attachmentsUnsupportedDetected` can land between the paste and the finished items.
        // Drop them silently — no chip that could never upload, and that flip already
        // bannered its own explanation.
        guard !state.attachmentsUnsupported else { return .none }
        guard !batch.items.isEmpty else {
          // The view only hands over a paste it claimed, i.e. one the clipboard advertised as
          // an image, so an empty batch means every provider failed to load or re-encode. The
          // user asked for this and the menu promised it — a silent no-op is the one outcome
          // the composer must not have.
          state.errorBanner = "Couldn’t paste the image."
          return .none
        }
        // A paste that worked clears whatever failure was still on screen — including this
        // path's own previous banner, which would otherwise read as a verdict on the chip
        // that just appeared.
        state.errorBanner = nil
        for item in batch.items { state.attachments.append(item.attachment(id: uuid())) }
        // …but a paste that only *partly* worked says so, after staging, exactly as a partial
        // pick does (`.attachmentsDropped`). Silence here let a user send two chips believing
        // they had pasted three. Worded for the clipboard rather than reusing the picker's
        // "selected item" copy.
        if batch.droppedCount > 0 {
          state.errorBanner = batch.droppedCount == 1
            ? "Couldn’t paste 1 of the images."
            : "Couldn’t paste \(batch.droppedCount) of the images."
        }
        return .none

      case let .attachmentsDropped(count):
        // Something the user picked never became a chip. The sheet has already dismissed, so
        // without this the whole gesture is a silent no-op (see `PickedBatch.droppedCount`).
        state.errorBanner = count == 1
          ? "Couldn’t add the selected item."
          : "Couldn’t add \(count) of the selected items."
        return .none

      case let .removeAttachment(id):
        state.attachments.removeAll { $0.id == id }
        return .none

      case let .attachmentsSubmitted(displayText, images, rowID, fromQueue):
        // Upload + submit landed: echo the user row (with image thumbnails), clear composer +
        // attachments. isSending stays true — the turn streams (clears on completion).
        let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
        state.transcript.append(ChatRow(
          id: rowID,
          kind: .message(role: .user, text: displayText, isComplete: true),
          attachmentImages: images,
          timestamp: now
        ))
        maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
        if fromQueue {
          // A drained entry (#66): its bytes lived in `drainingEntry`, never the composer —
          // clearing the composer here would destroy whatever the user typed since.
          clearDrainingEntry(into: &state)
        } else {
          state.composerText = ""
          state.attachments = []
          restoreFirstSendLateEdits(&state)
        }
        return .none

      case let .attachmentUploadFailed(message):
        // Keep the composer text + attachments so the user can retry; just flag the failure.
        state.errorBanner = "Attachment failed: \(message)"
        state.isSending = false
        if state.drainingEntry != nil {
          // A drained entry's upload failed (#66): the failed bytes live in the entry, not
          // the composer — re-park it and leave the composer's own staged attachments alone.
          reparkDrainingEntry(into: &state)
        } else {
          for index in state.attachments.indices { state.attachments[index].uploadState = .failed(message) }
          restoreFirstSendLateEdits(&state)
        }
        // The attachment-submit path wrote the turn anchor; a failed upload never starts a
        // turn, so clear it — keeping every `setTurnAnchor` paired with a clear (mirrors
        // `.promptSubmitFailed`). Client-side turn end: also emit `runningChanged(false)` so
        // a DETACHED slot waiting on the turn is torn down (no server event will follow).
        return .merge(clearTurnAnchor(state), runningChanged(false, state))

      case .attachmentsUnsupportedDetected:
        // The agent is too old to accept uploads: hide the affordance for the session and
        // explain why, rather than leaving the user with a generic RPC error.
        state.attachmentsUnsupported = true
        state.isSending = false
        state.errorBanner = "This Hermes agent is too old to accept attachments. Update the agent to send files."
        if state.drainingEntry != nil {
          // A drained entry hit the capability wall (#66): re-park it (edit/delete stay
          // available from the panel) and leave the composer's staged attachments alone.
          reparkDrainingEntry(into: &state)
        } else {
          for index in state.attachments.indices { state.attachments[index].uploadState = .failed("Attachments not supported") }
          restoreFirstSendLateEdits(&state)
        }
        // Client-side turn end (the submit was aborted; no server event will follow): emit
        // `runningChanged(false)` so a DETACHED slot waiting on the turn is torn down
        // (mirrors `.promptSubmitFailed` / `.attachmentUploadFailed`).
        return runningChanged(false, state)

      case let .commandCatalogLoaded(catalog):
        state.commandCatalog = catalog
        return .none

      case .commandsUnsupportedDetected:
        // Attach pattern (#36): the agent predates `commands.catalog`. Silently hide the
        // whole slash affordance — nothing the user did failed, so no banner; plain sends
        // stay byte-identical to today.
        state.commandsUnsupported = true
        return .none

      case let .slashSuggestionTapped(suggestion):
        state.composerText = suggestion.insertionText
        return .none

      case let .slashCommandOutput(output):
        appendCommandOutput(output, into: &state)
        return finishSlashExec(refresh: true, into: &state)

      case let .slashCommandNotice(text):
        // Output row only — no lock/turn-state changes: the `prompt.submit` following a
        // `send` directive owns the turn lifecycle, so unlocking (or emitting
        // `runningChanged(false)`) here would blip the composer open and tear down a
        // detached slot mid-directive.
        appendCommandOutput(text, into: &state)
        return .none

      case .slashCommandHandedOff:
        // A `skill`/`send` directive's `prompt.submit` landed: the exec round-trip is over
        // and a REAL turn now owns `isSending` (it stays locked, driven by the turn's own
        // lifecycle). Only the mid-exec hydrate guard is released — nothing else changes.
        state.slashExecInFlight = false
        // A drained slash entry that handed off to a real turn is consumed (#66).
        clearDrainingEntry(into: &state)
        return .none

      case let .slashCommandPrefill(message, notice):
        // `/undo`: the server ALREADY rewound history on disk and answered
        // `{type:"prefill", message, notice}` — drop the undone message into the composer
        // for editing and render the notice (desktop parity: `slash.ts` sets the composer
        // draft). The rewound turns are removed from the transcript by the refresh below,
        // which is server-authoritative precisely because the rewind IS a history change.
        if let notice { appendCommandOutput(notice, into: &state) }
        // The prefilled draft is set straight into the composer (not through
        // `appendCommandOutput`), so strip ANSI here too (#36 follow-up).
        if !message.isEmpty { state.composerText = message.strippingANSI }
        return finishSlashExec(refresh: true, into: &state)

      case let .slashCommandFailed(message):
        state.errorBanner = "Command failed: \(message)"
        // A drained slash entry whose exec failed goes back to the panel, parked (#66) —
        // its echo row comes out with it, and the park keeps `finishSlashExec` from
        // immediately re-draining the same doomed command.
        reparkDrainingEntry(into: &state)
        // No refresh — a failure lands no history change (unlike output/prefill).
        return finishSlashExec(refresh: false, into: &state)

      case let .slashHistoryRefreshed(response):
        // Stale-refresh guard (#36): the refresh's `session.resume` was fired when the exec
        // finished, but its round-trip is async and the composer is UNLOCKED for that window
        // (`finishSlashExec` already cleared the lock). If a NEW turn (`prompt.submit`) or a
        // NEW slash exec started in the meantime, this response PREDATES it — applying it
        // would wholesale-replace the transcript, wiping the new turn's optimistic user/
        // streaming rows and resetting `isSending`, unlocking or erasing a genuinely-running
        // turn. Drop it; the new turn's own lifecycle (and any later real hydrate) is
        // authoritative. `isSending` catches both a fresh `prompt.submit` and a live
        // `message.start`; `slashExecInFlight`/`isTurnLive` are belt-and-suspenders.
        guard !state.isSending, !state.slashExecInFlight, !state.isTurnLive
        else { return .none }
        // The post-command refresh landed. It is the FULL server-authoritative hydrate,
        // not a runtime-only patch: slash commands MUTATE server history — `/undo` rewinds
        // it (`db.rewind_to_message`), `/compress`//`/compact` rewrite it, `/retry`
        // truncates it — and a runtime-only refresh left those rows on screen indefinitely
        // (re-persisted into the snapshot cache, so even a cold relaunch repainted them,
        // and re-sending a `/undo` prefill produced a visually duplicated turn). It costs
        // nothing extra on the wire: `session.resume` already returns the whole cooked
        // history; the old path decoded it and threw it away.
        //
        // Carry ONLY the JUST-produced ephemeral `commandOutput` row (the current command's
        // own output/notice — never in server history) across the wholesale replace, so this
        // command's feedback survives the refresh that removes the rows it acted on. Each
        // refresh-triggering command appends exactly one such row immediately before firing
        // the refresh, so it's the LAST `commandOutput` row. Older ones from EARLIER execs
        // are dropped here (like any real hydrate drops them): re-appending them all after
        // the whole server transcript put them out of chronological order once more than one
        // exec had run. Normal hydrates are untouched — they still drop every such row.
        let ephemeral = state.transcript.filter { $0.kind.discriminator == "commandOutput" }.suffix(1)
        let effect = applyActivate(response, into: &state)
        for row in ephemeral where state.transcript[id: row.id] == nil { state.transcript.append(row) }
        // Title isn't part of `applyActivate`'s runtime info — apply it so `/title x`
        // updates the open chat's nav title immediately.
        if let title = response.info?.title?.nonEmpty { state.title = title }
        // Re-pin the bottom window after the re-append (the count changed).
        state.windowStart = State.bottomWindowStart(count: state.transcript.count)
        return effect

      case let .toolTapped(id):
        guard let row = state.transcript[id: id], case .tool = row.kind else { return .none }
        state.presentedTool = row
        return .none

      case .toolDetailDismissed:
        state.presentedTool = nil
        return .none

      case .modelChipTapped:
        // The child loads `model.options` itself on its `.task` (#130). A second tap (a
        // double-tap, or one landing while the sheet animates in) must not reset the open picker.
        guard state.modelPicker == nil else { return .none }
        if let sessionID = state.liveSessionID {
          state.modelPicker = ModelPickerFeature.State(sessionID: sessionID, profile: state.profileName)
          return .none
        }
        // A new chat before its first send has no session (r11): the sheet loads
        // `model.options` session-less, and a pick is held as the pending pick.
        guard state.needsFirstCreate, !state.isCreatingPickerSession else { return .none }
        state.modelPicker = ModelPickerFeature.State(sessionID: nil, profile: state.profileName)
        return .none

      case .modelPicker(.presented(.delegate(.sessionRequired))):
        // The agent won't serve `model.options` without a session (r11): this chip tap is the
        // one pre-send path that creates the session early. Result → `.pickerSessionCreated`.
        guard state.liveSessionID == nil, state.needsFirstCreate, !state.isCreatingPickerSession
        else { return .none }
        state.isCreatingPickerSession = true
        let profile = state.profileName
        return .run { [gateway] send in
          await send(.pickerSessionCreated(createSessionRPC(fields: [:], profile: profile, gateway: gateway)))
        }

      case let .modelPicker(.presented(.modelOptionsResponse(.success(options)))):
        // Before the first send (r11) no `session.info` has named the model, so the chip reads
        // "Model"; the session-less load reports the profile's current one — show that. A
        // pick (pending or confirmed) or a server-reported model is never overwritten.
        if state.liveSessionID == nil, state.model == nil, state.pendingModelPick == nil,
          let current = options.currentModel?.nonEmpty {
          state.model = current
        }
        return .none

      case let .modelPicker(.presented(.delegate(.modelSelected(model, providerSlug)))):
        return selectModel(model, providerSlug: providerSlug, state: &state)

      case let .modelPicker(.presented(.delegate(.reasoningSelected(effort)))):
        return selectReasoning(effort, state: &state)

      case .modelPicker:
        return .none

      case let .approvalModeSelected(mode):
        guard (state.desktopContract ?? 0) >= 3, state.status == .ready,
          let previous = state.approvalMode, !state.approvalModePending,
          previous != mode else { return .none }
        state.approvalModeRollback = previous
        state.approvalMode = mode
        state.approvalModePending = true
        state.errorBanner = nil
        return .merge(.cancel(id: CancelID.approvalModeRead),
                      setApprovalMode(mode, profile: state.profileName))

      case let .approvalModeResponse(result):
        guard state.approvalModePending else { return .none }
        state.approvalModePending = false
        switch result {
        case let .success(mode): state.approvalMode = mode
        case let .failure(error):
          state.approvalMode = state.approvalModeRollback
          state.errorBanner = "Approval mode failed: \(error.message)"
        }
        state.approvalModeRollback = nil
        // Broadcasts during a write are unscoped; confirm our profile after a rejection.
        if case .failure = result { return readApprovalMode(state) }
        return .none

      case let .approvalModeReadResponse(profile, result):
        guard profile == state.profileName, !state.approvalModePending,
          (state.desktopContract ?? 0) >= 3 else { return .none }
        switch result {
        case let .success(mode): state.approvalMode = mode
        case let .failure(error):
          state.errorBanner = "Approval mode unavailable: \(error.message)"
        }
        return .none

      case let .configSetFailed(key, value, previousValue, previousProvider, error):
        // Roll the optimistic picker write back so the chip stops lying (the next authoritative
        // `session.info` wins again anyway), then surface the failure — never swallowed.
        switch key {
        case "model":
          state.model = previousValue
          state.modelPicker?.rollBackModelPick(to: previousProvider)
        case "reasoning": state.reasoningEffort = previousValue
        default: break
        }
        state.pendingConfigRollback.removeValue(forKey: key)
        // ONLY the 4002 verdict is a capability statement; a transport failure or any other
        // server error (e.g. a mid-turn 4009) says nothing about the agent's ladder (#62 logic).
        let message: String
        if key == "reasoning", error.isUnknownReasoningValue {
          state.extendedReasoningSupported = false
          message = "This agent doesn’t support \"\(value)\" reasoning."
        } else {
          message = "Couldn’t change \(key): \(error.message)"
        }
        state.errorBanner = message
        // The banner sits behind the still-presented sheet, so the picker carries the same
        // text inline — otherwise the pick just silently snaps back.
        state.modelPicker?.applyError = message
        // Deliberately no `isSending`/`activity` change: a config change is not a turn. The
        // sheet stays open, the row deselects under the inline error (desktop parity).
        // EXCEPT a first send's pending-pick write (r11): the send stops here — composer and
        // the created session kept for the retry, nothing submitted.
        return stopFirstSendAfterPickFailure(&state)

      case let .sessionFencesLearned(fences):
        adoptFences(fences, into: &state)
        return .none

      case let .modelSwitchNeedsConfirmation(model, provider, token, message, previousValue, previousProvider):
        state.model = previousValue
        state.modelPicker?.rollBackModelPick(to: previousProvider)
        state.pendingConfigRollback.removeValue(forKey: "model")
        state.pendingModelConfirmation = .init(model: model, provider: provider, token: token)
        let text = "\(message) Tap \(model) again to switch anyway."
        state.errorBanner = text
        state.modelPicker?.applyError = text
        // A first send's pending model needs the explicit re-pick too (r11): stop, keep the draft.
        return stopFirstSendAfterPickFailure(&state)

      case let .fileReferenceTapped(path):
        // One sheet at a time: a second tap (a double-tap, or a tap landing while the sheet
        // is animating in) must not replace the preview under the user.
        guard state.filePreview == nil else { return .none }
        // The fs routes resolve STORED ids only (a live-only handle 404s), scoped to the chat's
        // profile per the multi-profile rule; nil omits either parameter. Whether the stored id
        // has a DB row yet (a seeded branch's does on current agents, a fresh draft's does not)
        // is not knowable here — the child sends it and retries once without it on the
        // server's "Session not found".
        state.filePreview = FilePreviewFeature.State(
          path: path, sessionID: state.storedSessionID,
          profile: state.profileName, connection: state.connection
        )
        return .none

      case .filePreview(.dismiss):
        // `.ifLet` nils the child and cancels its in-flight read/download after this runs;
        // the one thing it can't reach is the finished temp file on disk. The child keeps it
        // in `downloadedURL` (not `share`, which `.shareDismissed` already reset) so a second
        // Share was instant — the preview going away is when it's removed. Fire-and-forget:
        // there is no state to update and nothing to surface if the OS already swept `tmp`.
        guard let url = state.filePreview?.downloadedURL else { return .none }
        return .run { [filePreviewClient] _ in await filePreviewClient.removeTemp(url) }

      case .filePreview:
        return .none

      case .renameButtonTapped:
        // Pre-fill the alert with the current title.
        state.renameDraft = state.title ?? ""
        return .none

      case .confirmRename:
        guard let sessionID = state.liveSessionID, let draft = state.renameDraft else {
          state.renameDraft = nil
          return .none
        }
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // The gateway `session.title` method rejects an empty title (server error 4021),
        // so an empty/whitespace draft is a no-op: just close the alert, don't round-trip.
        guard !trimmed.isEmpty else {
          state.renameDraft = nil
          return .none
        }
        let previousTitle = state.title
        // Optimistic: update the header immediately; roll back on RPC failure.
        state.title = trimmed
        state.renameDraft = nil
        state.errorBanner = nil
        let heal = state.healTarget
        return .run { [gateway] send in
          func rename(_ targetID: String) async throws {
            _ = try await gateway.send("session.title", GatewayParams.session(
              "session.title", sessionID: targetID, profile: heal.profile,
              ["title": .string(trimmed)]
            ))
          }
          do {
            // Stale live id after foreground: self-heal once, then replay the rename (#17).
            try await withSessionHeal(
              rename, sessionID: sessionID, heal: heal, gateway: gateway, send: send
            )
          } catch {
            await send(.renameFailed(previousTitle: previousTitle))
          }
        }

      case let .renameFailed(previousTitle):
        state.title = previousTitle
        state.errorBanner = "Couldn’t rename the session."
        return .none

      case .cancelRename:
        state.renameDraft = nil
        return .none

      // MARK: Archive / Delete (⋯ menu)

      case .archiveButtonTapped:
        guard state.canArchiveOrDelete, !state.isRemovingSession else { return .none }
        state.confirmationDialog = ConfirmationDialogState {
          TextState("Archive session?")
        } actions: {
          ButtonState(role: .destructive, action: .confirmArchive) { TextState("Archive") }
          ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
          TextState("This hides the session from the list. You can restore it from the server.")
        }
        return .none

      case .deleteButtonTapped:
        guard state.deleteSupported, state.canArchiveOrDelete, !state.isRemovingSession
        else { return .none }
        state.confirmationDialog = ConfirmationDialogState {
          TextState("Delete session?")
        } actions: {
          ButtonState(role: .destructive, action: .confirmDelete) { TextState("Delete") }
          ButtonState(role: .cancel) { TextState("Cancel") }
        } message: {
          TextState("This permanently deletes the session and its history.")
        }
        return .none

      case .confirmationDialog(.presented(.confirmArchive)):
        // Re-checked: the session state can change while the dialog is up.
        guard state.canArchiveOrDelete, !state.isRemovingSession,
          state.storedSessionID != nil, let id = state.chatID
        else { return .none }
        state.removingSessionID = id
        state.errorBanner = nil
        // The chat's OWN profile, not the list's: the slot survives a sidebar profile
        // switch, and the list's scope would mutate another profile's `state.db`.
        return .send(.delegate(.removeSession(.init(
          kind: .archive, id: id, connection: state.connection, profileName: state.profileName
        ))))

      case .confirmationDialog(.presented(.confirmDelete)):
        guard state.deleteSupported, state.canArchiveOrDelete, !state.isRemovingSession,
          state.storedSessionID != nil, let id = state.chatID
        else { return .none }
        state.removingSessionID = id
        state.errorBanner = nil
        return .send(.delegate(.removeSession(.init(
          kind: .delete, id: id, connection: state.connection, profileName: state.profileName
        ))))

      case .confirmationDialog:
        return .none

      case let .archiveFailed(_, error):
        // The chat stays open; the user can retry. Same copy as the list.
        state.removingSessionID = nil
        state.errorBanner = error.sessionMutationBanner("Couldn’t archive the session.")
        return .none

      case let .deleteFailed(_, error):
        state.removingSessionID = nil
        // Missing-endpoint verdict: flip the capability off SILENTLY (no banner), as the
        // list's own delete does. The parent has already flipped the list's flag.
        if error.isMissingEndpointVerdict {
          state.deleteSupported = false
          return .none
        }
        state.errorBanner = error.sessionMutationBanner("Couldn’t delete the session.")
        return .none
      }
    }
    // Keep-awake (#74): report every `wantsScreenAwake` edge to the system idle timer, in
    // reduction order (`setDisabled` is synchronous — see `IdleTimerClient`). Attached to the
    // `Reduce` (not the `BindingReducer`): no binding writes any of the predicate's inputs.
    .onChange(of: \.wantsScreenAwake) { _, wantsAwake in
      Reduce { _, _ in
        idleTimer.setDisabled(wantsAwake)
        return .none
      }
    }
    .ifLet(\.$modelPicker, action: \.modelPicker) {
      ModelPickerFeature()
    }
    .ifLet(\.$filePreview, action: \.filePreview) {
      FilePreviewFeature()
    }
    .ifLet(\.$confirmationDialog, action: \.confirmationDialog)
  }

  // MARK: - Event fold

  private func reduce(event: GatewayEvent, into state: inout State) -> Effect<Action> {
    switch event {
    case .ready:
      state.status = .ready
      state.reconnectAttempt = 0
      // The socket is (re)connected — clear any stale connection banner (e.g. a "Connection
      // lost." left over from a lock/unlock drop) so it doesn't linger after we reconnect.
      // A new socket also re-advertises, so the previous one's advertisement failure goes
      // too (this connection's own failure, if any, is yielded after this `.ready`).
      state.errorBanner = nil
      state.serverRequestsUnavailable = nil
      guard !state.hasRequestedSession else { return .none }
      state.hasRequestedSession = true
      // An unpersisted branch (#34) attaches to its already-live session by LIVE id —
      // it has no DB row until its first prompt, so `session.resume` would 4007.
      if let live = state.attachLiveSessionID {
        state.hydrateRetriedAfterTimeout = false
        return attachLive(sessionID: live, profile: state.profileName)
      }
      // A stored id → re-hydrate server-authoritatively via the unified `hydrate` path. No
      // stored id → a new chat, whose `session.create` waits for the first send (below).
      if let stored = state.storedSessionID {
        state.hydrateRetriedAfterTimeout = false // fresh hydrate: the retry budget resets
        // Lossless reconnect (#98): a slot holding a watermark for its live session first
        // reads the gap from the server's replay ring, folds it, THEN hydrates
        // (`applyEventReplayResult`). This `.ready` is already past the advertisement gate, and
        // the new socket is not attached to the session until the resume, so no live
        // session frame can race the fold. No cursor (first connect, an agent without the
        // ring), a `-32601` latch, or a session-authority host → today's plain hydrate.
        if state.replaySupported, !state.isSessionAuthority,
           let cursor = state.replayCursor, cursor.sessionID == state.liveSessionID {
          state.isReplayReadPending = true
          return replayEventGap(cursor: cursor, profile: state.profileName)
        }
        return hydrate(sessionID: stored, profile: state.profileName)
      }
      // A standing branch seed with no stored id (an interrupted replay on a branch
      // whose create returned no session_key) recovers the branch here — never a
      // silent bare create under the still-painted seed; a spent replay budget
      // degrades honestly (banner + seed drop) instead.
      if let seed = state.branchSeed {
        if !state.hasReplayedBranchSeed {
          state.hasReplayedBranchSeed = true
          return replayBranchSeed(seed, profile: state.profileName)
        }
        // A spent seed still creates NOW: the slot was opened for the branch (not a new
        // chat — `isUnpromptedNewChat` is false, so it could never create on a first send)
        // and the banner promises the fresh chat.
        state.errorBanner = "Couldn’t restore the branch — starting a fresh chat."
        state.branchSeed = nil
        return createSession(profile: state.profileName)
      }
      // A new plain chat opens with NO server session (r11): `session.create` runs on the
      // first send (`needsFirstCreate`), so an untouched chat never becomes a session on the
      // agent. The only open-time RPC is the session-less slash catalog (when not ruled out);
      // an agent that refuses it leaves the panel empty until the first send's own fetch.
      if state.liveSessionID == nil, state.isUnpromptedNewChat {
        return commandCatalogEffect(state, sessionID: nil)
      }
      // Anything else with no stored id (an old agent's id-less handle reconnecting) keeps
      // today's fresh create.
      return createSession(profile: state.profileName)

    case .messageStart:
      // Defer creating the assistant row until the first delta — a tool-only turn emits
      // message.start with no text, and an eager empty row renders as a blank bubble.
      state.streamingRowID = nil
      state.errorBanner = nil
      state.isSending = true
      // The drained entry's turn started (#66) — the submit demonstrably reached the
      // server, so the entry is consumed (its echo row is now the turn's real user row).
      clearDrainingEntry(into: &state)
      // A held drain whose turn-in-front has ended: this start is its own turn.
      if state.heldDrain?.sawTurnEnd == true { state.heldDrain = nil }
      // A turn started, so the first prompt landed — the server has persisted the DB row
      // for an unpersisted branch (#34); from here the standard `session.resume` by
      // stored id serves every subsequent hydrate, the client-held seed is durable
      // server-side (drop it), and the replay budget resets.
      state.attachLiveSessionID = nil
      state.branchSeed = nil
      state.hasReplayedBranchSeed = false
      // Same fact for a session minted by a `session.create` handshake (#132): its row exists now.
      state.awaitsFirstPersist = false
      // Defensive: a second message.start without an intervening message.complete would
      // otherwise leave the prior turn's open reasoning burst live forever. Freeze it first
      // (idempotent) — this also resets `turnSeconds = 0` and the label/status for the new
      // turn. No row is created eagerly: reasoning rows appear per burst as text arrives;
      // the turn's live indicator is turn-level state (`isTurnLive` + `turnSeconds`). Start
      // the live elapsed timer (mirrors the voice-recording tick).
      freezeTurn(into: &state)
      state.isTurnLive = true
      state.sealedSegments = []
      state.steerSealedTexts = []
      // Read aloud (#74): a turn that starts without a user row of ours (another client's
      // prompt on a shared session) re-opens the newest turn, whose final reply then stops
      // counting until it finishes. Keep the anchor on the new scale, so the turn's eventual
      // reply is pending exactly as a fresh turn's would be.
      state.spokenAssistantCount = min(state.spokenAssistantCount, state.completedReplyCount)
      // Reaffirm the turn-start anchor at the authoritative turn start (the submit anchor is
      // optimistic; `message.start` is the agent's first beat). A hydrate mid-turn reconciles
      // the live elapsed timer against this instant. Tell the list this session is now
      // working so its row glow lights up immediately (server-confirmed).
      // A replay fold (#98) leaves the timer to its trailing hydrate (`reconcileTurnTimer`):
      // only the authoritative `running` may start it.
      let timer: Effect<Action> = state.isFoldingReplay ? .none : startTurnTimer()
      return .merge(setTurnAnchor(state), timer, runningChanged(true, state))

    case let .messageDelta(text):
      // Text ends the open reasoning burst (the next reasoning starts a new row) and
      // supersedes the spinner label.
      closeReasoningBurst(into: &state)
      state.turnActivityLabel = nil
      appendToStreamingMessage(text, into: &state)
      return .none

    case let .messageComplete(text, usage, responseReused):
      if let u = usage { state.usage = u }
      // After an accepted steer the final repeats the output sealed above the bubble.
      let text = takeTextAfterSteerSeal(text, into: &state)
      // The final text lands on the CURRENT streaming segment only — a segment sealed by
      // `message.interim` is no longer `streamingRowID`, so it is never overwritten.
      if let id = state.streamingRowID {
        if case let .message(_, streamed, _) = state.transcript[id: id]?.kind {
          // Keep the streamed text when the final is blank (bot mode sends "" once it drops a
          // silence marker — the streamed text stands) or is a reused final already on screen
          // this turn, in the streaming row or a sealed segment (desktop parity).
          let kept = text.trimmedNonEmpty == nil
            || (responseReused && Self.isFinalAlreadyShown(text, responseReused: true, in: state.transcript))
          state.transcript[id: id]?.kind = .message(
            role: .assistant, text: kept ? streamed : text, isComplete: true
          )
          state.transcript[id: id]?.timestamp = now
        }
      } else if !text.isEmpty, !state.isFoldingReplay,
                !Self.isFinalAlreadyShown(text, responseReused: responseReused, in: state.transcript) {
        // No deltas arrived (non-streamed reply) — materialise the row now. Not in a replay
        // fold (#98): a drop already finalized the pre-drop partial, so a second row would
        // show the reply twice until the hydrate rebuilds it from history. Not when the
        // final repeats a segment this turn already sealed (`response_reused`, or the same
        // text as the turn's last assistant row): that sealed row IS the final reply.
        state.transcript.append(ChatRow(
          id: uuid(), kind: .message(role: .assistant, text: text, isComplete: true), timestamp: now
        ))
      }
      // else: empty tool-only turn → no row at all.
      state.streamingRowID = nil
      clearLiveRowTracking(into: &state)
      // Close every open reasoning burst and reset the turn-level timer/label/status.
      freezeTurn(into: &state)
      state.isSending = false
      // A turn can never legitimately COMPLETE with an approval still queued (the server
      // blocks on the queue), so a standing approval card here is stale — most visibly a
      // push-tap-recovered card (#30 workaround) whose approval was answered on another
      // client, letting the turn run to completion. Drop it, every queued server request
      // (one answered by another client's response frame gets no `request.cancel`) and the
      // armed hint, so the finished chat isn't stuck behind a phantom card.
      clearStalePrompts(into: &state)
      // A stale draining entry here means the start event was lost/reordered — the turn
      // demonstrably ran, so the entry is consumed either way (never re-queued).
      clearDrainingEntry(into: &state)
      // The turn a held drain waited behind ended: the server runs it next.
      state.heldDrain?.sawTurnEnd = true
      // Turn ended — drop the anchor so a later hydrate doesn't resurrect a phantom timer,
      // and tell the list to clear this session's working glow immediately. This is also
      // the primary DRAIN edge (#66): the queue's head fires as the next turn. (The drain's
      // own `setTurnAnchor` can race `clearTurnAnchor` across the merged effects, but
      // `message.start` reaffirms the anchor moments later, so the race is harmless.)
      // A LIVE completion is also the primary read-aloud edge (#74); inert inside a #98
      // replay fold — a replayed completion is a past turn boundary, never read.
      let speak = autoSpeakIfReady(&state)
      return .merge(
        .cancel(id: CancelID.turnTimer), clearTurnAnchor(state), runningChanged(false, state),
        drainQueueIfReady(into: &state), speak
      )

    case let .reasoningDelta(text):
      appendReasoning(text, into: &state)
      return .none

    case let .spinnerFrame(text):
      // The agent's kawaii spinner / provider-wait line — NOT reasoning (desktop keeps it
      // out of the transcript too). Each frame is a rewrite: replace, never append.
      state.turnActivityLabel = text.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
      return .none

    case let .messageInterim(text, alreadyStreamed, turnID, segment):
      sealInterimSegment(
        text, alreadyStreamed: alreadyStreamed, turnID: turnID, segment: segment, into: &state
      )
      return .none

    case let .reasoningAvailable(text):
      // The whole (≤ 500-char) reasoning of a model response the server did NOT stream as
      // `reasoning.delta`. Scoped to the burst: if the open burst already carries this text
      // it is a re-send — skip it; otherwise it lands like a delta (open burst or new row).
      let incoming = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if let burst = openBurst(in: state), !incoming.isEmpty, burst.text.contains(incoming) {
        return .none
      }
      appendReasoning(text, into: &state)
      return .none

    case let .statusUpdate(_, text):
      // Turn-level, not row data: the latest context-size / compaction line.
      state.turnStatus = text.nonEmpty
      return .none

    case let .toolStart(toolID, name, title, argsText, args):
      closeReasoningBurst(into: &state)
      state.turnActivityLabel = nil
      let id = uuid()
      let detail = ToolDetail(argsText: argsText, args: args?.nonNull)
      state.transcript.append(ChatRow(id: id, kind: .tool(
        name: name, title: title?.nonEmpty ?? name, state: .running,
        detail: detail.isEmpty ? nil : detail
      ), timestamp: now))
      if let toolID { state.toolRowIDs[toolID] = id }
      return .none

    case let .toolComplete(toolID, name, title, args, resultText, inlineDiff, durationS, result):
      let detail = ToolDetail(
        args: args?.nonNull, result: result?.nonNull,
        resultText: resultText?.nonEmpty, inlineDiff: inlineDiff?.nonEmpty
      )
      if let toolID, let id = state.toolRowIDs[toolID],
         case let .tool(existing) = state.transcript[id: id]?.kind {
        // Merge: keep the start-time args_text, and the start-time structured args when the
        // completion omits them; fill in result/diff.
        let merged = ToolDetail(
          argsText: existing.detail?.argsText,
          args: detail.args ?? existing.detail?.args,
          result: detail.result, resultText: detail.resultText, inlineDiff: detail.inlineDiff
        )
        state.transcript[id: id]?.kind = .tool(
          name: name ?? existing.name,
          title: title?.nonEmpty ?? existing.title,
          state: .complete,
          detail: merged.isEmpty ? nil : merged,
          durationS: durationS
        )
        state.transcript[id: id]?.timestamp = now
        // A detail sheet open on this call shows its completion, not the running snapshot.
        if state.presentedTool?.id == id { state.presentedTool = state.transcript[id: id] }
      } else {
        // tool.complete with no prior start — create the row directly (it ends the open
        // reasoning burst like any appended tool row).
        closeReasoningBurst(into: &state)
        let resolvedName = name ?? ""
        state.transcript.append(ChatRow(id: uuid(), kind: .tool(
          name: resolvedName,
          title: title?.nonEmpty ?? resolvedName,
          state: .complete,
          detail: detail.isEmpty ? nil : detail,
          durationS: durationS
        ), timestamp: now))
      }
      return .none

    case let .serverRequestFailed(message):
      // Advertisement/decline/automatic-denial failures do not end the agent turn.
      state.errorBanner = message
      return .none

    case let .serverRequestsUnavailable(message):
      // Surfaced like any RPC failure, and kept standing for this connection so the
      // hydrate's stale-banner clear (which lands right after) restores it. No turn ends.
      state.serverRequestsUnavailable = message
      state.errorBanner = message
      return .none

    case let .error(message):
      let repliesBefore = state.completedReplyCount
      state.errorBanner = message
      state.isSending = false
      clearLiveRowTracking(into: &state)
      freezeTurn(into: &state)
      // An errored turn is never read aloud (#74), but ending it makes its last sealed
      // segment a counted final reply — consume that one.
      consumeRepliesFinishedSince(repliesBefore, into: &state)
      // Same staleness rule as `message.complete`: an errored turn is over, so any
      // standing approval card (real or recovered), the server request queue and the
      // recovery hint are moot.
      clearStalePrompts(into: &state)
      // The errored turn consumed any draining entry (#66) — it ran; never re-queue it.
      clearDrainingEntry(into: &state)
      // The server's post-turn follow-ups run after an error too: a held drain runs next.
      state.heldDrain?.sawTurnEnd = true
      // An error PARKS the queue rather than draining it (#66): auto-firing the next entry
      // into whatever just failed could burn the whole queue against a broken server. The
      // one exception is a Send-now that interrupted this turn — its terminal lands here on
      // some agents — where the user explicitly asked for the next entry.
      let drain: Effect<Action>
      if state.sendNowArmed {
        drain = drainQueueIfReady(into: &state)
      } else {
        // A replayed past error (#98) does not park: the hydrate's idle edge decides.
        if !state.queuedPrompts.isEmpty, !state.isFoldingReplay { state.isQueueParked = true }
        drain = .none
      }
      // Turn ended in error — drop the anchor (prevents a phantom timer on the next hydrate)
      // and clear the list's working glow for this session immediately.
      return .merge(.cancel(id: CancelID.turnTimer), clearTurnAnchor(state), runningChanged(false, state), drain)

    case .authExpired:
      // The gated session is fully dead (ws-ticket 401). Pause reconnect — do NOT back off —
      // and bubble up so the app raises the re-auth modal. The trailing `.gatewayClosed`
      // (the finished stream) is suppressed via `awaitingReauth`.
      state.awaitingReauth = true
      state.status = .reconnecting
      finalizeInFlight(into: &state)
      return .merge(
        .cancel(id: CancelID.reconnect),
        .cancel(id: CancelID.turnTimer),
        .send(.delegate(.sessionExpired))
      )

    case let .serverRequest(request):
      // A real approval moots the push-tap recovery hint, as the legacy event does.
      if case .approval = request.kind { state.expectsPendingApproval = false }
      if state.serverRequests[id: request.id] != nil {
        // Re-delivered (a replay): refresh in place — no token bump, the card keeps its state.
        state.serverRequests[id: request.id] = request
        state.refreshPresented(request)
      } else {
        state.serverRequests.append(request)
        // A new head is raised; anything else waits behind the presented card.
        if state.serverRequests.count == 1 {
          state.presentNextServerRequest()
        }
      }
      return .none

    case let .requestCancel(cancel):
      guard let entry = state.serverRequests[id: cancel.id] else { return .none }
      if state.presentedServerRequest?.id == cancel.id, cancel.reason == "timeout" {
        state.transcript.append(ChatRow(id: uuid(), kind: .status(kind: entry.kind.statusKind, text: "Timed out")))
      }
      removeServerRequest(id: cancel.id, into: &state)
      // A card raised on an idle turn (a stopped snapshot's open request) was holding the
      // #66 queue back; its leaving is an idle edge.
      return drainQueueIfReady(into: &state)

    case let .approvalRequest(request):
      // Nice-to-have skipped: the turn timer keeps running while a blocking card is the
      // focus rather than pausing — simpler reducer, and wall-clock still reflects the turn.
      // The real event overwrites any push-tap-synthesized card unconditionally and clears
      // the recovery hint so a later hydrate can't re-synthesize (#30 workaround).
      state.present(.approval(request))
      state.expectsPendingApproval = false
      return .none

    case let .clarifyRequest(request):
      state.present(.clarify(request))
      return .none

    case let .sudoRequest(prompt):
      state.present(.secret(.sudo, prompt))
      return .none

    case let .secretRequest(prompt):
      state.present(.secret(.secret, prompt))
      return .none

    case let .sessionInfo(info):
      // Update the model/reasoning chip; later session.info events can be partial, so
      // only overwrite fields that are present.
      // A pick still pending for the first send (r11) keeps the chip: the server's value
      // only becomes that pick's rollback target (`confirmConfigKeys` leaves it alone).
      if let model = info.model?.nonEmpty {
        if state.pendingModelPick != nil {
          state.pendingConfigRollback.updateValue(model, forKey: "model")
        } else {
          state.model = model
        }
      }
      if let effort = info.reasoningEffort?.nonEmpty {
        if state.pendingReasoningPick != nil {
          state.pendingConfigRollback.updateValue(effort, forKey: "reasoning")
        } else {
          state.reasoningEffort = effort
        }
      }
      if let u = info.usage { state.usage = u }
      if let contract = info.desktopContract { state.desktopContract = contract }
      if let fences = SessionFences(revision: info.revision, generation: info.executionGeneration) {
        adoptFences(fences, into: &state)
      }
      confirmConfigKeys(info, into: &state)
      // The server broadcasts the writer's profile value to every session. Never paint
      // it directly, even as rollback state: ask for THIS slot's profile instead.
      // Even an equal hint supersedes an older in-flight read.
      if info.approvalMode.flatMap(ApprovalMode.init(rawValue:)) != nil {
        return readApprovalMode(state)
      }
      if state.approvalMode == nil { return readApprovalMode(state) }
      return .none

    case let .reviewSummary(text):
      // Live-only self-improvement review summary (#47): render as a bubble-less system
      // line, verbatim (the 💾 prefix arrives on the wire). Ephemeral by design — the
      // event never lands in session history, so the next hydrate replaces it wholesale.
      guard Self.hasRenderableReviewText(text) else { return .none }
      state.transcript.append(
        ChatRow(id: uuid(), kind: .status(kind: ChatRow.Kind.reviewStatusKind, text: text))
      )
      return .none

    case .connectionFailed:
      // Diagnostics only (the connect loop already logged it); the finished stream's
      // `.gatewayClosed` drives the reconnect.
      return .none

    case .unknown:
      return .none
    }
  }

  /// The feedback token for a whole-row copy (#34). Public so the view's action bar can
  /// derive the same token to drive its checkmark-swap without duplicating the format.
  public static func rowCopyToken(_ id: ChatRow.ID) -> String { "row:\(id.uuidString)" }

  /// Shared quote path (`.quoteText` / `.quoteRow`): append `text` to the draft as a
  /// blockquote and raise a quote focus request. Composer-only — never touches `canSend`,
  /// attachments, the prompt queue, the slash pipeline or the wire, so it is safe mid-turn,
  /// mid-recording and under a card (the text lands; the card suppresses the focus).
  private func quote(_ text: String, into state: inout State) -> Effect<Action> {
    guard let block = QuoteComposer.blockquote(text) else { return .none }
    state.composerText = QuoteComposer.inserting(block, into: state.composerText)
    state.requestComposerFocus(for: .quote)
    return .none
  }

  /// Shared copy-with-checkmark path for code blocks (#9) and whole rows (#34): put the
  /// text on the pasteboard, mark `token` as recently copied, and clear it after a beat.
  /// Re-tapping any copy target restarts the timer (`cancelInFlight`) so the latest copy
  /// owns the feedback.
  private func copyWithFeedback(_ text: String, token: String, state: inout State) -> Effect<Action> {
    state.recentlyCopiedToken = token
    return .merge(
      .run { [pasteboard] _ in pasteboard.copy(text) },
      .run { [clock] send in
        try await clock.sleep(for: .seconds(1.5))
        await send(.copyFeedbackExpired(token: token))
      }
      .cancellable(id: CancelID.copyFeedback, cancelInFlight: true)
    )
  }

  private func appendToStreamingMessage(_ text: String, into state: inout State) {
    if let id = state.streamingRowID,
       case let .message(role, existing, _) = state.transcript[id: id]?.kind {
      state.transcript[id: id]?.kind = .message(role: role, text: existing + text, isComplete: false)
    } else {
      // First delta of the segment — create the assistant row lazily (see `.messageStart`;
      // after a `message.interim` seal the next delta opens a new segment row).
      let id = uuid()
      state.transcript.append(ChatRow(
        id: id, kind: .message(role: .assistant, text: text, isComplete: false), timestamp: now
      ))
      state.streamingRowID = id
    }
  }

  /// Fold a `message.interim` seal (desktop `finalizeInterimAssistantMessage` parity): the
  /// server closed a segment of interim commentary, so the next `message.delta` starts a new
  /// row instead of appending to this one.
  /// - A stamped seal (`turn_id` + `segment`) this turn already applied is a no-op.
  /// - Blank text is a no-op.
  /// - A streaming row → sealed in place with the authoritative text (`already_streamed` or
  ///   not — a partial stream is completed by it).
  /// - No streaming row → a completed assistant row is appended, unless the turn's newest
  ///   assistant row already carries the same text (a duplicate delivery of the seal that
  ///   just closed the stream), or this is a #98 replay fold of a STREAMED segment: its
  ///   deltas were skipped and a drop already finalized any pre-drop partial, so an appended
  ///   copy would show twice until the trailing hydrate rebuilds the turn from history.
  private func sealInterimSegment(
    _ text: String, alreadyStreamed: Bool, turnID: String?, segment: Int?,
    into state: inout State
  ) {
    let key = turnID.flatMap { id in segment.map { State.SealedSegment(turnID: id, segment: $0) } }
    if let key, state.sealedSegments.contains(key) { return }
    guard text.trimmedNonEmpty != nil else { return }
    if let key { state.sealedSegments.insert(key) }
    // The segment an accepted steer split: its seal repeats the part already sealed above the
    // bubble, so only the rest belongs to the row below it (nothing, if no delta followed).
    let text = takeTextAfterSteerSeal(text, into: &state)
    guard text.trimmedNonEmpty != nil else {
      if let id = state.streamingRowID, case let .message(_, streamed, _) = state.transcript[id: id]?.kind {
        if streamed.trimmedNonEmpty == nil {
          state.transcript.remove(id: id)
        } else {
          state.transcript[id: id]?.kind = .message(role: .assistant, text: streamed, isComplete: true)
          state.liveCommentaryRowIDs.insert(id)
        }
      }
      state.streamingRowID = nil
      return
    }
    // Text supersedes the spinner label and ends an open reasoning burst, like a delta.
    closeReasoningBurst(into: &state)
    state.turnActivityLabel = nil
    if let id = state.streamingRowID {
      if case .message = state.transcript[id: id]?.kind {
        state.transcript[id: id]?.kind = .message(role: .assistant, text: text, isComplete: true)
        state.transcript[id: id]?.timestamp = now
        state.liveCommentaryRowIDs.insert(id)
      }
      state.streamingRowID = nil
      return
    }
    if Self.lastTurnAssistantText(in: state.transcript).map(Self.normalizedText) == Self.normalizedText(text) {
      return
    }
    if state.isFoldingReplay, alreadyStreamed { return }
    let id = uuid()
    state.transcript.append(ChatRow(
      id: id, kind: .message(role: .assistant, text: text, isComplete: true), timestamp: now
    ))
    state.liveCommentaryRowIDs.insert(id)
  }

  /// Whitespace-collapsed, trimmed text — the comparison key for "the same reply text".
  private static func normalizedText(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// `inflight` (the turn's accumulated streamed text) minus the sealed segments it opens
  /// with: each sealed text, in order, is cut through its first occurrence in what is left. A
  /// segment that never streamed (not in the text) cuts nothing; after a cut, the whitespace
  /// between segments is dropped.
  private static func textAfterSealedSegments(_ inflight: String, sealed: [String]) -> String {
    var rest = Substring(inflight)
    for text in sealed {
      guard let needle = text.trimmedNonEmpty, let range = rest.range(of: needle) else { continue }
      rest = rest[range.upperBound...].drop(while: \.isWhitespace)
    }
    return String(rest)
  }

  /// `text` minus the output an accepted steer sealed in its segment (`steerSealedTexts`,
  /// consumed here): the segment's interim or final carries the whole segment, and the part
  /// before the steer is already on screen above the bubble.
  private func takeTextAfterSteerSeal(_ text: String, into state: inout State) -> String {
    guard !state.steerSealedTexts.isEmpty else { return text }
    defer { state.steerSealedTexts = [] }
    return Self.textAfterSealedSegments(text, sealed: state.steerSealedTexts)
  }

  /// How a hydrate reconciles `inflight.corrections` with the bubbles it already has.
  private struct CorrectionPlan {
    /// Normalized texts of this turn's persisted `display_kind: "steer"` history rows.
    var persisted: [String] = []
    /// Corrections this client holds no bubble for (normalized): delivered, whatever the
    /// queue still says.
    var delivered: [String] = []
    /// Unheld, unpersisted corrections with their arrival offset into `inflight.assistant`.
    var placed: [(text: String, offset: Int)] = []
    /// Unheld, unpersisted corrections with no usable offsets.
    var trailing: [String] = []
  }

  /// Matches `inflight.corrections` one-for-one against the client's held bubbles
  /// (`heldTexts`) and the history's persisted steer rows OF THIS TURN only: the trailing
  /// `display_kind: "steer"` user rows after the last other user row, and, when both are
  /// known, no older than the turn's start. Any other user row (an earlier identical prompt
  /// included) can never make a bubble look persisted.
  private static func planCorrections(response: ActivateResponse, heldTexts: [String]) -> CorrectionPlan {
    var plan = CorrectionPlan()
    let started = response.inflight?.startedAt.map(\.timeIntervalSince1970)
    for message in response.messages.reversed() where message.role == "user" {
      guard message.displayKind == "steer" else { break }
      if let started, let at = message.timestamp, at > 0, at < started { break }
      if let text = message.displayText { plan.persisted.append(normalizedText(text)) }
    }
    // An idle hydrate: the finished turn's persisted steers are what it received.
    guard let inflight = response.inflight else {
      plan.delivered = plan.persisted
      return plan
    }
    var held = heldTexts.map(normalizedText)
    var persisted = plan.persisted
    for (index, text) in inflight.corrections.enumerated() {
      let key = normalizedText(text)
      if let match = held.firstIndex(of: key) {
        held.remove(at: match)
        continue
      }
      plan.delivered.append(key)
      if let match = persisted.firstIndex(of: key) {
        persisted.remove(at: match)
      } else if let offsets = inflight.correctionOffsets, index < offsets.count {
        plan.placed.append((text, offsets[index]))
      } else {
        plan.trailing.append(text)
      }
    }
    return plan
  }

  /// How much earlier than `inflight.started_at` the running turn's own prompt row may be
  /// stamped. `prompt.submit` writes the row just AFTER the turn starts, but a server-side
  /// queue re-writes a drained prompt's row just BEFORE it dispatches the turn.
  private static let promptRowStartSlack: TimeInterval = 5

  /// The index in `messages` of the running turn's prompt when the history already carries it
  /// (#150), else `nil` — the hydrate then seeds `inflight.user` as before. Desktop
  /// `persisted-live-turn.ts` `locateTurn`: walk back from the end over what a running turn
  /// persists after its prompt (tool rows, the tool rounds' assistant commentary, its steers,
  /// unpainted rows); a final reply ends the search, because the rows before it belong to a
  /// finished turn — so an identical prompt the user sent last turn never hides this one. The
  /// first other user (or notice) row decides: it is the prompt when it is the same kind of
  /// row with the same whitespace-collapsed text, and is not stamped before the turn started.
  private static func persistedPromptIndex(
    in messages: [SessionMessage], inflight: SessionInflight
  ) -> Int? {
    guard let prompt = inflight.user.map(normalizedText), !prompt.isEmpty else { return nil }
    let isNotice = SessionMessage(
      id: 0, role: "user", text: inflight.user, displayKind: inflight.displayKind
    ).isTimelineNotice
    let started = inflight.startedAt.map(\.timeIntervalSince1970)
    // The cooked history has no `tool_calls`: a tool round's assistant row is the one a tool
    // row follows.
    var followedByTool = false
    for index in messages.indices.reversed() {
      let message = messages[index]
      if message.role == "tool" {
        followedByTool = true
        continue
      }
      if !message.isPainted || message.displayKind == "steer" { continue }
      if message.role == "assistant", !message.isTimelineNotice {
        if followedByTool { continue }
        return nil // a final reply: this turn's prompt is not in the history
      }
      guard message.role == "user" || message.isTimelineNotice else { continue }
      guard message.isTimelineNotice == isNotice,
            !isNotice || message.displayKind == inflight.displayKind,
            normalizedText(message.displayText ?? "") == prompt
      else { return nil }
      if let started, let at = message.timestamp, at > 0, at < started - promptRowStartSlack {
        return nil // an earlier turn's identical prompt
      }
      return index
    }
    return nil
  }

  /// The assistant `.message` texts of the CURRENT turn (rows after the last user row).
  private static func turnAssistantTexts(in transcript: IdentifiedArrayOf<ChatRow>) -> [String] {
    var texts: [String] = []
    for row in transcript.reversed() {
      guard case let .message(role, text, _) = row.kind else { continue }
      if role == .user { break }
      texts.append(text)
    }
    return texts.reversed()
  }

  /// The current turn's newest assistant `.message` text, if any.
  private static func lastTurnAssistantText(in transcript: IdentifiedArrayOf<ChatRow>) -> String? {
    for row in transcript.reversed() {
      guard case let .message(role, text, _) = row.kind else { continue }
      return role == .assistant ? text : nil
    }
    return nil
  }

  /// Whether a `message.complete` final with no streaming row is already on screen as a
  /// sealed segment of this turn: with `response_reused` any of the turn's assistant rows
  /// carrying it counts (a reconnect that missed it still appends); without the flag (older
  /// agents) only an identical newest assistant row does.
  private static func isFinalAlreadyShown(
    _ text: String, responseReused: Bool, in transcript: IdentifiedArrayOf<ChatRow>
  ) -> Bool {
    let final = normalizedText(text)
    let texts = turnAssistantTexts(in: transcript).map(normalizedText)
    return responseReused ? texts.contains { $0.contains(final) } : texts.last == final
  }

  /// Drop every stale prompt + the push-tap recovery hint when the turn is known to be over
  /// (turn-end events, or a LEGACY hydrate reporting `running == false` — a v7 hydrate
  /// reconciles with `open_requests` instead, see `reconcileServerRequests`): the whole v7 server
  /// request queue (desktop clears its prompts at turn end too — `request.cancel` is not sent
  /// when another client answered by response frame), and a standing legacy approval card.
  /// The server never ends a turn with an approval still queued, so a card outliving its
  /// turn is stale by definition — answered on another client (the mainline recovered-card
  /// false-positive path, #30 workaround) or timed out. Legacy clarify/secret cards are
  /// request-id-keyed and stay as they were. NOT called on socket drop (`finalizeInFlight`)
  /// — the turn may still be running server-side.
  private func clearStalePrompts(into state: inout State) {
    if state.presentedServerRequest != nil {
      state.pendingInteraction = nil
    } else if case .approval = state.pendingInteraction {
      state.pendingInteraction = nil
    }
    state.serverRequests.removeAll()
    state.answeringServerRequestID = nil
    state.legacyApprovalAnswersThisTurn.removeAll()
    // A replayed (#98) turn end is a past turn's: the push-tap hint is for the hydrate's.
    if !state.isFoldingReplay { state.expectsPendingApproval = false }
  }

  /// Whether a hydrate came from a v7 (server→client request) server: `desktop_contract >= 7`,
  /// or — positive evidence on its own — a non-empty `open_requests` (only v7 servers send
  /// it). Never a version string.
  static func isServerRequestWire(contract: Int?, response: ActivateResponse) -> Bool {
    (contract ?? 0) >= 7 || !response.openRequests.isEmpty
  }

  /// Reconcile the server-request queue with a hydrate's `open_requests` (v7). Absence is
  /// authoritative: an id the replay does not list is dropped (answered elsewhere, timed out,
  /// or its turn ended). A listed id already queued keeps its place and takes the replayed
  /// params (fresh batch-clarify locks); a new id is appended in replay (oldest-first) order.
  /// Entries the app does not render — or whose params do not decode — are not queued and get
  /// no answer: the reducer never answers on its own. A request raised while no client was
  /// attached never reached the live path either, so it waits out its deadline unless another
  /// client answers it (accepted, `docs/features/approvals.md`).
  /// The head is presented with a fresh token unless the same srq id is already up, in which
  /// case it is refreshed in place (``State/refreshPresented(_:)`` — no token bump, the card
  /// keeps its scroll offset and edits). A standing non-server card (a legacy or push-tap
  /// recovered card) is replaced by the head, or dismissed when the replay holds nothing.
  private func reconcileServerRequests(with openRequests: [OpenRequest], into state: inout State) {
    let previouslyPresentedID = state.presentedServerRequest?.id
    var replay = IdentifiedArrayOf<PendingServerRequest>()
    for entry in openRequests where replay[id: entry.id] == nil {
      if let request = PendingServerRequest(id: entry.id, method: entry.method, params: entry.params) {
        replay.append(request)
      }
    }
    var reconciled = IdentifiedArrayOf<PendingServerRequest>()
    for kept in state.serverRequests {
      if let refreshed = replay[id: kept.id] { reconciled.append(refreshed) }
    }
    for new in replay where reconciled[id: new.id] == nil {
      reconciled.append(new)
    }
    state.serverRequests = reconciled
    if let answering = state.answeringServerRequestID, reconciled[id: answering] == nil {
      state.answeringServerRequestID = nil
    }
    guard let head = reconciled.first else {
      state.pendingInteraction = nil
      return
    }
    if head.id == previouslyPresentedID {
      state.refreshPresented(head)
    } else {
      state.present(head.kind)
    }
  }

  /// Remove one server request from the queue; when it was the presented card, raise the
  /// next head with a fresh token (or dismiss). A no-op for an unknown id.
  private func removeServerRequest(id: String, into state: inout State) {
    let wasPresented = state.presentedServerRequest?.id == id
    guard state.serverRequests.remove(id: id) != nil else { return }
    if state.answeringServerRequestID == id { state.answeringServerRequestID = nil }
    if wasPresented { state.presentNextServerRequest() }
  }

  /// Send `request.answer {id, result}` for a presented server request. Plain `gateway.send`
  /// (so `wireEncoder`, the 30 s budget and a surfaced error come for free); the outcome
  /// feeds `serverRequestAnswered` with an echo built here, so a late acknowledgement (the
  /// card already gone) still knows its row kind. A status other than `ok` / `expired` is a
  /// failure. A no-op while an answer is already in flight.
  private func answerServerRequest(
    _ pending: PendingServerRequest, result: JSONValue, echoText: String, failureBanner: String,
    state: inout State
  ) -> Effect<Action> {
    guard state.answeringServerRequestID == nil else { return .none }
    let id = pending.id
    let echo = AnswerEcho(kind: pending.kind.statusKind, text: echoText, failureBanner: failureBanner)
    state.answeringServerRequestID = id
    return .run { [gateway] send in
      let outcome: Result<AnswerStatus, GatewayError>
      do {
        let response = try await gateway.send("request.answer", .object(["id": .string(id), "result": result]))
        outcome = .success(try AnswerStatus(response: response))
      } catch {
        outcome = .failure((error as? GatewayError) ?? .server(error.localizedDescription))
      }
      await send(.serverRequestAnswered(id: id, echo: echo, outcome))
    }
  }

  static let approvalFailureBanner = "Failed to send the approval response."

  static let clarifyFailureBanner = "Failed to send the clarify response."

  static func secretFailureBanner(_ kind: SecretKind) -> String {
    kind == .sudo ? "Failed to send the password." : "Failed to send the secret."
  }

  /// Answer (or, with `value == nil`, skip) the presented sudo / secret card:
  /// - v7 (a queued server request) → `request.answer {id, result: {value}}` (skip:
  ///   `{value: ""}`); the card stays until the server acknowledges (`serverRequestAnswered`);
  /// - legacy event → today's `sudo.respond {session_id, request_id, password}` /
  ///   `secret.respond {session_id, request_id, value}` (skip: an empty value), optimistic: the
  ///   card goes and the echo row is appended at once; a throw patches that row to "Failed to
  ///   send" and banners (`legacyRespondFailed`).
  ///
  /// Privacy: the value only ever travels in the answer RPC's params. The echo row, the
  /// banner and the `AnswerEcho` carry fixed copy, never the value.
  private func answerSecret(_ value: String?, into state: inout State) -> Effect<Action> {
    guard !state.isReplayReadPending,
          let interaction = state.pendingInteraction, case let .secret(kind, prompt) = interaction
    else { return .none }
    let echoText = switch (kind, value) {
    case (.sudo, .some): "Password submitted"
    case (.secret, .some): "Secret submitted"
    case (.sudo, .none): "Password skipped"
    case (.secret, .none): "Secret skipped"
    }
    let banner = Self.secretFailureBanner(kind)
    if let pending = state.presentedServerRequest {
      return answerServerRequest(
        pending,
        result: .object(["value": .string(value ?? "")]),
        echoText: echoText,
        failureBanner: banner,
        state: &state
      )
    }
    guard let requestID = prompt.requestID, let sessionID = state.liveSessionID else { return .none }
    state.pendingInteraction = nil
    let rowID = uuid()
    state.transcript.append(ChatRow(id: rowID, kind: .status(kind: interaction.statusKind, text: echoText)))
    // Method + value key differ per kind (verified against tui_gateway/server.py):
    // sudo.respond → "password", secret.respond → "value".
    let method = kind == .sudo ? "sudo.respond" : "secret.respond"
    // Neither method declares `profile`; the helper leaves it off (#212).
    let params = GatewayParams.session(method, sessionID: sessionID, profile: state.profileName, [
      "request_id": .string(requestID),
      (kind == .sudo ? "password" : "value"): .string(value ?? ""),
    ])
    return .run { [gateway] send in
      do {
        _ = try await gateway.send(method, params)
      } catch {
        await send(.legacyRespondFailed(rowID: rowID, interaction: interaction, banner: banner))
      }
    }
  }

  /// Answer (or, with `answers == nil`, skip) the presented clarify card in the shape the
  /// request arrived in:
  /// - v7 (the card is a queued server request) → `request.answer {id, result}`; the card
  ///   stays until the server acknowledges (`serverRequestAnswered`): `.answers` →
  ///   `{answers: {qid: text|null}}`, skip `{}`; `.singleAnswer` → `{answer}`, skip
  ///   `{answer: ""}`;
  /// - legacy event → `clarify.respond` (``legacyClarifyRespondParams(_:_:sessionID:)``),
  ///   optimistic: the card goes and the echo row is appended at once; a throw patches that
  ///   row to "Failed to send" and banners (`legacyRespondFailed`).
  private func answerClarify(_ answers: [String: ClarifyAnswer]?, into state: inout State) -> Effect<Action> {
    guard !state.isReplayReadPending,
          let interaction = state.pendingInteraction, case let .clarify(request) = interaction
    else { return .none }
    let echoText = Self.clarifyEchoText(request, answers)
    if let pending = state.presentedServerRequest {
      return answerServerRequest(
        pending,
        result: Self.clarifyResult(request, answers),
        echoText: echoText,
        failureBanner: Self.clarifyFailureBanner,
        state: &state
      )
    }
    guard request.answerShape == .legacyRespond, let sessionID = state.liveSessionID else { return .none }
    state.pendingInteraction = nil
    let rowID = uuid()
    state.transcript.append(ChatRow(id: rowID, kind: .status(kind: interaction.statusKind, text: echoText)))
    let calls = Self.legacyClarifyRespondParams(
      request, answers, sessionID: sessionID, profile: state.profileName
    )
    return .run { [gateway] send in
      do {
        // Sequential, as desktop sends a legacy batch: the LAST lock resolves the tool, so
        // every earlier one must already have landed.
        for params in calls {
          _ = try await gateway.send("clarify.respond", params)
        }
      } catch {
        await send(.legacyRespondFailed(
          rowID: rowID, interaction: interaction, banner: Self.clarifyFailureBanner
        ))
      }
    }
  }

  /// The legacy `clarify.respond` params for an answer (`nil` = skip the card):
  /// - the single form (top-level `question`) → one `{session_id, request_id, answer}` with
  ///   the raw choice text, exactly as the app always sent it (legacy wire byte-identity); a
  ///   skip is `answer: ""`;
  /// - a legacy batch (``ClarifyRequest/isBatch``, whatever its length) → one
  ///   `{…, question_id, answer}` per question, in order (desktop's
  ///   per-question locks: the bare label, a multi-select's JSON-array string, `""` for a
  ///   skipped question); skipping the card is the question-less `answer: ""` (cancel-all).
  static func legacyClarifyRespondParams(
    _ request: ClarifyRequest, _ answers: [String: ClarifyAnswer]?, sessionID: String,
    profile: String? = nil
  ) -> [JSONValue] {
    // `clarify.respond` doesn't declare `profile`; the helper leaves it off (#212).
    func params(_ extra: [String: JSONValue]) -> JSONValue {
      GatewayParams.session(
        "clarify.respond", sessionID: sessionID, profile: profile,
        extra.merging(["request_id": .string(request.requestID ?? "")]) { current, _ in current }
      )
    }
    guard let answers, request.isBatch else {
      return [params(["answer": .string(singleWireText(request, answers, stripsRecommended: false))])]
    }
    return request.questions.map { question in
      params([
        "question_id": .string(question.answerKey),
        "answer": .string((answers[question.answerKey] ?? .skipped).wireText(for: question) ?? ""),
      ])
    }
  }

  /// The v7 `request.answer` result for a clarify request (`nil` answers = skip all).
  /// Only the v7 shapes reach here — a legacy card has no server request behind it.
  static func clarifyResult(_ request: ClarifyRequest, _ answers: [String: ClarifyAnswer]?) -> JSONValue {
    guard request.answerShape == .answers else {
      return .object(["answer": .string(singleWireText(request, answers, stripsRecommended: true))])
    }
    guard let answers else { return .object([:]) } // cancel all
    var map: [String: JSONValue] = [:]
    for (qid, locked) in request.lockedAnswers {
      map[qid] = locked.map(JSONValue.string) ?? .null
    }
    for question in request.questions {
      guard let qid = question.qid, !request.lockedAnswers.keys.contains(qid) else { continue }
      map[qid] = (answers[qid] ?? .skipped).wireText(for: question).map(JSONValue.string) ?? .null
    }
    return .object(["answers": .object(map)])
  }

  /// The one answer of a single-form request (`""` for a skip).
  private static func singleWireText(
    _ request: ClarifyRequest, _ answers: [String: ClarifyAnswer]?, stripsRecommended: Bool
  ) -> String {
    guard let question = request.questions.first,
          let answer = answers?[question.answerKey]
    else { return "" }
    return answer.wireText(for: question, stripsRecommended: stripsRecommended) ?? ""
  }

  /// The transcript echo for a clarify answer: the answer itself for one question, one
  /// `question: answer` line per question for several (locks included; no colon after a question
  /// that already ends in `?`, `:`, `.` and the like — `ClarifyQuestion.echoLine`), "Skipped" for
  /// a skip.
  static func clarifyEchoText(_ request: ClarifyRequest, _ answers: [String: ClarifyAnswer]?) -> String {
    guard let answers else { return "Skipped" }
    func display(_ question: ClarifyQuestion) -> String {
      request.lockedDisplayText(for: question)
        ?? (answers[question.answerKey] ?? .skipped).displayText
    }
    guard request.isMultiQuestion else { return request.questions.first.map(display) ?? "" }
    return request.questions.map { $0.echoLine(answer: display($0)) }.joined(separator: "\n")
  }

  /// The shared `.foreground` / `.reattached` re-attach policy: the app returned to the
  /// foreground, or the slot's marker was re-pushed over live, surviving chat state. Always
  /// re-hydrate (server authority), but NEVER cancel-and-redial a HEALTHY socket — the dial
  /// gap drops streamed events, and within the background grace window the socket kept
  /// streaming precisely so foreground would not have to redial it.
  private func reattach(_ state: inout State) -> Effect<Action> {
    guard state.status == .ready else {
      // Dead/dialing socket (including after a grace-expiry `.teardownSocketOnly`):
      // reconnect — the fresh `.ready` re-hydrates. Reset `hasRequestedSession` so
      // that ready actually hydrates: on a fast background→foreground the prior
      // socket is cancelled mid-`for await`, and TCA drops the cancelled task's
      // trailing `await send(.gatewayClosed)` — the only other place that resets
      // the flag.
      state.hasRequestedSession = false
      return connect(state.connection)
    }
    // A reconnect replay read is in flight (#98): its trailing hydrate is this re-hydrate.
    // Hydrating now would attach the socket mid-read and land under the fold.
    guard !state.isReplayReadPending else { return .none }
    // Socket healthy: hydrate directly against it — no reconnect, so the live socket
    // keeps streaming throughout (no event gap). A socket that silently died while
    // suspended still self-heals: the hydrate RPC fails, the receive loop finishes →
    // `.gatewayClosed` → backoff reconnect. `applyActivate` is the same
    // server-authoritative path as `.ready`, with the #26 preservation of a
    // still-running turn's live reasoning/tool rows.
    // An unpersisted branch (#34) re-attaches by LIVE id (`session.activate`) — its
    // stored id has no DB row until the first prompt, so `session.resume` would 4007.
    if let live = state.attachLiveSessionID {
      state.hasRequestedSession = true
      state.hydrateRetriedAfterTimeout = false
      return attachLive(sessionID: live, profile: state.profileName)
    }
    guard let sessionID = state.sessionKey else {
      // Connected but the session id hasn't resolved yet (`session.create` still in
      // flight on this same socket) — nothing to hydrate; the pending result lands
      // on its own.
      return .none
    }
    state.hasRequestedSession = true
    state.hydrateRetriedAfterTimeout = false // fresh hydrate: the retry budget resets
    return hydrate(sessionID: sessionID, profile: state.profileName)
  }

  /// Close out any row that was still streaming when the socket dropped: mark the
  /// in-flight assistant message complete and freeze the live turn (open reasoning bursts
  /// close, the timer/label/status reset) so a dropped socket leaves nothing live.
  /// Idempotent.
  private func finalizeInFlight(into state: inout State) {
    let repliesBefore = state.completedReplyCount
    var finalizedPartial = false
    if let id = state.streamingRowID,
       case let .message(role, text, _) = state.transcript[id: id]?.kind {
      state.transcript[id: id]?.kind = .message(role: role, text: text, isComplete: true)
      finalizedPartial = true
    }
    state.streamingRowID = nil
    freezeTurn(into: &state)
    state.isSending = false
    // A dropped partial is never read aloud (#74): whether the turn really finished is the
    // reconnect replay's and hydrate's business, so consume it here — AFTER the freeze, which
    // ends the turn and so turns its last segment into a counted final reply. Without a
    // partial, the freeze can still promote a sealed interim segment: consume just that.
    if finalizedPartial {
      arm(&state)
    } else {
      consumeRepliesFinishedSince(repliesBefore, into: &state)
    }
  }

  /// Point the read-aloud anchor at everything completed so far (#74): no reply that is
  /// already in the transcript is pending afterwards.
  private func arm(_ state: inout State) {
    state.spokenAssistantCount = state.completedReplyCount
  }

  /// A turn ended WITHOUT a `message.complete` (`.error`, a socket drop): its last segment
  /// is now a counted final reply, but such a turn is never read aloud (#74). Consume only
  /// the replies the ending added, so an older reply still pending stays pending.
  private func consumeRepliesFinishedSince(_ before: Int, into state: inout State) {
    state.spokenAssistantCount += max(0, state.completedReplyCount - before)
  }

  /// The chat view is back on screen (`.reattached`, or a later `.task`) (#74). Navigating
  /// back never starts reading: a reply that completed while the chat was off screen is
  /// consumed here, so no later speak edge (`.foreground`, a playback-idle edge) reads it.
  private func returnOnScreen(_ state: inout State) {
    guard !state.isOnScreen else { return }
    state.isOnScreen = true
    arm(&state)
  }

  /// Re-derive the read-aloud anchor after a hydrate's wholesale rebuild (#74). The first
  /// hydrate arms. A later one cannot keep the old count — the rebuild re-segments turns and
  /// settles which turn is running — so the anchor is re-based on the rebuilt transcript: a
  /// hydrate never CREATES a pending reply, it only PRESERVES the one the user was already
  /// waiting on (e.g. completed live while backgrounded). Runs after the running verdict is
  /// applied (`isTurnLive`), which decides whether the newest turn has a final reply yet.
  private func rebaseSpokenAnchor(
    isFirstHydrate: Bool, wasReplyPending: Bool, into state: inout State
  ) {
    let keepsPending = !isFirstHydrate && wasReplyPending
    state.spokenAssistantCount = max(0, state.completedReplyCount - (keepsPending ? 1 : 0))
  }

  /// A hydrate's rebuild replaced the row the clip belongs to (the live `uuid()` row became a
  /// deterministic history id): re-point `.preparing`/`.speaking` at the newest completed
  /// assistant row of the SAME turn (`playbackTurn`, captured before the rebuild) so the action
  /// bar keeps showing the right state (#74 — the desktop absorbs the same live-id rewrite).
  /// An unmappable turn keeps the vanished id: no row shows Stop, the pill still does. The
  /// clip itself plays on untouched.
  private func repointPlaybackAfterRebuild(playbackTurn: Int?, into state: inout State) {
    let rowID: ChatRow.ID
    switch state.ttsPlayback {
    case .idle: return
    case let .preparing(id), let .speaking(id): rowID = id
    }
    guard state.transcript[id: rowID] == nil,
          let replacement = playbackTurn.flatMap(state.newestCompletedAssistantRow(inTurn:))?.id
    else { return }
    state.ttsPlayback = switch state.ttsPlayback {
    case .preparing: .preparing(replacement)
    default: .speaking(replacement)
    }
  }

  /// The auto-speak check (#74), run at the speak edges: a LIVE `message.complete`, every
  /// playback-idle edge (`.ttsFinished` / `.ttsFailed`, except an interruption), the mic
  /// going idle, and `.foreground`. Reads the newest final reply when the toggle is on,
  /// the endpoint is supported, nothing is playing, the mic is not busy (it owns the audio
  /// session), the app is foreground with this chat on screen, no #98 replay fold is running,
  /// that reply is the newest assistant message row of all (a newer turn already streaming
  /// or sealing commentary makes the edge wait for that turn's completion), and it is pending
  /// (`completedReplyCount > spokenAssistantCount`). Interim commentary is never read. The
  /// anchor then jumps to the full count: a backlog that piled up during a clip collapses to
  /// the newest reply.
  private func autoSpeakIfReady(_ state: inout State) -> Effect<Action> {
    guard state.autoSpeakReplies, state.ttsSupported, !state.ttsPlayback.isActive,
          !state.recording.isBusy, !state.isSceneBackgrounded, state.isOnScreen,
          !state.isFoldingReplay
    else { return .none }
    let replies = state.completedReplies
    guard replies.count > state.spokenAssistantCount,
          let newest = replies.last,
          state.transcript.last(where: State.isAssistantMessage)?.id == newest.id
    else { return .none }
    state.spokenAssistantCount = replies.count
    return speakRow(newest.id, into: &state)
  }

  /// Start reading one assistant row aloud (#74): `.preparing` now; the effect sanitizes the
  /// text (`SpeechText.sanitize`; empty ⇒ nothing to say, straight to `.ttsFinished`),
  /// synthesizes it via `POST /api/audio/speak` (the slot's profile verbatim, #114), reports
  /// `.ttsSpeaking`, plays the clip to the end and reports `.ttsFinished` — or `.ttsFailed`.
  /// Cancel-in-flight on `CancelID.ttsPlayback`: one clip per slot.
  private func speakRow(_ id: ChatRow.ID, into state: inout State) -> Effect<Action> {
    guard case let .message(.assistant, text, _) = state.transcript[id: id]?.kind else { return .none }
    state.ttsPlayback = .preparing(id)
    return .run { [rest, tts, connection = state.connection, profile = state.profileName] send in
      let speech = SpeechText.sanitize(text)
      guard !speech.isEmpty else {
        await send(.ttsFinished)
        return
      }
      let audio: TTSAudio
      do {
        audio = try await rest.speak(connection, speech, profile)
      } catch {
        await send(.ttsFailed(.rest(asRESTError(error))))
        return
      }
      // A Stop / barge-in / background that landed while the synthesis was decoding must not
      // start the clip (the mic may already own the audio session).
      guard !Task.isCancelled else { return }
      guard audio.isPlayable else {
        await send(.ttsFailed(.playback(.unsupportedFormat)))
        return
      }
      await send(.ttsSpeaking)
      do {
        try await tts.play(audio.data, audio.mimeType)
      } catch {
        await send(.ttsFailed(.playback(error as? TTSPlaybackError ?? .failed)))
        return
      }
      await send(.ttsFinished)
    }
    .cancellable(id: CancelID.ttsPlayback, cancelInFlight: true)
  }

  /// The state half of every read-aloud stop (#74): back to `.idle`; a `bargeIn` (USER
  /// submit or mic tap) that silenced an active clip also stamps `readAloudInterruptedAt`,
  /// consumed by the next regular `prompt.submit`. Returns whether a clip was active. The
  /// caller cancels `CancelID.ttsPlayback` and runs `tts.stop()` (see `stopReadAloudPlayback`).
  @discardableResult
  private func silenceReadAloud(_ state: inout State, bargeIn: Bool = false) -> Bool {
    let wasActive = state.ttsPlayback.isActive
    if wasActive, bargeIn { state.readAloudInterruptedAt = now }
    state.ttsPlayback = .idle
    return wasActive
  }

  /// Silence the read-aloud clip (#74): `silenceReadAloud`, cancel the synthesis/playback
  /// effect (which drops its trailing `.ttsFinished` — never a speak edge), and stop the
  /// player when one was active. Safe while idle (no `tts.stop()` call then). A `bargeIn` is a
  /// USER submit only — never the queue drain, which fires on the very `message.complete` that
  /// starts auto-speak.
  private func stopReadAloudPlayback(_ state: inout State, bargeIn: Bool = false) -> Effect<Action> {
    let wasActive = silenceReadAloud(&state, bargeIn: bargeIn)
    return .merge(
      .cancel(id: CancelID.ttsPlayback),
      wasActive ? .run { [tts] _ in await tts.stop() } : .none
    )
  }

  /// Take the barge-in latch (#74) for a regular `prompt.submit`: `true` when a user
  /// submit/mic tap silenced playback less than 120 s ago (the desktop's interrupt TTL).
  /// Always clears the stamp — a stale one is dropped, not carried forward.
  private func takeReadAloudInterruption(_ state: inout State) -> Bool {
    defer { state.readAloudInterruptedAt = nil }
    guard let stamp = state.readAloudInterruptedAt else { return false }
    return now.timeIntervalSince(stamp) < Self.readAloudInterruptTTL
  }

  /// The mic button's idle → recording leg, shared by `.voiceButtonTapped` and the dictation
  /// launch action (`runLaunchAction`, #93) so the barge-in order can never drift.
  private func startVoiceRecording(_ state: inout State) -> Effect<Action> {
    state.recording = .requestingPermission
    // Voice barge-in (#74): silence the clip and stamp the latch. The `tts.stop()`
    // itself runs FIRST inside the permission effect (unconditionally — idempotent): it
    // deactivates the session with `.notifyOthersOnDeactivation`, which would otherwise
    // race and kill the recorder's freshly activated `.playAndRecord` session.
    silenceReadAloud(&state, bargeIn: true)
    return .merge(
      .cancel(id: CancelID.ttsPlayback),
      .run { [audioRecorder, tts] send in
        await tts.stop()
        await send(.recordingPermission(audioRecorder.requestPermission()))
      }
    )
  }

  /// Consume the launch one-shot (#93 / #138): always clear it, then run it once.
  private func consumePendingLaunchAction(_ state: inout State) -> Effect<Action> {
    guard let action = state.pendingLaunchAction else { return .none }
    state.pendingLaunchAction = nil
    return runLaunchAction(action, &state)
  }

  /// One launch action, shared by the first-`.task` consume and the reused-seat
  /// `.startLaunchAction`. Dictation starts the mic only from `.idle` — never toggling a
  /// recording (or a pending permission / transcription) the user already has going; a denial
  /// lands on `.recordingPermission`'s existing banner. Camera and photos run the composer
  /// buttons' own picker effects, so a cancel is the same silent empty batch.
  private func runLaunchAction(_ action: LaunchAction, _ state: inout State) -> Effect<Action> {
    switch action {
    case .dictation:
      return state.recording == .idle ? startVoiceRecording(&state) : .none
    case .camera:
      return pick(&state) { [attachmentPicker] in await attachmentPicker.capturePhoto() }
    case .photos:
      return pick(&state) { [attachmentPicker] in await attachmentPicker.pickPhotos() }
    }
  }

  /// Open a picker and stage what it returns, shared by the composer's three buttons and the
  /// launch actions. Counted as input in flight until everything is staged: a new chat's switch
  /// replaces the slot, which would cancel the pick.
  private func pick(
    _ state: inout State, _ present: @escaping @Sendable () async -> PickedBatch
  ) -> Effect<Action> {
    state.pendingPickCount += 1
    return .run { [uuid] send in
      await stagePicked(await present(), uuid: uuid, send: send)
      await send(.attachmentPickFinished)
    }
  }

  /// Shared voice cleanup for `.viewDisappeared` and `.teardown`: reset the recording UI
  /// state, cancel the level/tick effects, and release the mic/session if we leave
  /// mid-recording. Also silences a read-aloud clip (#74) — playback never outlives the
  /// chat leaving the screen.
  private func releaseVoiceResources(_ state: inout State) -> Effect<Action> {
    let wasRecording = state.recording.isBusy
    state.recording = .idle
    state.waveformLevels = []
    state.recordingSeconds = 0
    return .merge(
      .cancel(id: CancelID.voiceLevels),
      .cancel(id: CancelID.voiceTimer),
      wasRecording ? .run { [audioRecorder] _ in await audioRecorder.cancel() } : .none,
      stopReadAloudPlayback(&state)
    )
  }

  /// 1s `continuousClock` loop that drives the live turn elapsed timer. Mirrors the
  /// voice-recording tick. Cancel any prior loop first so a fresh turn starts at 0.
  private func startTurnTimer() -> Effect<Action> {
    .run { [clock] send in
      while true {
        try await clock.sleep(for: .seconds(1))
        await send(.turnTick)
      }
    }
    .cancellable(id: CancelID.turnTimer, cancelInFlight: true)
  }

  /// Append reasoning text to the open burst when it is still the LAST row; otherwise the
  /// burst has ended (a tool / text / status row landed after it) — close it and start a
  /// new `.reasoning` row. Works without a `message.start` too, so reasoning never drops.
  /// Empty text never creates a row.
  private func appendReasoning(_ text: String, into state: inout State) {
    guard !text.isEmpty else { return }
    if let burst = openBurst(in: state) {
      state.transcript[id: burst.id]?.kind = .reasoning(text: burst.text + text)
      return
    }
    closeReasoningBurst(into: &state)
    let id = uuid()
    state.transcript.append(ChatRow(id: id, kind: .reasoning(text: text), timestamp: now))
    state.reasoningRowID = id
    state.liveReasoningRowIDs.insert(id)
  }

  /// The open reasoning burst while it is still the LAST row (so more reasoning extends it):
  /// its row id and text so far; `nil` when there is none or a later row ended it.
  private func openBurst(in state: State) -> (id: ChatRow.ID, text: String)? {
    guard let id = state.reasoningRowID, state.transcript.last?.id == id,
          case let .reasoning(text) = state.transcript[id: id]?.kind else { return nil }
    return (id, text)
  }

  /// End the open reasoning burst (if any): re-stamp its row at the close and drop the
  /// pointer, so the next reasoning text starts a fresh row. Idempotent.
  private func closeReasoningBurst(into state: inout State) {
    guard let id = state.reasoningRowID else { return }
    state.transcript[id: id]?.timestamp = now
    state.reasoningRowID = nil
  }

  /// Freeze the live turn at its end (completion / error / interrupt / socket drop): close the
  /// open reasoning burst and reset the turn-level state (`isTurnLive`, `turnSeconds`,
  /// `turnActivityLabel`, `turnStatus`). Idempotent. The caller cancels `CancelID.turnTimer`.
  private func freezeTurn(into state: inout State) {
    closeReasoningBurst(into: &state)
    clearTurnState(into: &state)
  }

  /// Keep the client-side rendering window sensible as rows append live (streaming deltas, a
  /// freshly-echoed user row). When the user was parked at the bottom window (i.e. hadn't
  /// scrolled up to pull in older history), re-pin to the bottom window so the newest rows stay
  /// visible and the live window stays bounded by `initialWindow` plus at most one page of
  /// turn snap (`snappedWindowStart`) — capping relayout cost on a long streaming turn. A user
  /// who DID scroll up (a window wider than the bottom one) is left
  /// untouched: we never yank their scroll. Always clamps `windowStart` into range.
  private func maintainWindowAfterStreaming(wasAtBottomWindow: Bool, into state: inout State) {
    let count = state.transcript.count
    if wasAtBottomWindow {
      state.windowStart = State.bottomWindowStart(count: count)
    }
    // Clamp defensively (a removal could otherwise leave windowStart past the end).
    state.windowStart = min(max(0, state.windowStart), count)
  }

  /// The one fold for an inbound event, shared by `.gatewayEvent` and `.gatewayFrame` (and the
  /// #98 replay fold). Snapshots whether the user is parked at the bottom window *before* the
  /// fold appends any streaming rows, so it can re-pin afterward without yanking a user who
  /// scrolled up.
  private func reduceGatewayEvent(_ event: GatewayEvent, into state: inout State) -> Effect<Action> {
    let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
    var effect = reduce(event: event, into: &state)
    if case .ready = event { effect = .merge(effect, readApprovalMode(state)) }
    maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
    // Write-back: any event that mutates the transcript / model / usage schedules a
    // debounced snapshot persist so the next open paints instantly. Debounced (and
    // cancel-in-flight) so heavy streaming coalesces into one SQLite write. Gated on a
    // known session id — nothing to key the snapshot on (and nothing to persist) until
    // the session resolves.
    guard persistRelevant(event), state.storedSessionID != nil || state.liveSessionID != nil
    else { return effect }
    return .merge(effect, debouncedPersist())
  }

  /// The `gateway.ready` replay rules (#98), applied before the ready itself reduces (so the
  /// `.ready` branch sees the fresh verdicts). The authority flag is per connection: every
  /// ready resets it. A changed epoch drops the cursor (`adoptReplayEpochIfChanged`); a ready
  /// also adopts the first epoch the slot sees; a ready without an epoch (older agent) leaves
  /// both untouched.
  private func applyReadyReplayRules(_ frame: GatewayFrame, into state: inout State) {
    state.isSessionAuthority = frame.sessionAuthority
    guard let epoch = frame.replayEpoch else { return }
    adoptReplayEpochIfChanged(epoch, into: &state)
    state.replayEpoch = epoch
  }

  /// The one epoch-change rule (#98): an `epoch` that differs from the stored one means a
  /// gateway restart reset every counter, so the cursor is dropped and the new epoch adopted.
  /// Returns whether that happened. With no stored epoch (or no `epoch`) nothing is compared,
  /// so nothing changed.
  @discardableResult
  private func adoptReplayEpochIfChanged(_ epoch: String?, into state: inout State) -> Bool {
    guard let epoch, let known = state.replayEpoch, epoch != known else { return false }
    state.replayCursor = nil
    state.replayEpoch = epoch
    return true
  }

  /// Advance the replay watermark (#98) from a stamped frame. A frame without both a
  /// `session_id` and a `seq` (older agent, session-less global, client-synthesized) is a
  /// no-op; a non-increasing seq for the cursor's session is ignored (the event still
  /// reduces); a frame for a different session replaces the cursor.
  private func advanceReplayCursor(_ frame: GatewayFrame, into state: inout State) {
    guard let sessionID = frame.sessionID, let seq = frame.seq else { return }
    if let cursor = state.replayCursor, cursor.sessionID == sessionID, seq <= cursor.seq { return }
    state.replayCursor = State.ReplayCursor(sessionID: sessionID, seq: seq)
  }

  /// Reduce the reconnect replay read (#98), then hydrate. Every branch ends in the ordinary
  /// `session.resume` hydrate, which stays the authority (`applyActivate`: server wins, #26
  /// running-turn row preservation, `inflight` re-seed, `open_requests` reconcile):
  /// - an epoch mismatch (gateway restart between the ready and the read) drops the cursor,
  ///   adopts the reply's epoch, and folds nothing;
  /// - `truncated` (the gap fell off the ring) folds nothing and advances the cursor to
  ///   `latest_seq` (desktop parity), so the next drop does not re-ask for the evicted window;
  /// - otherwise the gap's events fold in order through the same path as live events, behind
  ///   the seq gate (the cursor's session, `seq > cursor.seq`, advancing per event), with the
  ///   four legacy prompt events skipped (no `*.expire` handling: a card that expired in the
  ///   gap would stand forever), `message.delta`s skipped (the hydrate re-seeds the streaming
  ///   text) and the past turn boundaries' present-tense side effects suppressed
  ///   (`isFoldingReplay`); the turn anchor gets one write, for the last boundary folded, and
  ///   the turn timer is left to the hydrate's `running`.
  ///   `open_requests` on the reply is ignored on purpose: the hydrate carries the same list.
  /// - a failure folds nothing; `-32601` latches replay off for the slot, and a timeout spends
  ///   the hydrate's same-socket timeout retry (a half-open socket redials after one more).
  ///   A `.disconnected` / `.notConnected` result does not hydrate: the companion
  ///   `.gatewayClosed` owns recovery.
  ///
  /// DELIBERATE carve-out from "surface RPC failures": a failed read is recorded only in the
  /// debug log (by the `replayEventGap` effect), never as a banner. The user-visible outcome is
  /// today's plain hydrate, and a banner would fire on every reconnect to an agent without
  /// the ring.
  private func applyEventReplayResult(
    _ result: Result<ReplayBatch, GatewayError>, into state: inout State
  ) -> Effect<Action> {
    state.isReplayReadPending = false
    // A late result over a dead or reconnecting socket: the next `.ready` re-runs the replay
    // from the same cursor, so never hydrate over it here.
    guard state.status == .ready, let stored = state.storedSessionID else { return .none }
    var fold: Effect<Action> = .none
    switch result {
    case let .success(batch):
      guard !adoptReplayEpochIfChanged(batch.epoch, into: &state) else { break }
      if batch.truncated {
        if let latest = batch.latestSeq, let cursor = state.replayCursor, latest > cursor.seq {
          state.replayCursor?.seq = latest
        }
      } else {
        fold = foldReplayedEvents(batch.events, into: &state)
      }
    case let .failure(error):
      if error.isDisconnected || error == .notConnected {
        state.status = .reconnecting
        return .none
      }
      if error.isUnknownMethod { state.replaySupported = false }
      if error.isTimedOut { state.hydrateRetriedAfterTimeout = true }
    }
    return .merge(fold, hydrate(sessionID: stored, profile: state.profileName))
  }

  /// The success-path fold of `applyEventReplayResult`: the seq gate, the legacy-prompt and
  /// `message.delta` skips, and one turn-anchor write for the last boundary folded (the
  /// turn timer is the trailing hydrate's).
  private func foldReplayedEvents(
    _ events: [GatewayFrame], into state: inout State
  ) -> Effect<Action> {
    enum TurnBoundary { case started, ended }
    var lastBoundary: TurnBoundary?
    var foldedReply = false
    var effects: [Effect<Action>] = []
    state.isFoldingReplay = true
    for frame in events {
      guard let cursor = state.replayCursor, frame.sessionID == cursor.sessionID,
            let seq = frame.seq, seq > cursor.seq
      else { continue }
      state.replayCursor?.seq = seq
      guard !frame.event.isLegacyPrompt else { continue }
      switch frame.event {
      case .messageDelta:
        continue
      case .messageStart:
        lastBoundary = .started
      case .messageComplete:
        lastBoundary = .ended
        foldedReply = true
      case .error:
        lastBoundary = .ended
      default:
        break
      }
      effects.append(reduceGatewayEvent(frame.event, into: &state))
    }
    state.isFoldingReplay = false
    // Read aloud (#74): a replayed completion is a past turn boundary and is never read —
    // not even when the fold completed the still-live streaming row (grace expiry). Consume
    // it now, so no speak edge before or after the trailing hydrate can pick it up (with
    // nothing pending, that hydrate's re-base keeps it consumed).
    if foldedReply { arm(&state) }
    switch lastBoundary {
    case .started: effects.append(setTurnAnchor(state))
    case .ended: effects.append(clearTurnAnchor(state))
    case nil: break
    }
    return .merge(effects)
  }

  // MARK: - Effects

  private func connect(_ connection: ServerConnection) -> Effect<Action> {
    .run { [gateway, debugLog] send in
      // Pass the full auth regime: `.token` → `?token=` (byte-identical); `.cookie` mints a
      // fresh single-use ws-ticket per connect. A dead session surfaces as `.authExpired`.
      for await frame in gateway.connect(connection) {
        debugLog.append(frame.event) // mirror into the app-wide debug buffer (Task 12)
        await send(.gatewayFrame(frame))
      }
      await send(.gatewayClosed)
    }
    .cancellable(id: CancelID.socket, cancelInFlight: true)
  }

  /// Create a brand-new session (`session.create`). New sessions send no title so the
  /// server auto-names from the first message (passing any title disables Hermes'
  /// auto-title generation). A nil profile (no profiles API) is omitted → byte-identical
  /// to the single-profile request; any name, including `"default"`, is sent (#114).
  private func createSession(profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      await send(.sessionResult(createSessionRPC(fields: [:], profile: profile, gateway: gateway)))
    }
  }

  /// Branch a message into a new chat (#34): the desktop-parity `session.create` carrying
  /// a single-message seed (`messages`) + `parent_session_id`. Otherwise byte-identical to
  /// `createSession` — no `title` (the server auto-names on the first submit), same
  /// profile threading. The server stores the parent link in memory and creates
  /// the DB row lazily on the first prompt, so an abandoned branch never appears in the
  /// session list (documented v1 behavior — no optimistic insert).
  private func branchSession(seed: State.BranchSeed, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      await send(.branchResult(
        createSessionRPC(fields: branchSeedFields(seed), profile: profile, gateway: gateway)
      ))
    }
  }

  /// The session-authority branch (#159). Reads the parent's snapshot (`session.resume`: row
  /// ids + CAS fences), resolves the tapped reply's stored row there (`branchBoundaryRowID`) as
  /// `through_message_id`,
  /// then sends the fenced `session.mutate {operation: "branch"}`. A `revision_conflict` /
  /// `stale_generation` (a turn or edit landed between the two calls) re-reads once.
  private func mutateBranch(
    sessionID: String, replyText: String, occurrenceFromEnd: Int, profile: String?
  ) -> Effect<Action> {
    .run { [gateway, uuid] send in
      do {
        let result = try await fencedSessionMutate(
          "branch", sessionID: sessionID, known: nil, withMessages: true,
          profile: profile, gateway: gateway, uuid: uuid
        ) { messages in
          guard let through = branchBoundaryRowID(
            messages, replyText: replyText, occurrenceFromEnd: occurrenceFromEnd
          ) else { throw BranchBoundaryUnsaved() }
          return ["through_message_id": .number(Double(through))]
        }.result
        guard let child = result["branched_session_id"]?.stringValue?.trimmedNonEmpty else {
          throw GatewayError.server("Malformed branch result")
        }
        await send(.branchMutated(.success(child)))
      } catch is BranchBoundaryUnsaved {
        await send(.branchMutated(.failure(.server(branchUnsavedMessage))))
      } catch let error as GatewayError {
        await send(.branchMutated(.failure(error)))
      } catch {
        await send(.branchMutated(.failure(.disconnected)))
      }
    }
  }

  /// Replay the seeded branch `session.create` after the server reaped the unpersisted
  /// live session (#34) — the same wire shape as `branchSession`, routed to
  /// `.branchReplayResult` so the fresh handle re-arms the attach bookkeeping in place
  /// instead of emitting a second `branchCreated` slot replacement.
  private func replayBranchSeed(_ seed: State.BranchSeed, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      await send(.branchReplayResult(
        createSessionRPC(fields: branchSeedFields(seed), profile: profile, gateway: gateway)
      ))
    }
  }

  /// Attach to an already-live session by its runtime id — the unpersisted-branch hydrate
  /// (#34). The branch's `session.create` ran on the PARENT chat's socket, which the slot
  /// replacement tears down, and the new session has no DB row until its first prompt, so
  /// `session.resume` by stored id hard-fails. `session.activate` looks the session up in
  /// server memory, re-binds its transport to THIS socket (also cancelling the server's
  /// orphan reap of parked WS sessions), and returns the same authoritative payload shape
  /// (`messages`/`info`/`running`/`inflight`) — applied through the standard
  /// `.activateResult` path. Carries the slot's `profile` (#212: its contract declares it, and
  /// a multi-profile gateway otherwise looks in the launch profile). Shares `CancelID.hydrate`
  /// with `hydrate` (one outstanding hydrate; a deliberate socket teardown cancels it).
  private func attachLive(sessionID: String, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      do {
        let result = try await gateway.send(
          "session.activate",
          GatewayParams.session("session.activate", sessionID: sessionID, profile: profile)
        )
        if let response = result.decoded(ActivateResponse.self), !response.sessionID.isEmpty {
          await send(.activateResult(.success(response)))
        } else {
          await send(.activateResult(.failure(.server("Malformed session.activate result"))))
        }
      } catch let error as GatewayError {
        await send(.activateResult(.failure(error)))
      } catch {
        await send(.activateResult(.failure(.disconnected)))
      }
    }
    .cancellable(id: CancelID.hydrate, cancelInFlight: true)
  }

  /// The single, idempotent server-authoritative re-hydration path, shared by open,
  /// foreground, and cold launch. Calls `session.resume`, which works for BOTH a stored
  /// session (the agent is rebuilt from the DB) and an already-live one (the transport is
  /// reattached) and returns the same authoritative payload: `messages` + `info` + `running`
  /// + `inflight`. We deliberately do NOT use `session.activate` — that is live-only and
  /// answers "session not found" for any stored session opened from the list (the common
  /// case). The decoded `ActivateResponse` is applied wholesale in `applyActivate` — server
  /// wins.
  private func hydrate(sessionID: String, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      // Scoped to the active profile (binds that profile's HERMES_HOME + state.db).
      let params = GatewayParams.session("session.resume", sessionID: sessionID, profile: profile)
      do {
        let result = try await gateway.send("session.resume", params)
        if let response = result.decoded(ActivateResponse.self), !response.sessionID.isEmpty {
          await send(.activateResult(.success(response)))
        } else {
          await send(.activateResult(.failure(.server("Malformed session.resume result"))))
        }
      } catch let error as GatewayError {
        await send(.activateResult(.failure(error)))
      } catch {
        await send(.activateResult(.failure(.disconnected)))
      }
    }
    // Only one hydrate may be outstanding, and a DELIBERATE socket teardown
    // (`.teardownSocketOnly` / `.teardown`) cancels it so no stale `.activateResult`
    // reduces afterwards (the socket cancellation would otherwise resume this RPC with
    // `.disconnected`, e.g. redialing while backgrounded after grace expiry).
    .cancellable(id: CancelID.hydrate, cancelInFlight: true)
  }

  /// `hydrate` once more, in the list's profile, for a chat opened by id that its own profile does
  /// not have. A distinct action, so a not-found there ends the search instead of looping. Shares
  /// `CancelID.hydrate`, like the branch probe below.
  private func hydrateInFallbackProfile(sessionID: String, profileName: String) -> Effect<Action> {
    .run { [gateway] send in
      let params = GatewayParams.session(
        "session.resume", sessionID: sessionID, profile: profileName
      )
      let result: Result<ActivateResponse, GatewayError>
      do {
        let value = try await gateway.send("session.resume", params)
        if let response = value.decoded(ActivateResponse.self), !response.sessionID.isEmpty {
          result = .success(response)
        } else {
          result = .failure(.server("Malformed session.resume result"))
        }
      } catch let error as GatewayError {
        result = .failure(error)
      } catch {
        result = .failure(.disconnected)
      }
      await send(.fallbackActivateResult(profileName: profileName, result))
    }
    .cancellable(id: CancelID.hydrate, cancelInFlight: true)
  }

  /// The reconnect replay read (#98): `session.events.since {session_id, last_seen}` for the
  /// cursor's live session, plus the slot's `profile` when the agent has the profiles API
  /// (#212: Hermes `SessionEventsSinceParams(SessionParams)` declares it, and a multi-profile
  /// gateway routes a profile-less call to its launch profile). Never `replay_epoch` (a
  /// canonical-authority field; the method forbids unknown keys). Without a profile the frame
  /// is exactly `{session_id, last_seen}`. Default 30 s budget: a slow read only delays the
  /// hydrate, and its timeout spends the hydrate's same-socket retry (`applyEventReplayResult`).
  ///
  /// A failure is noted in the debug log and NOT surfaced as a banner — the deliberate
  /// carve-out documented on `applyEventReplayResult`. A cancelled read (drop/teardown) is not a
  /// failure and writes no note.
  private func replayEventGap(cursor: State.ReplayCursor, profile: String?) -> Effect<Action> {
    .run { [gateway, debugLog] send in
      let params = GatewayParams.session(
        "session.events.since", sessionID: cursor.sessionID, profile: profile,
        ["last_seen": .number(Double(cursor.seq))]
      )
      let result: Result<ReplayBatch, GatewayError>
      do {
        let value = try await gateway.send("session.events.since", params)
        if let batch = value.decoded(ReplayBatch.self) {
          result = .success(batch)
        } else {
          result = .failure(.server("Malformed session.events.since result"))
        }
      } catch let error as GatewayError {
        result = .failure(error)
      } catch {
        result = .failure(.disconnected)
      }
      if case let .failure(error) = result, !Task.isCancelled {
        debugLog.note("session.events.since", error.message)
      }
      await send(.eventReplayResult(result))
    }
    .cancellable(id: CancelID.eventReplay, cancelInFlight: true)
  }

  /// Review finding 1's recovery probe: `session.resume` by the branch's PERSISTED
  /// `storedSessionID` (server `session_key`) — NOT the live id `session.activate` just
  /// answered "not found" for (review iteration 2 finding a: those are different values;
  /// probing with the live id always 404s). Wire-identical to `hydrate`, but routed to
  /// `.branchResumeProbeResult` instead of `.activateResult` — a distinct action so a
  /// not-found here falls through to `handleActivateFailure` exactly once, rather than
  /// re-triggering the probe gate and looping. Shares `CancelID.hydrate` (one outstanding
  /// hydrate at a time; a deliberate socket teardown cancels it).
  private func probeBranchResume(sessionID: String, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      let params = GatewayParams.session("session.resume", sessionID: sessionID, profile: profile)
      do {
        let result = try await gateway.send("session.resume", params)
        if let response = result.decoded(ActivateResponse.self), !response.sessionID.isEmpty {
          await send(.branchResumeProbeResult(.success(response)))
        } else {
          await send(.branchResumeProbeResult(.failure(.server("Malformed session.resume result"))))
        }
      } catch let error as GatewayError {
        await send(.branchResumeProbeResult(.failure(error)))
      } catch {
        await send(.branchResumeProbeResult(.failure(.disconnected)))
      }
    }
    .cancellable(id: CancelID.hydrate, cancelInFlight: true)
  }

  /// The synthetic approval request the push-tap recovery path synthesizes (#30
  /// workaround): the real `approval.request` fired while the socket was down and its
  /// payload is unrecoverable (the push deliberately carries no content per the
  /// generic-body privacy rule), so the recovered card is command-less with honest copy.
  /// `ApprovalCardView` already renders a `command == nil` request (detail-only card);
  /// no `isSynthesized` marker exists anywhere — the card is distinguished only by its
  /// content, and `approval.respond` works identically (approvals have no `request_id`).
  public static let recoveredApprovalRequest = ApprovalRequest(
    command: nil,
    detail: "The agent is waiting for approval of a command, but the details couldn't "
      + "be recovered after reconnecting. Approve only if you know what it's doing."
  )

  /// What a push or widget tap shows for a session the server does not find (`isOpenedByID`).
  static let sessionNotFoundMessage =
    "This chat wasn’t found. It may have been deleted, or it may be in another profile."

  /// Apply a server-authoritative `ActivateResponse` into state: bind the live/stored ids,
  /// `applyRuntimeInfo` (model/reasoning/usage), drive the working indicator from the
  /// authoritative `running` flag, rebuild the transcript wholesale from `messages`
  /// (server wins — no merge/dedup), then seed the in-flight turn. When `inflight.streaming`
  /// is set we seed an assistant streaming row eagerly and point `streamingRowID` at it so
  /// the next `message.delta` appends to it instead of lazily creating a duplicate.
  private func applyActivate(_ response: ActivateResponse, into state: inout State) -> Effect<Action> {
    if response.sessionID != state.liveSessionID { state.sessionFences = nil }
    state.liveSessionID = response.sessionID
    // The snapshot's fences are authoritative for this attach (#157).
    if let fences = response.fences { state.sessionFences = fences }
    state.storedSessionID = response.storedSessionID ?? state.storedSessionID
    state.status = .ready
    state.hydrateRetriedAfterTimeout = false // hydrate landed: the timeout-retry budget resets
    state.hasReplayedBranchSeed = false // and so does the branch seed-replay budget (#34)
    // Server history or a running turn proves the row exists (#132); an empty idle
    // hydrate doesn't (a still-live row-less session resumes with empty history).
    if !response.messages.isEmpty || response.running == true {
      state.awaitsFirstPersist = false
    }
    // Read-aloud inputs (#74), captured BEFORE the rebuild below changes the rows.
    let isFirstHydrate = !state.hasHydrated
    let wasReplyPending = state.completedReplyCount > state.spokenAssistantCount
    let playbackTurn: Int? = switch state.ttsPlayback {
    case .idle: nil
    case let .preparing(id), let .speaking(id): state.turnOrdinal(of: id)
    }
    state.hasHydrated = true // the transcript below is now server-authoritative (#80 hero gate)
    state.wasNotFound = false
    // A successful hydrate means we're connected — clear any stale connection banner, but
    // keep this connection's standing advertisement failure up (it is not stale).
    state.errorBanner = state.serverRequestsUnavailable

    // Runtime info: model / reasoning / usage straight from the response (fixes the blank
    // model + context-0 bugs on re-open).
    if let info = response.info {
      // Hydration is authoritative for the protocol generation. Unlike an omitted
      // approval_mode, an absent contract must restore legacy request recovery.
      state.desktopContract = info.desktopContract
      var target = RuntimeInfoTarget(
        model: state.model, reasoningEffort: state.reasoningEffort, usage: state.usage
      )
      applyRuntimeInfo(info, into: &target)
      state.model = target.model
      state.reasoningEffort = target.reasoningEffort
      state.usage = target.usage
      confirmConfigKeys(info, into: &state)
    }

    // Working indicator from the authoritative `running` flag — except while a slash exec
    // is outstanding (#36). An exec is NOT a turn (no `message.start`/`complete`, `running`
    // stays false), so taking `running` verbatim here would UNLOCK the composer mid-exec
    // and let a second command be submitted whose state the first exec's terminal action
    // would then tear down. The exec's own terminal action clears the flag and the lock.
    let running = response.running ?? false
    state.isSending = running || state.slashExecInFlight

    if Self.isServerRequestWire(contract: state.desktopContract, response: response) {
      // v7: the server's `open_requests` is the authoritative list of open prompts, whatever
      // `running` says — a `running == false` snapshot can still have a bridge parked on an
      // open request (desktop #83319), and a finished turn simply lists none. An armed
      // push-tap hint is consumed: the replay IS the recovered card (the real one), and a
      // replay without an approval means there is nothing to recover — no generic card.
      state.expectsPendingApproval = false
      reconcileServerRequests(with: response.openRequests, into: &state)
    } else {
      // Legacy (`desktop_contract < 7`): today's behaviour, byte for byte.
      // Push-tap approval recovery (#30 workaround): consume the one-shot hint here — every
      // open/foreground/cold-launch/reattach path funnels through this hydrate, so this is
      // the single synthesis point. Synthesize the generic card only when the authoritative
      // `running` says the agent is still blocked AND the socket didn't already deliver a
      // real blocking request. Not running → the approval resolved/denied/timed out while
      // we were detached → drop silently (no phantom card). Consuming the hint first means
      // a double hydrate of the same running turn can't synthesize twice.
      if state.expectsPendingApproval {
        state.expectsPendingApproval = false
        if running, state.pendingInteraction == nil {
          state.present(.approval(Self.recoveredApprovalRequest))
        }
      }
      // The inverse staleness rule: the authoritative "not running" means no approval can
      // be pending server-side (the server never ends a turn with one queued), so a card
      // still standing — e.g. a recovered card synthesized on an earlier hydrate, then
      // answered on another client while the socket was down and the turn ended — must be
      // dropped, or it would sit over a finished transcript locking the composer. (The
      // helper's hint-clear is a no-op here: the block above already consumed it.)
      if !running {
        clearStalePrompts(into: &state)
      }
    }

    // #26: when the hydrate reports a STILL-RUNNING turn, the agent is mid-turn and the
    // client's own live reasoning, tool and sealed-commentary rows are not in the server
    // payload (`SessionInflight` carries only the user prompt and the turn's streamed text as
    // one string — no reasoning, no tools, no segment boundaries). Capture those live rows
    // (in transcript order) BEFORE the wholesale replace so they survive the round-trip; we
    // re-append them after the authoritative history is rebuilt and restore their tracking ids
    // so subsequent `tool.*` / `reasoning.delta` events reconcile in place. A COMPLETED turn
    // (`running == false`) keeps the strict server-wins behavior: no preserved live rows leak
    // into a finished transcript.
    var preserved = running ? capturePreservedLiveRows(state) : PreservedLiveRows()
    let openReasoningID = state.reasoningRowID
    // A running turn's segment split by a steer is still open: its seal still repeats the text.
    let steerSealedTexts = running ? state.steerSealedTexts : []

    // Rebuild the transcript wholesale from the authoritative history (server wins).
    state.transcript = IdentifiedArrayOf(uniqueElements: reconstructTranscript(response.messages))
    state.streamingRowID = nil
    state.reasoningRowID = nil
    clearLiveRowTracking(into: &state)
    state.steerSealedTexts = steerSealedTexts
    reconcileHeldDrain(response, running: running, into: &state)

    // Seed the in-flight turn snapshot (lost when the agent process restarts — acceptable).
    // Use DETERMINISTIC, position-derived ids (same convention as `reconstructTranscript`) so
    // repeated hydrates of the same running turn yield byte-identical in-flight row ids — no
    // identity churn (a re-hydrate diffs the unchanged in-flight rows as a stable update, not a
    // delete/insert). Streaming is unaffected: `streamingRowID` still points at the seeded row,
    // so the next `message.delta` mutates it in place under the same id.
    var seededStreamingRow: ChatRow?
    var seedSlot = 0
    // Accepted steers (#26 rule): our held bubbles survive like sealed commentary, minus those
    // the history now carries as this turn's `display_kind: "steer"` rows. Every
    // `inflight.corrections` item with neither gets a bubble below, placed by its offset.
    let correctionPlan = Self.planCorrections(
      response: response, heldTexts: preserved.correctionTexts
    )
    var unmatchedPersisted = correctionPlan.persisted
    preserved.dropCorrections(persistedIn: &unmatchedPersisted)
    // A lost accept (the reply timed out or the socket dropped after the server took it): the
    // entry is still queued, but the turn already has it. Drop it, or it drains a second time.
    dropDeliveredQueuedEntries(correctionPlan.delivered, into: &state)
    if let inflight = response.inflight {
      // A turn Hermes started itself (#124: a process completion, a resumed turn) carries its
      // notice's model-facing text in `user`: seed the notice's status line, or nothing for a
      // `hidden` wake — never a user bubble. Desktop parity (`projection.inflight.display_kind`).
      let inflightNotice = SessionMessage(
        id: 0, role: "user", text: inflight.user,
        displayKind: inflight.displayKind, displayMetadata: inflight.displayMetadata
      )
      if !inflightNotice.isPainted {
        // Nothing to seed for the prompt.
      } else if let index = Self.persistedPromptIndex(in: response.messages, inflight: inflight) {
        // #150: the history already carries this turn's prompt (the gateway writes it at
        // submit, and mid-turn flushes add the turn's tool rounds after it). Seeding it again
        // would paint a second identical bubble, so the persisted row stands in for the seed.
        // Lacking a server stamp, it gets the seed's, so the finished turn's header still
        // knows when the turn started.
        let message = response.messages[index]
        if message.timestamp.map({ $0 <= 0 }) ?? true,
           let started = inflight.startedAt ?? anchorKey(state).flatMap({ chatSnapshot.turnAnchor($0) }),
           let id = reconstructTranscript(Array(response.messages[...index])).last?.id {
          state.transcript[id: id]?.timestamp = started
        }
      } else if inflightNotice.isTimelineNotice {
        let noticeKind = ChatRow.Kind.status(
          kind: ChatRow.Kind.noticeStatusKind, text: timelineNoticeText(inflightNotice)
        )
        state.transcript.append(ChatRow(
          id: ChatRow.deterministicID(
            sequenceIndex: state.transcript.count, role: noticeKind.role,
            kindDiscriminator: noticeKind.discriminator
          ),
          kind: noticeKind
        ))
      } else if let user = inflight.user?.nonEmpty {
        let userKind = ChatRow.Kind.message(role: .user, text: user, isComplete: true)
        // Stamped with the turn's start (the server's, else this client's persisted turn
        // anchor) so the finished turn's header can say how long it worked.
        let started = inflight.startedAt ?? anchorKey(state).flatMap { chatSnapshot.turnAnchor($0) }
        state.transcript.append(ChatRow(
          id: ChatRow.deterministicID(
            sequenceIndex: state.transcript.count, role: userKind.role,
            kindDiscriminator: userKind.discriminator
          ),
          kind: userKind,
          timestamp: started
        ))
      }
      // Seed the streaming row eagerly when the turn is still streaming so the next
      // `message.delta` reuses it (avoids a duplicate from the lazy first-delta path). Its text
      // is what streamed AFTER the preserved sealed segments — `inflight.assistant` never resets
      // at a seal, so the sealed commentary is stripped off its front. It goes back into the
      // client's streaming row's slot; with none, an agent that seals its segments has only
      // the newest one left unsealed (after every preserved row — and when it is empty, the
      // next delta opens it there lazily), while an older agent's unsegmented text keeps its
      // place right after the prompt.
      let sealedTexts = preserved.sealedTexts
      let fullAssistant = inflight.assistant ?? ""
      var assistant = Self.textAfterSealedSegments(fullAssistant, sealed: sealedTexts)
      let followsSeal = !sealedTexts.isEmpty || !preserved.correctionTexts.isEmpty
      seedSlot = preserved.streamingSlot ?? (followsSeal ? preserved.rows.count : 0)
      // The one placement rule (desktop's `correction_offsets` split): each unheld steer with
      // an offset seals the unsealed output streamed before it, then its bubble, all in the
      // seed's slot; the rest seeds. Offsets index the whole `assistant`, the seed holds its
      // tail, so they are shifted by what the held seals already cover.
      var splitConsumedAll = false
      if !correctionPlan.placed.isEmpty {
        let base = fullAssistant.unicodeScalars.count - assistant.unicodeScalars.count
        let split = splitAtCorrections(
          assistant, corrections: correctionPlan.placed.map { ($0.text, max(0, $0.offset - base)) },
          firstIndex: state.transcript.count + seedSlot, taken: preserved.rows.map(\.row.id)
        )
        assistant = split.tail
        // The open segment's seal will repeat what the split sealed above the bubbles.
        state.steerSealedTexts += split.rows.compactMap { tracking, row in
          guard case .commentary = tracking, case let .message(_, text, _) = row.kind else { return nil }
          return text
        }
        preserved.rows.insert(contentsOf: split.rows, at: seedSlot)
        seedSlot += split.rows.count
        // Nothing streamed after the last bubble yet: the next delta opens the row below it.
        splitConsumedAll = assistant.isEmpty
      }
      if inflight.streaming == true || !assistant.isEmpty, !splitConsumedAll,
         !(followsSeal && assistant.isEmpty && preserved.streamingSlot == nil) {
        let assistantKind = ChatRow.Kind.message(role: .assistant, text: assistant, isComplete: false)
        // Keyed on the seed's final position (after the preserved rows ahead of its slot): an
        // earlier hydrate's seed, sealed since into preserved commentary, keeps the id of ITS
        // position, so a seed keyed on the bare history count would reuse it. Still-taken
        // ids fall back to a fresh one.
        var id = ChatRow.deterministicID(
          sequenceIndex: state.transcript.count + seedSlot, role: assistantKind.role,
          kindDiscriminator: assistantKind.discriminator
        )
        if state.transcript[id: id] != nil || preserved.rows.contains(where: { $0.row.id == id }) {
          id = uuid()
        }
        seededStreamingRow = ChatRow(id: id, kind: assistantKind)
        state.streamingRowID = id
      }
    }

    restorePreservedLiveRows(
      preserved.rows, seed: seededStreamingRow, slot: seedSlot, openReasoningID: openReasoningID,
      into: &state
    )
    // Unheld steers without usable offsets follow the live output, desktop's fallback order.
    for text in correctionPlan.trailing {
      appendCorrectionRow(text, into: &state)
    }

    // Reconcile the live turn elapsed timer from the client-persisted turn-start anchor
    // against the authoritative `running` flag. `running` decides *whether* the timer runs;
    // the anchor only supplies the *start instant*. A `!running` + stale anchor must DISCARD
    // the anchor (no phantom timer); a `running` turn resumes the tick seeded at the elapsed
    // offset rather than restarting at 0.
    let timerEffect = reconcileTurnTimer(running: running, into: &state)

    // After the timer reconcile: it settles `isTurnLive`, which decides whether the newest
    // turn already has a (countable) final reply.
    rebaseSpokenAnchor(
      isFirstHydrate: isFirstHydrate, wasReplyPending: wasReplyPending, into: &state
    )
    repointPlaybackAfterRebuild(playbackTurn: playbackTurn, into: &state)

    // Server wins: a wholesale transcript replace resets the client-side window to the bottom
    // (newest) so the chat opens/re-hydrates parked at the latest rows, discarding any prior
    // scroll-up that revealed older history. Computed after every append above (inflight +
    // preserved live rows) so the count is final.
    state.windowStart = State.bottomWindowStart(count: state.transcript.count)

    // Fold choices are ordinal-keyed, so they survive the id rewrite above untouched; only
    // choices on turns the rebuilt history no longer has (`/undo`) are dropped, so they can't
    // latch onto the next turn that reuses the ordinal.
    state.fold.prune(turnCount: state.transcript.count(where: State.isUserMessage))

    // Persist the freshly-hydrated, server-authoritative state back to the cache so the next
    // cold open paints from it (debounced — coalesces with any immediately-following deltas).
    let persist = debouncedPersist()

    // Tell the list this session's authoritative working state so its row glow reconciles
    // immediately (event-driven), without waiting for the next poll. Server-confirmed: the
    // `running` flag is straight from `session.resume`.
    let runningEffect = runningChanged(running, state)

    // One-shot slash-command catalog fetch now the hydrate reached ready (#36). Gated: only
    // when not yet loaded and the capability wasn't ruled out — a transient failure left the
    // catalog `nil`, making this next hydrate the natural retry point.
    let catalogEffect = commandCatalogEffect(state, sessionID: response.sessionID)

    // A hydrate confirming idle is a drain edge (#66): it covers `.gatewayClosed`
    // finalization (no `message.complete` ever arrives on a socket drop — the reconnect
    // hydrate is what learns the turn ended), the post-slash refresh, and plain
    // foreground/reattach. Preconditions all live in `drainQueueIfReady` — a running turn,
    // a standing card, or a parked queue make this a no-op. Evaluated after the wholesale
    // rebuild so the drained entry's echo row lands after the authoritative history.
    let drainEffect = drainQueueIfReady(into: &state)

    // Pull usage on-demand only when the response didn't carry it (older agents) — mirrors
    // the prior resume behavior so the gauge isn't blank until the next turn.
    if state.usage == nil {
      return .merge(
        fetchUsage(sessionID: response.sessionID, profile: state.profileName), persist, timerEffect, runningEffect,
        catalogEffect, drainEffect, readApprovalMode(state)
      )
    }
    return .merge(persist, timerEffect, runningEffect, catalogEffect, drainEffect, readApprovalMode(state))
  }

  /// A running hydrate's (#26) client-only live rows, in transcript order.
  private struct PreservedLiveRows {
    enum Tracking {
      /// A tool row keyed by its `tool_id` in `toolRowIDs`.
      case tool(key: String)
      /// A reasoning burst (`liveReasoningRowIDs`).
      case reasoning
      /// A sealed interim segment (`liveCommentaryRowIDs`).
      case commentary
      /// An accepted steer's user bubble (`liveCorrectionRowIDs`).
      case correction
    }

    var rows: [(tracking: Tracking, row: ChatRow)] = []
    /// Where the client's streaming row sat among `rows` (how many precede it), so the
    /// re-seeded streaming row goes back there.
    var streamingSlot: Int?

    /// Drop the held steer bubbles the history now carries (consuming each match once),
    /// keeping `streamingSlot` on the same row.
    mutating func dropCorrections(persistedIn persisted: inout [String]) {
      var kept: [(tracking: Tracking, row: ChatRow)] = []
      var slot = streamingSlot
      for (index, entry) in rows.enumerated() {
        if case .correction = entry.tracking, case let .message(_, text, _) = entry.row.kind,
           let match = persisted.firstIndex(of: ChatFeature.normalizedText(text)) {
          persisted.remove(at: match)
          if let current = slot, index < streamingSlot ?? 0 { slot = current - 1 }
          continue
        }
        kept.append(entry)
      }
      rows = kept
      streamingSlot = slot
    }

    /// The accepted steers' texts, in order.
    var correctionTexts: [String] {
      rows.compactMap { tracking, row in
        guard case .correction = tracking, case let .message(_, text, _) = row.kind else { return nil }
        return text
      }
    }

    /// The sealed commentary texts, in order.
    var sealedTexts: [String] {
      rows.compactMap { tracking, row in
        guard case .commentary = tracking, case let .message(_, text, _) = row.kind else { return nil }
        return text
      }
    }
  }

  /// The live tool, reasoning and sealed-commentary rows the server's running-turn payload
  /// lacks, captured BEFORE the wholesale replace.
  private func capturePreservedLiveRows(_ state: State) -> PreservedLiveRows {
    var preserved = PreservedLiveRows()
    let toolKeys = Dictionary(state.toolRowIDs.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
    for row in state.transcript {
      if row.id == state.streamingRowID { preserved.streamingSlot = preserved.rows.count }
      if let key = toolKeys[row.id] {
        preserved.rows.append((.tool(key: key), row))
      } else if state.liveReasoningRowIDs.contains(row.id) {
        preserved.rows.append((.reasoning, row))
      } else if state.liveCommentaryRowIDs.contains(row.id) {
        preserved.rows.append((.commentary, row))
      } else if state.liveCorrectionRowIDs.contains(row.id) {
        preserved.rows.append((.correction, row))
      }
    }
    return preserved
  }

  /// #26: re-append the preserved live rows (in their original transcript order) after the
  /// rebuilt history + seeded user row, with the seeded streaming row (`seed`) back in its
  /// `slot`. Restores `toolRowIDs` so a later `tool.complete` for the same tool key reconciles
  /// the same row in place, `liveReasoningRowIDs` / `liveCommentaryRowIDs` so the NEXT running
  /// hydrate preserves them again (never dropped, never duplicated), and `reasoningRowID`
  /// (open burst only) so the next `reasoning.delta` keeps extending it. Keeps the ORIGINAL
  /// row ids (the rows already exist client-side under those ids) — no UUID churn, no diff
  /// delete/insert.
  private func restorePreservedLiveRows(
    _ rows: [(tracking: PreservedLiveRows.Tracking, row: ChatRow)], seed: ChatRow?, slot: Int,
    openReasoningID: ChatRow.ID?, into state: inout State
  ) {
    var seed = seed
    for (index, (tracking, row)) in rows.enumerated() {
      if index == slot, let seeded = seed {
        state.transcript.append(seeded)
        seed = nil
      }
      guard state.transcript[id: row.id] == nil else { continue }
      state.transcript.append(row)
      switch tracking {
      case let .tool(key):
        state.toolRowIDs[key] = row.id
      case .reasoning:
        state.liveReasoningRowIDs.insert(row.id)
        if row.id == openReasoningID { state.reasoningRowID = row.id }
      case .commentary:
        state.liveCommentaryRowIDs.insert(row.id)
      case .correction:
        state.liveCorrectionRowIDs.insert(row.id)
      }
    }
    if let seed { state.transcript.append(seed) }
  }

  /// Whether a chat opened by id, and not hydrated yet, is not where it was asked for: the profile
  /// does not have the session, or there is no such profile.
  private static func isNotFoundByID(_ error: GatewayError, _ state: State) -> Bool {
    state.isOpenedByID && !state.hasHydrated
      && (error.isSessionNotFound || error.isProfileNotFound)
  }

  /// The not-found/degrade/reconnect handling shared by a plain `session.activate` or
  /// `session.resume` hydrate failure AND — after review finding 1's resume probe comes back
  /// empty — a confirmed-unpersisted branch. Unchanged from before the probe was introduced:
  /// a standing `branchSeed` replays the seeded `session.create`; otherwise an unpersisted
  /// branch or an old agent's unknown `session.activate` degrades to a bannered fresh create;
  /// `.disconnected`/`.timedOut` get transport-symptom handling (banner-less reconnect/retry);
  /// anything else surfaces the error banner.
  private func handleActivateFailure(_ error: GatewayError, into state: inout State) -> Effect<Action> {
    // An unpersisted branch (#34) answering "session not found" means the server REAPED
    // the never-prompted live session (detached socket past the ~20s orphan grace —
    // routine on background→foreground). The seed is only gone SERVER-side; the client
    // still holds it in `branchSeed`, so replay the SEEDED `session.create` (messages +
    // parent_session_id), rebuilding the branch wholesale (context + nesting) instead of
    // degrading to a bare session under the still-painted seed. One replay per hydrate
    // (`hasReplayedBranchSeed`); a replay that fails — or a server that keeps answering
    // not-found — degrades to the bannered fresh create below. Recovery keys on the
    // DURABLE `branchSeed`, never the transient `attachLiveSessionID`: an interrupted
    // replay (socket drop while the seeded create was in flight) has already nilled the
    // attach redirect, and the post-reconnect hydrate's not-found on the row-less stored
    // id must still replay the seed rather than silently swap in a bare session.
    if error.isSessionNotFound,
       let seed = state.branchSeed, !state.hasReplayedBranchSeed {
      state.status = .reconnecting
      state.liveSessionID = nil
      state.attachLiveSessionID = nil // re-armed by the replay's fresh live id
      state.hasRequestedSession = true // the replayed create is the in-flight request
      state.hasReplayedBranchSeed = true
      return replayBranchSeed(seed, profile: state.profileName)
    }
    // A push or widget tap named this session and the server never had it here, nor in the list's
    // profile (`fallbackProfileName`): it was deleted, or it lives in another profile. A new
    // session in its place would only hide that. The socket is fine, so the chat stays connected
    // without a session (nothing can be sent), and the next foreground asks again.
    if Self.isNotFoundByID(error, state) {
      state.status = .ready
      state.liveSessionID = nil
      state.wasNotFound = true
      state.errorBanner = Self.sessionNotFoundMessage
      return .none
    }
    // A real server "session not found" from the foreground `session.resume` is NOT a
    // benign socket drop: the stored id the agent had is gone (e.g. it expired/rebuilt).
    // Don't leave a stale `liveSessionID` standing (the next prompt.submit would fail too) —
    // recreate a fresh session so the chat can keep sending (#17). Keep the cached paint.
    // For an unpersisted branch (#34) that CAN'T seed-replay (no seed carried, or the
    // one replay already failed to stick) — and for an old agent whose
    // `session.activate` is unknown (`-32601`, it ignored the seed params anyway) —
    // degrade to the same fresh create, but NEVER silently: the on-screen seeded
    // message is not in the fresh session's context, and the user must know before
    // asking follow-ups about it. The branch bookkeeping must not stick to the fresh
    // session either way.
    if error.isSessionNotFound || (state.attachLiveSessionID != nil && error.isUnknownMethod) {
      // A standing seed counts as branch bookkeeping even when the attach redirect
      // was already consumed (interrupted replay): degrading past it must banner
      // AND drop the seed, or it would dangle on the fresh plain session and later
      // mis-arm attach-by-live-id via `liveSessionIDRefreshed`.
      if state.attachLiveSessionID != nil || state.branchSeed != nil {
        state.errorBanner = "Couldn’t restore the branch — starting a fresh chat."
        state.branchSeed = nil
      }
      state.status = .reconnecting
      state.liveSessionID = nil
      state.attachLiveSessionID = nil
      state.hasRequestedSession = true // createSession is the in-flight request
      return createSession(profile: state.profileName)
    }
    // Offline / connection error: keep the cached instant-paint on screen (never blank
    // it) and show a subtle reconnecting status. The cached rows stay until a successful
    // resume replaces them wholesale.
    state.status = .reconnecting
    // `.disconnected` is never the lone symptom: the connection teardown that resumed
    // this RPC with `.disconnected` also finishes the event stream, so a companion
    // `.gatewayClosed` — with its escalating backoff — follows on its own. Redialing
    // here would defeat that backoff (a crash-looping server that drops on
    // `session.resume` would reconnect in a zero-delay storm) and would be actively
    // wrong when the socket effect was deliberately cancelled. Status-only; banner-less
    // (a banner would linger past the reconnect).
    if error.isDisconnected { return .none }
    // The hydrate RPC `.timedOut` over a stale-`.ready` socket after suspension/NAT
    // rebind: a HALF-OPEN socket may not surface `.gatewayClosed` for minutes, so we
    // must schedule the redial OURSELVES rather than strand the chat in `.reconnecting`
    // with no reconnect pending. Two guards keep this from killing a healthy socket:
    // - during the re-auth pause do nothing (a redial would waste a single-use
    //   ws-ticket; `.resumeAfterReauth` owns the reconnect), and
    // - a timeout over a live-but-SLOW socket (huge history, busy gateway) is
    //   indistinguishable from half-open, so the first timeout retries the hydrate once
    //   over the SAME socket instead of killing a possibly-streaming connection; only a
    //   second consecutive timeout concludes half-open and redials. (Trade-off: a truly
    //   half-open socket takes two request timeouts before the redial — accepted, since
    //   repeatedly killing a demonstrably-alive streaming socket mid-turn is worse.)
    // `connect` is cancellable on `CancelID.socket` with `cancelInFlight: true`, so a
    // concurrent `.gatewayClosed` backoff dial is safe (last dial wins); cancel any
    // pending backoff tick so it can't later redial over the fresh socket. Reset
    // `hasRequestedSession` so the fresh `.ready` actually re-hydrates. Banner-less —
    // a timeout is a transport symptom, not a server verdict; only a real
    // protocol/server error gets a banner.
    if error.isTimedOut {
      guard !state.awaitingReauth else { return .none }
      if !state.hydrateRetriedAfterTimeout, let live = state.attachLiveSessionID {
        // Unpersisted branch (#34): the same-socket retry re-attaches by live id.
        state.hydrateRetriedAfterTimeout = true
        return attachLive(sessionID: live, profile: state.profileName)
      }
      if !state.hydrateRetriedAfterTimeout, let sessionID = state.sessionKey {
        state.hydrateRetriedAfterTimeout = true
        return hydrate(sessionID: sessionID, profile: state.profileName)
      }
      state.hydrateRetriedAfterTimeout = false
      state.hasRequestedSession = false
      return .merge(
        .cancel(id: CancelID.reconnect),
        connect(state.connection)
      )
    }
    state.errorBanner = error.message
    return .none
  }

  /// Reconcile the live turn elapsed timer on hydrate from the persisted turn-start anchor
  /// and the authoritative `running` flag (`reconcileTimer`):
  ///   - `.running(elapsed:)` → mark the turn live, seed `turnSeconds` to the elapsed offset
  ///     and resume the `continuousClock` tick from there (no row is created — the timer is
  ///     turn-level state);
  ///   - `.frozen` → no live tick; **discard** the stale anchor so it can't resurrect a
  ///     phantom timer;
  ///   - `.none` → no in-flight turn; nothing to do.
  /// A non-running verdict also clears the transient turn label/status.
  private func reconcileTurnTimer(running: Bool, into state: inout State) -> Effect<Action> {
    // Read the anchor under the same key the submit path wrote it (`storedSessionID ??
    // liveSessionID`), NOT `response.sessionID` (the live id) — they differ for a resumed
    // session keyed by its stored id.
    let anchor = anchorKey(state).flatMap { chatSnapshot.turnAnchor($0) }
    switch reconcileTimer(running: running, anchor: anchor, now: now) {
    case let .running(elapsed):
      state.isTurnLive = true
      state.turnSeconds = Int(elapsed)
      // Resume the tick (seeded `turnSeconds` continues incrementing from `elapsed`).
      return startTurnTimer()
    case .frozen:
      // Stale anchor on a stopped turn — discard it so it never starts a phantom timer.
      clearTurnState(into: &state)
      return clearTurnAnchor(state)
    case .none:
      clearTurnState(into: &state)
      return .none
    }
  }

  /// Forget which rows are the turn's live tool / reasoning / commentary rows — they are
  /// history now, so a later running hydrate (#26) must not re-append them next to their
  /// cooked history rows.
  private func clearLiveRowTracking(into state: inout State) {
    state.toolRowIDs = [:]
    state.liveReasoningRowIDs = []
    state.liveCommentaryRowIDs = []
    state.liveCorrectionRowIDs = []
    state.steerSealedTexts = []
  }

  /// The authoritative "not running" verdict: no live turn, no timer, no label/status.
  private func clearTurnState(into state: inout State) {
    state.isTurnLive = false
    state.turnSeconds = 0
    state.turnActivityLabel = nil
    state.turnStatus = nil
  }

  /// Pull current context-window usage right after a session resolves. `session.info` /
  /// `message.complete` only deliver usage mid/after a turn, so a resumed session would
  /// otherwise show a blank gauge until the next reply. The gateway's on-demand
  /// `session.usage` RPC returns the same `Usage` shape (mirrors the TUI's `/usage`). Old
  /// agents lacking the method answer `-32601` → ignored (gauge stays hidden); other errors
  /// are transient and the value still arrives on the next `message.complete`.
  private func fetchUsage(sessionID: String, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      do {
        let result = try await gateway.send(
          "session.usage", GatewayParams.session("session.usage", sessionID: sessionID, profile: profile)
        )
        if let usage = result.decoded(Usage.self) {
          await send(.usageResponse(usage))
        }
      } catch let error as GatewayError where error.isUnknownMethod {
        // Agent too old to support session.usage — leave the gauge hidden.
      } catch {
        // Transient failure; usage will still arrive on the next message.complete.
      }
    }
  }

  // MARK: - Slash-command catalog (#36)

  /// The one-shot `commands.catalog` fetch when it's due — not yet loaded and the
  /// capability not ruled out — or `.none`, so repeated hydrates never refetch a loaded
  /// catalog and never poke an agent that already answered `-32601`. The fetch follows
  /// the `model.options` convention (a discrete one-shot `gateway.send`), capability-gated
  /// the attach way: `-32601` flips `commandsUnsupported`; any other failure is silent —
  /// the catalog stays `nil` and the next hydrate naturally retries.
  ///
  /// A nil `sessionID` is a new chat's open-time fetch (r11): no session exists yet, so it goes
  /// out session-less (profile-scoped). `advancesFirstSend` (the first send of a command-shaped
  /// draft) reports `.firstSendAdvance` once the fetch is over, whatever its outcome — the
  /// draft then routes by whatever catalog there is.
  private func commandCatalogEffect(
    _ state: State, sessionID: String?, advancesFirstSend: Bool = false
  ) -> Effect<Action> {
    guard state.commandCatalog == nil, !state.commandsUnsupported else {
      return advancesFirstSend ? .send(.firstSendAdvance) : .none
    }
    let profile = state.profileName
    let params = sessionID.map {
      GatewayParams.session("commands.catalog", sessionID: $0, profile: profile)
    } ?? GatewayParams.sessionless("commands.catalog", profile: profile)
    return .run { [gateway] send in
      do {
        let result = try await gateway.send("commands.catalog", params)
        // The lenient decode never throws, so an arbitrary/garbage payload surfaces as an
        // EMPTY catalog — as useless as none. Don't latch it: leave the state `nil`
        // (suggestions are empty either way) so a later hydrate can still recover.
        if let catalog = result.decoded(CommandCatalog.self), !catalog.commands.isEmpty {
          await send(.commandCatalogLoaded(catalog))
        }
      } catch let error as GatewayError where error.isUnknownMethod {
        await send(.commandsUnsupportedDetected)
      } catch {
        // Transient failure: silent — the catalog stays `nil`; the next hydrate retries.
      }
      if advancesFirstSend { await send(.firstSendAdvance) }
    }
  }

  /// The server-authoritative refresh after a slash command completes (#36): the same
  /// `session.resume` round-trip the hydrate uses, applied in full via `applyActivate` —
  /// model/reasoning/usage AND the transcript. A slash command can change either: `/model`
  /// swaps the chip, `/compress` shrinks the context pill AND rewrites history, `/undo`
  /// rewinds it, `/retry` truncates it. (The ephemeral `commandOutput` rows are preserved
  /// by the `.slashHistoryRefreshed` reducer case, so the output survives the replace.)
  ///
  /// Shares `CancelID.hydrate` so only ONE hydrate is ever outstanding — this refresh and
  /// a `.foreground`/`.reattached` hydrate must not race to reduce stale payloads.
  /// Failure is silent by design: the next real hydrate reconciles.
  private func refreshAfterSlashCommand(sessionID: String, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      let params = GatewayParams.session("session.resume", sessionID: sessionID, profile: profile)
      guard
        let result = try? await gateway.send("session.resume", params),
        let response = result.decoded(ActivateResponse.self), !response.sessionID.isEmpty
      else { return }
      await send(.slashHistoryRefreshed(response))
    }
    .cancellable(id: CancelID.hydrate, cancelInFlight: true)
  }

  /// Append one ephemeral `commandOutput` row, keeping the bottom window pinned like a
  /// streaming append (a scrolled-up user is never yanked).
  private func appendCommandOutput(_ text: String, into state: inout State) {
    let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
    // Strip ANSI/VT100 escapes (#36 follow-up): slash output/warnings/notices are formatted
    // for a terminal and render as literal garbage on mobile. This is the single chokepoint
    // for every ephemeral `commandOutput` row (`.slashCommandOutput`, `.slashCommandNotice`,
    // and the prefill notice), so nothing terminal-formatted leaks into the transcript.
    state.transcript.append(ChatRow(id: uuid(), kind: .commandOutput(text: text.strippingANSI)))
    maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
  }

  /// Shared terminal tail for the slash-exec pipeline's completion actions
  /// (`.slashCommandOutput` / `.slashCommandPrefill` / `.slashCommandFailed`). The exec
  /// round-trip is over: release the mid-exec composer lock (a hydrate may now set
  /// `isSending` from the authoritative `running` again). Then — UNLESS a REAL server turn
  /// began while the exec was in flight (`message.start` set `isTurnLive` + `isSending`),
  /// in which case the lock and running state belong to that turn's own lifecycle and
  /// `runningChanged` must stay server-confirmed — end the client-side "turn": no server
  /// event follows an exec-style command, so emit `runningChanged(false)` like
  /// `.promptSubmitFailed` does (tearing down a DETACHED slot waiting on the turn; harmless
  /// to the list glow, which only lights on `message.start`). When `refresh` is true and a
  /// live session exists, also fire the full server-authoritative `refreshAfterSlashCommand`
  /// hydrate (output/prefill land history changes; a failure passes `refresh: false`).
  private func finishSlashExec(refresh: Bool, into state: inout State) -> Effect<Action> {
    state.slashExecInFlight = false
    // A drained slash entry that reached its own terminal is consumed (#66) — a FAILED
    // exec was already re-parked by `.slashCommandFailed` before this ran, so this only
    // ever clears a successfully-executed entry. The queue itself drains on the refresh
    // hydrate (`applyActivate`) rather than here, so the post-command refresh isn't
    // clobbered by an immediately-started queued turn; the no-refresh path (a failure)
    // is parked anyway.
    clearDrainingEntry(into: &state)
    guard !state.isTurnLive else { return .none }
    state.isSending = false
    guard refresh, let sessionID = state.liveSessionID else { return runningChanged(false, state) }
    return .merge(
      runningChanged(false, state),
      refreshAfterSlashCommand(sessionID: sessionID, profile: state.profileName)
    )
  }


  // MARK: - Draft submission (shared by composer submit and queue drain, #66)

  /// The ONE submit pipeline for a full draft (text + staged attachments): attachment
  /// upload → degenerate-slash guard → compress family → slash pipeline → plain
  /// `prompt.submit`, all with the #17 session-not-found heal. Called with
  /// `fromQueue: false` from `.composerSubmitted`'s idle path (byte-identical to the
  /// pre-#66 inline behavior) and with `fromQueue: true` by `drainQueueIfReady` for a
  /// queued entry — which must NOT touch the live composer (`state.composerText` /
  /// `state.attachments` belong to whatever the user is typing NOW), and which records
  /// the optimistic echo row in `drainingRowID` so a failed drain can take it back out.
  private func submitDraft(
    text: String, attachments: [ComposerAttachment], fromQueue: Bool,
    sessionID: String, state: inout State
  ) -> Effect<Action> {
    // With attachments we must upload bytes first (iOS shares no FS with the agent),
    // then submit — so the composer path keeps the composer/attachments until success and
    // only echoes the user row once the upload+submit lands (a failed upload mustn't lose
    // the input); a drained entry instead rides `drainingEntry` for the same guarantee.
    if !attachments.isEmpty {
      state.errorBanner = nil
      state.isSending = true
      if !fromQueue {
        for index in state.attachments.indices { state.attachments[index].uploadState = .uploading }
      }
      // Anchor the turn start so a hydrate while it runs resumes the elapsed timer.
      let anchor = setTurnAnchor(state)
      let heal = state.healTarget
      // Read-aloud barge-in latch (#74): taken by every regular submit (composer and drain).
      let interrupted = takeReadAloudInterruption(&state)
      let submissionID = mintSubmissionID(state)
      return .merge(anchor, .run { [gateway, uuid] send in
        // The uploads + submit target the live id, which can be stale after a
        // background→foreground; self-heal the whole upload→submit sequence once on a
        // "session not found" by re-resuming for a fresh id and replaying (#17). The
        // uploads are idempotent (the agent re-stages the bytes against the fresh session).
        func runUploadAndSubmit(_ targetID: String) async throws {
          var refs: [String] = []
          for attachment in attachments {
            if let ref = try await uploadAttachment(
              attachment, sessionID: targetID, profile: heal.profile, gateway: gateway
            ) {
              refs.append(ref)
            }
          }
          // `@file:` refs (from file.attach) go on their own lines above the text;
          // image/pdf are picked up from session state by prompt.submit.
          let body = (refs + (text.isEmpty ? [] : [text])).joined(separator: "\n")
          _ = try await gateway.send(
            "prompt.submit",
            Self.promptSubmitParams(
              sessionID: targetID, profile: heal.profile, text: body, interrupted: interrupted,
              queued: fromQueue,
              submissionID: submissionID
            )
          )
        }
        do {
          // Stale live id: re-resume/recreate for a fresh one, apply it, replay the whole
          // upload→submit sequence once (uploads are idempotent).
          try await withSessionHeal(
            runUploadAndSubmit, sessionID: sessionID, heal: heal, isSubmit: true,
            gateway: gateway, send: send
          )
          // Echo images as thumbnails in the bubble; non-image files (no thumbnail)
          // fall back to their names when there's no typed text.
          let images = attachments.filter { $0.kind == .image }.map(\.data)
          let nonImageNames = attachments.filter { $0.kind != .image }.map(\.filename)
          let display = text.isEmpty ? nonImageNames.joined(separator: ", ") : text
          await send(.attachmentsSubmitted(
            displayText: display, images: images, rowID: uuid(), fromQueue: fromQueue
          ))
        } catch let error as GatewayError {
          // An old agent without the byte-upload methods → gate the feature off.
          if error.isUnknownMethod {
            await send(.attachmentsUnsupportedDetected)
          } else {
            await send(.attachmentUploadFailed(message: error.message))
          }
        } catch {
          await send(.attachmentUploadFailed(message: GatewayError.disconnected.message))
        }
      })
    }

    // Slash-command branch (#36): a typed command executes through the gateway's
    // dedicated slash pipeline (`slash.exec`), never as plain prompt text — but ONLY
    // when the text is COMMAND-SHAPED (`SlashSuggestionFilter.isCommandShaped`, the
    // desktop's `SLASH_COMMAND_RE`) and the catalog actually loaded (backward-compat
    // guard: an old agent without `commands.catalog`, or one whose catalog never
    // arrived, falls through to the plain path byte-identical to today). A bare
    // `hasPrefix("/")` would swallow prose — `/tmp/agent.log look at this`,
    // `/Users/me/notes.md summarize`, `// TODO fix this` — fail it twice and DESTROY
    // the text (the composer is cleared here and the echoed row is local-only). The
    // shape rule is shared with the suggestion panel so the two always agree.
    //
    // Degenerate "/" or "/ <payload>" parses to an EMPTY name. The server would only
    // answer "empty command" after a doomed round-trip, so fail locally — and crucially
    // WITHOUT clearing the composer or echoing a row, or the payload after the slash
    // would be lost forever (desktop restores the draft for exactly this case,
    // `use-prompt-actions/slash.ts`). The drain pre-checks this before popping an entry,
    // so `fromQueue` can't reach it with `drainingEntry` standing.
    if SlashSuggestionFilter.isCommandShaped(text), state.commandCatalog != nil,
       parseSlashCommand(text).name.isEmpty {
      state.errorBanner = "Command failed: empty command"
      return .none
    }
    // The compress family (`/compress` + alias `/compact`) routes to the DEDICATED
    // `session.compress` gateway RPC — NEVER the generic `slash.exec` pipeline (desktop
    // parity: `use-prompt-actions/slash.ts`). This detection is BY CANONICAL INTENT — a
    // hardcoded `compressCommandNames` set matched on the parsed first token — and runs
    // BEFORE (and independent of) the `resolvesCommand`/canonicalization gate below,
    // because an OLDER agent's `commands.catalog` mislabels the alias (its `canon`
    // self-maps `/compact → /compact` instead of `→ /compress`): the client-side
    // canonicalization is then a no-op and the raw `/compact` would fall through
    // `slash.exec` to the isolated slash-worker subprocess whose registry can't resolve
    // the alias → "Unknown command: /compact". `session.compress` (a first-class RPC
    // since 2026-04-03) sidesteps the worker entirely, so it works version-independently.
    // Gated on a loaded catalog like the slash branch (a nil-catalog / `commandsUnsupported`
    // old agent keeps today's byte-identical plain `prompt.submit` path). The RAW typed
    // `/compress`/`/compact` is echoed as the user row; a typed argument becomes the
    // compression `focus_topic`.
    if SlashSuggestionFilter.isCommandShaped(text), state.commandCatalog != nil,
       compressCommandNames.contains(parseSlashCommand(text).name.lowercased()) {
      let rowID = uuid()
      let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
      state.transcript.append(ChatRow(
        id: rowID, kind: .message(role: .user, text: text, isComplete: true), timestamp: now
      ))
      maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
      if fromQueue { state.drainingRowID = rowID } else { state.composerText = "" }
      state.errorBanner = nil
      state.isSending = true
      state.slashExecInFlight = true
      let heal = state.healTarget
      let focusTopic = parseSlashCommand(text).arg
      return .run { [gateway] send in
        await executeCompress(
          focusTopic: focusTopic, sessionID: sessionID, heal: heal, gateway: gateway, send: send
        )
      }
    }
    // Take the slash pipeline ONLY when the command RESOLVES in the curated catalog (a
    // visible command/skill route or a known alias — `CommandCatalog.resolvesCommand`).
    // A manually-typed HIDDEN command (`/new`, `/quit`, `/branch`, `/yolo`, … — the
    // `mobileHiddenCommands` hide-list is applied at decode) or a genuinely-unknown one
    // would otherwise reach `slash.exec`, run in the isolated slash-worker subprocess,
    // and report FAKE success while this live session is untouched. Those fall through
    // to the plain `prompt.submit` path below — byte-identical to the old-agent /
    // nil-catalog backward-compat behavior (the LLM just sees the literal text). Skill
    // routes still resolve (they live in the catalog with `isSkill == true`), so they
    // exec. Staged attachments always take the plain path (they returned above). The
    // typed `/cmd` is echoed as a normal user row; no turn anchor is set (an exec is not
    // a turn — no `message.start` will follow, so a hydrate mid-exec must not resurrect a
    // phantom elapsed timer).
    if SlashSuggestionFilter.isCommandShaped(text),
       let catalog = state.commandCatalog,
       catalog.resolvesCommand(named: parseSlashCommand(text).name) {
      let rowID = uuid()
      let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
      state.transcript.append(ChatRow(
        id: rowID, kind: .message(role: .user, text: text, isComplete: true), timestamp: now
      ))
      maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
      if fromQueue { state.drainingRowID = rowID } else { state.composerText = "" }
      state.errorBanner = nil
      state.isSending = true
      state.slashExecInFlight = true
      let heal = state.healTarget
      // Resolve a typed ALIAS to its canonical name for the WIRE command only (#36
      // follow-up): the gateway's live handler recognizes only canonical names, so a
      // raw alias (`/compact`) would fall through to the isolated slash-worker and
      // report "Unknown command". The echoed user row above keeps the RAW typed text.
      let wireCommand = catalog.canonicalizedCommandText(text)
      let submissionID = mintSubmissionID(state)
      return .run { [gateway] send in
        var cursor = HealCursor(sessionID: sessionID, heal: heal)
        await executeSlashCommand(
          command: wireCommand, submissionID: submissionID, cursor: &cursor, gateway: gateway, send: send
        )
      }
    }

    let rowID = uuid()
    let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
    state.transcript.append(ChatRow(
      id: rowID, kind: .message(role: .user, text: text, isComplete: true), timestamp: now
    ))
    maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
    if fromQueue { state.drainingRowID = rowID } else { state.composerText = "" }
    state.errorBanner = nil
    state.isSending = true
    // Anchor the turn start so a hydrate while it runs resumes the elapsed timer.
    let anchor = setTurnAnchor(state)
    // prompt.submit acks fast (`{status:"streaming"}`); the turn streams via events,
    // so success does nothing here — only a thrown error (timeout / server / drop)
    // surfaces. Don't swallow it (Issue #6: a stuck server left the spinner hung). A stale
    // live id after background→foreground answers "session not found" — self-heal once by
    // re-resuming for a fresh id and replaying the submit (#17); `healTarget` carries the
    // branch (#34) and never-saved (#132) rules.
    let heal = state.healTarget
    // Read-aloud barge-in latch (#74): taken by every regular submit (composer and drain).
    let interrupted = takeReadAloudInterruption(&state)
    let submissionID = mintSubmissionID(state)
    let drained = fromQueue ? state.drainingEntry : nil
    return .merge(anchor, .run { [gateway] send in
      await submitPrompt(
        sessionID: sessionID, heal: heal, gateway: gateway, send: send
      ) { healedID in
        let receipt = try await gateway.send(
          "prompt.submit",
          Self.promptSubmitParams(
            sessionID: healedID, profile: heal.profile, text: text, interrupted: interrupted,
            queued: fromQueue,
            submissionID: submissionID
          )
        )
        // A `queued` receipt: the server admitted the drain but hasn't started it. On a
        // legacy host that means it was already running a turn (its own follow-up of an
        // undelivered steer, or a compression accept) and holds this one for the turn after;
        // a session-authority host answers `queued` to every admission. Either way the server
        // owns the entry now (`.drainedEntryHeld`).
        if let drained, receipt["status"]?.stringValue == "queued" {
          await send(.drainedEntryHeld(entry: drained, rowID: rowID))
        }
      }
    })
  }

  /// The params of every `prompt.submit` (both `submitDraft` builders, incl. the #17 heal
  /// replay, and the slash `send` directive). `interrupted: true` (#74 barge-in, v2026.7.30+; older agents ignore unknown
  /// keys) is added ONLY when set, so every other frame stays byte-identical to the legacy one.
  ///
  /// `submissionID` (#158) is the send's identity on a canonical session-authority host
  /// (`gateway.ready.session_authority: true`, Hermes v0.22.3+), which refuses an identityless
  /// submit with `invalid_params`. It is minted once per user send and reused by that send's
  /// heal replay. A legacy host rejects the key as an extra param, so it is set ONLY there.
  ///
  /// `queued: true` marks a QUEUE DRAIN (desktop `fromQueue`, v0.21.6+; older agents ignore it):
  /// the server's busy path must hold it for the next turn, never redirect or interrupt a live
  /// one. The drain can find the server already running a turn the client never started (an
  /// accepted steer the turn ended before delivering becomes the server's own next turn).
  /// Both contracts (legacy `PromptSubmitParams`, canonical `CanonicalSubmitParams`) accept it.
  ///
  /// `profile` (#212) is the slot's profile, threaded by the helper (`GatewayParams.session`).
  fileprivate static func promptSubmitParams(
    sessionID: String, profile: String?, text: String, interrupted: Bool, queued: Bool = false,
    submissionID: UUID? = nil
  ) -> JSONValue {
    var fields: [String: JSONValue] = ["text": .string(text)]
    if interrupted { fields["interrupted"] = .bool(true) }
    if queued { fields["queued"] = .bool(true) }
    if let submissionID { fields["submission_id"] = .string(submissionID.uuidString.lowercased()) }
    return GatewayParams.session("prompt.submit", sessionID: sessionID, profile: profile, fields)
  }

  /// A fresh `prompt.submit` identity for one user send, or nil on a legacy host (#158).
  private func mintSubmissionID(_ state: State) -> UUID? {
    state.isSessionAuthority ? uuid() : nil
  }

  // MARK: - Queue drain (#66)

  /// Attempt to fire the queue's head as the next turn. Called at every idle edge —
  /// `message.complete`, a `running == false` hydrate (`applyActivate`, which also covers
  /// `.gatewayClosed` finalization + reconnect and the post-slash refresh), and Send-now's
  /// deterministic re-check — with every precondition re-checked HERE so callers can
  /// attempt freely. Head-only, one turn per entry: the next entry waits for this turn's
  /// own completion. A parked queue drains only when Send-now armed the one-shot override.
  private func drainQueueIfReady(into state: inout State) -> Effect<Action> {
    // A replay fold (#98) replays the PAST: its `message.complete` / `request.cancel` /
    // Send-now `.error` must not fire a queued prompt against a turn the server may still
    // be running. The hydrate that follows every fold is the only trustworthy idle edge.
    // While the read itself is pending, a `prompt.submit` would attach the socket mid-read.
    guard !state.isFoldingReplay, !state.isReplayReadPending else { return .none }
    // A steer in flight holds the whole queue: firing the entry behind it first would reorder
    // the queue, and a `rejected` steer must still drain ahead of it.
    guard !state.queuedPrompts.isEmpty,
          state.drainingEntry == nil,
          state.heldDrain == nil,
          state.steeringEntryID == nil,
          !state.isSending, !state.slashExecInFlight,
          state.pendingInteraction == nil,
          !state.isBranching,
          state.status == .ready,
          let sessionID = state.liveSessionID
    else { return .none }
    guard !state.isQueueParked || state.sendNowArmed else { return .none }
    state.sendNowArmed = false
    state.isQueueParked = false
    var entry = state.queuedPrompts.removeFirst()
    // Enqueue already trims; re-trim so a panel-edited entry can't drift from submit's rule.
    entry.text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
    // Degenerate "/" or "/ <payload>" (the catalog can load AFTER enqueue, so the enqueue
    // check alone can't cover this): park it back with the same local error the composer
    // path shows, rather than burning a doomed round-trip or silently losing the payload.
    if entry.attachments.isEmpty, SlashSuggestionFilter.isCommandShaped(entry.text),
       state.commandCatalog != nil, parseSlashCommand(entry.text).name.isEmpty {
      state.queuedPrompts.insert(entry, at: 0)
      state.isQueueParked = true
      state.errorBanner = "Command failed: empty command"
      return .none
    }
    state.drainingEntry = entry
    return submitDraft(
      text: entry.text, attachments: entry.attachments, fromQueue: true,
      sessionID: sessionID, state: &state
    )
  }

  /// A drained entry's submit failed before demonstrably reaching the server (submit RPC
  /// error, upload failure, unsupported-attachments abort, slash failure — including an
  /// old agent's stray 4009 in the completion race): put it back at the HEAD, parked, and
  /// remove its optimistic echo row — a queued message is never silently lost, and its
  /// text must not show twice (bubble + panel).
  private func reparkDrainingEntry(into state: inout State) {
    guard let entry = state.drainingEntry else { return }
    state.drainingEntry = nil
    state.queuedPrompts.insert(entry, at: 0)
    state.isQueueParked = true
    if let rowID = state.drainingRowID {
      state.transcript.remove(id: rowID)
    }
    state.drainingRowID = nil
  }

  /// An accepted steer (desktop `sealAcceptedCorrection`): the live output already on screen
  /// is sealed above the correction (a non-empty streaming row completes and becomes live
  /// commentary, so later deltas open a new row below and a running hydrate keeps it), then
  /// the user's bubble is echoed. A reply the seal turns into a counted final reply is
  /// consumed: sealed commentary is never read aloud (#74).
  private func appendAcceptedSteer(_ text: String, into state: inout State) {
    let repliesBefore = state.completedReplyCount
    if let id = state.streamingRowID, case let .message(role, streamed, _) = state.transcript[id: id]?.kind {
      if streamed.trimmedNonEmpty == nil {
        state.transcript.remove(id: id)
      } else {
        state.transcript[id: id]?.kind = .message(role: role, text: streamed, isComplete: true)
        state.liveCommentaryRowIDs.insert(id)
        state.steerSealedTexts.append(streamed)
      }
    }
    state.streamingRowID = nil
    closeReasoningBurst(into: &state)
    let rowID = uuid()
    let wasAtBottomWindow = state.windowStart >= State.bottomWindowStart(count: state.transcript.count)
    state.transcript.append(ChatRow(
      id: rowID, kind: .message(role: .user, text: text, isComplete: true), timestamp: now
    ))
    state.liveCorrectionRowIDs.insert(rowID)
    maintainWindowAfterStreaming(wasAtBottomWindow: wasAtBottomWindow, into: &state)
    consumeRepliesFinishedSince(repliesBefore, into: &state)
  }

  /// A hydrate's steer bubble for a correction with no arrival offset, after the live output.
  /// Position-derived id (stable across repeated hydrates), tracked so the next running
  /// hydrate keeps it.
  private func appendCorrectionRow(_ text: String, into state: inout State) {
    let kind = ChatRow.Kind.message(role: .user, text: text, isComplete: true)
    var id = ChatRow.deterministicID(
      sequenceIndex: state.transcript.count, role: kind.role, kindDiscriminator: kind.discriminator
    )
    if state.transcript[id: id] != nil { id = uuid() }
    state.transcript.append(ChatRow(id: id, kind: kind))
    state.liveCorrectionRowIDs.insert(id)
  }

  /// Splits the unsealed in-flight text at each correction's offset (clamped, monotonic): the
  /// output before it becomes sealed commentary, then the correction's bubble. Returns those
  /// rows as #26 live rows (ids keyed on their final position from `firstIndex`, so a repeat
  /// hydrate, which then holds them, keeps the same ids) and the tail that seeds.
  private func splitAtCorrections(
    _ assistant: String, corrections: [(text: String, offset: Int)], firstIndex: Int,
    taken: [ChatRow.ID]
  ) -> (rows: [(tracking: PreservedLiveRows.Tracking, row: ChatRow)], tail: String) {
    var rows: [(tracking: PreservedLiveRows.Tracking, row: ChatRow)] = []
    func append(_ kind: ChatRow.Kind, _ tracking: PreservedLiveRows.Tracking) {
      var id = ChatRow.deterministicID(
        sequenceIndex: firstIndex + rows.count, role: kind.role, kindDiscriminator: kind.discriminator
      )
      if taken.contains(id) || rows.contains(where: { $0.row.id == id }) { id = uuid() }
      rows.append((tracking, ChatRow(id: id, kind: kind)))
    }
    // Offsets are Python `len` (code points), so slice on Unicode scalars.
    let scalars = Array(assistant.unicodeScalars)
    var cursor = 0
    for (text, offset) in corrections {
      let boundary = min(max(offset, cursor), scalars.count)
      let segment = String(String.UnicodeScalarView(scalars[cursor..<boundary]))
      if segment.trimmedNonEmpty != nil {
        append(.message(role: .assistant, text: segment, isComplete: true), .commentary)
      }
      cursor = boundary
      append(.message(role: .user, text: text, isComplete: true), .correction)
    }
    let tail = String(String(String.UnicodeScalarView(scalars[cursor...])).drop(while: \.isWhitespace))
    return (rows, tail)
  }

  /// Drops each queued entry this client tried to steer whose text the running turn already
  /// carries as an unheld correction (`delivered`, normalized), one entry per correction: the
  /// accept was lost (a timed-out reply, a dropped socket), so the entry would otherwise
  /// drain as a second delivery. An entry never steered is the user's next prompt and stays.
  private func dropDeliveredQueuedEntries(_ delivered: [String], into state: inout State) {
    state.steerAttemptedEntryIDs.formIntersection(state.queuedPrompts.map(\.id))
    let attempted = state.steerAttemptedEntryIDs
    var delivered = delivered
    state.queuedPrompts.removeAll { entry in
      // The entry still in flight too: the hydrate just gave it its bubble, so its accept,
      // finding no entry, adds none.
      guard attempted.contains(entry.id),
            let match = delivered.firstIndex(of: Self.normalizedText(entry.text))
      else { return false }
      delivered.remove(at: match)
      return true
    }
  }

  /// A held drain the server dropped before running it (a Stop, or an idle hydrate whose
  /// history doesn't end with it): back to the head of the panel, parked, echo row removed.
  private func reparkHeldDrain(into state: inout State) {
    guard let held = state.heldDrain else { return }
    state.heldDrain = nil
    state.queuedPrompts.insert(held.entry, at: 0)
    state.isQueueParked = true
    if let rowID = held.rowID { state.transcript.remove(id: rowID) }
  }

  /// A hydrate settles a held drain: a running turn whose `inflight.user` is it means it
  /// started; an idle snapshot means it either ran (the history's last user message) or was
  /// dropped (re-parked). A running turn that isn't it keeps it held.
  private func reconcileHeldDrain(
    _ response: ActivateResponse, running: Bool, into state: inout State
  ) {
    guard let held = state.heldDrain else { return }
    let text = Self.normalizedText(held.entry.text)
    if running {
      if response.inflight?.user.map(Self.normalizedText) == text { state.heldDrain = nil }
      return
    }
    let lastUser = response.messages.last { $0.role == "user" }?.displayText
    if lastUser.map(Self.normalizedText) == text {
      state.heldDrain = nil
    } else {
      reparkHeldDrain(into: &state)
    }
  }

  /// The drained entry's submit demonstrably reached the server (`message.start`, a turn
  /// terminal, `.attachmentsSubmitted`, or the slash exec's own terminal) — the entry is
  /// consumed and its echo row is now the turn's real user row.
  private func clearDrainingEntry(into state: inout State) {
    state.drainingEntry = nil
    state.drainingRowID = nil
  }

  // MARK: - Snapshot write-back

  /// Whether a gateway event changes the transcript / model / usage enough to warrant a
  /// snapshot refresh. (`.unknown`, blocking-request prompts, and bare status lines don't.)
  private func persistRelevant(_ event: GatewayEvent) -> Bool {
    switch event {
    case .messageStart, .messageDelta, .messageComplete, .messageInterim,
         .reasoningDelta, .reasoningAvailable,
         .toolStart, .toolComplete, .sessionInfo:
      return true
    case .spinnerFrame, .statusUpdate:
      // Turn-level transient state (`turnActivityLabel` / `turnStatus`) — never row data,
      // never persisted.
      return false
    case let .reviewSummary(text):
      // Blank text is dropped by the fold with zero state change — don't schedule a
      // pointless snapshot write for it.
      return Self.hasRenderableReviewText(text)
    case .ready, .error, .serverRequestFailed, .serverRequestsUnavailable, .authExpired, .connectionFailed,
         .approvalRequest, .serverRequest, .requestCancel, .clarifyRequest, .sudoRequest, .secretRequest,
         .unknown:
      return false
    }
  }

  /// Whether a `review.summary` payload has visible content. Whitespace-only text would
  /// render a blank status row, so the fold (drop the row) and `persistRelevant` (skip the
  /// snapshot write for a no-op fold) share this one check and can't drift.
  private static func hasRenderableReviewText(_ text: String) -> Bool {
    text.trimmedNonEmpty != nil
  }

  /// Debounced write-back trigger: coalesces a burst of streaming deltas into a single
  /// SQLite write `persistDebounce` after the last change (cancel-in-flight resets the timer).
  private func debouncedPersist() -> Effect<Action> {
    .run { [clock] send in
      try await clock.sleep(for: Self.persistDebounce)
      await send(.persistSnapshotTick)
    }
    .cancellable(id: CancelID.persist, cancelInFlight: true)
  }

  /// Persist the current chat as a non-authoritative snapshot (model / reasoning / usage +
  /// transcript rows). A no-op until we know the stored session id to key on. The store owns
  /// the single row-tail cap (`maxRowsPerSession`), so we pass the full transcript. Attachment
  /// image bytes never reach the cache: `ChatRow`'s `Codable` omits `attachmentImages` (so the
  /// store can't persist them even if we passed them through) — they can't be re-hydrated from
  /// the server and base64 blobs would bloat the cache. An `isUnpromptedNewChat` is skipped
  /// too: its key comes from a `session.create` handshake the server has no DB row for until
  /// the first prompt, so the row would be an empty cache entry for a session the list can
  /// never show and nothing prunes. So is a chat whose profile is still a guess (`isOpenedByID`):
  /// the cache is where the next push tap looks the profile up.
  ///
  /// The unsent composer text is saved with it (#183), but synchronously: a queued draft write
  /// could land after the clear of a send. The snapshot write is large, so it stays in an
  /// effect, and `unlessWiped` keeps one still in flight at sign-out from landing after the wipe.
  private func persistSnapshotNow(_ state: State) -> Effect<Action> {
    guard let id = state.chatID, !state.isUnpromptedNewChat else { return .none }
    saveDraft(state)
    guard !state.isOpenedByID || state.hasHydrated else { return .none }
    let snapshot = ChatSnapshot(
      model: state.model,
      reasoningEffort: state.reasoningEffort,
      usage: state.usage,
      updatedAt: now,
      rows: Array(state.transcript)
    )
    let wipeCount = chatSnapshot.wipeCount(id.serverID)
    return .run { [chatSnapshot] _ in
      chatSnapshot.unlessWiped(id.serverID, wipeCount) {
        chatSnapshot.saveSnapshot(id, snapshot)
      }
    }
  }

  // MARK: - Unsent draft (#183)

  /// Save the composer text as the session's draft (blank text removes it).
  private func saveDraft(_ state: State) {
    guard let id = state.draftID else { return }
    chatSnapshot.saveDraft(id, state.composerText, now)
  }

  /// A hydrate or a #17 heal gave the slot another id: what the composer holds goes under the
  /// new one and the old key is dropped. A blank composer has nothing to move, so a draft the
  /// new session already has comes into it — the next save would erase it otherwise. A `nil`
  /// side (a new chat's first create, an id dropped before a recreate) moves nothing.
  /// `AppFeature.moveChats(of:to:_:)` follows the same rule for a profile rename.
  private func moveDraft(from oldKey: String?, to newKey: String?, _ state: inout State) {
    guard let oldKey, newKey != nil, let id = state.chatID else { return }
    if !state.isComposerBlank {
      saveDraft(state)
    } else if let draft = chatSnapshot.loadDraft(id) {
      state.composerText = draft
    }
    chatSnapshot.deleteDraft(id.with(sessionID: oldKey))
  }

  /// The server has this chat in another profile than it was opened with. Its draft follows by the
  /// rule of `moveDraft`.
  private func moveToProfile(_ profileName: String, _ state: inout State) {
    let old = state.draftID
    state.profileName = profileName
    state.fallbackProfileName = nil
    guard let old, let id = state.draftID, old != id else { return }
    if !state.isComposerBlank {
      saveDraft(state)
    } else if let draft = chatSnapshot.loadDraft(id) {
      state.composerText = draft
    }
    chatSnapshot.deleteDraft(old)
  }

  // MARK: - Turn-start anchor (timer continuity)

  /// The key the turn-start anchor is stored under. Mirrors the snapshot key
  /// (`storedSessionID ?? liveSessionID`) so the anchor written on submit is read back by
  /// `hydrate` (which keys on the stored id) on the next open.
  private func anchorKey(_ state: State) -> ChatID? {
    state.chatID
  }

  /// Emit `delegate(.runningChanged)` for the session list so the row's working glow
  /// clears/sets INSTANTLY (event-driven) rather than waiting for the next poll. Keyed by the
  /// **stored** session id (`storedSessionID ?? liveSessionID`) since the list keys rows by
  /// the persisted id. A no-op until the session resolves (nothing to key on). Always
  /// server-confirmed (`message.start`/`complete`/`error` and the activate `running` flag) —
  /// never a cached guess.
  private func runningChanged(_ running: Bool, _ state: State) -> Effect<Action> {
    // A replay fold's (#98) past boundaries are not the present: the hydrate reports it.
    guard !state.isFoldingReplay, let key = anchorKey(state) else { return .none }
    return .send(.delegate(.runningChanged(sessionID: key, running: running)))
  }

  /// Persist the turn-start anchor (`@Dependency(\.date.now)`) so a later hydrate can
  /// reconcile the elapsed timer against the authoritative `running` flag. The anchor is
  /// **non-authoritative** — it only supplies the *start instant*; `running` decides whether
  /// the timer runs at all. Written on `prompt.submit`, reaffirmed on `message.start`.
  private func setTurnAnchor(_ state: State) -> Effect<Action> {
    // A replay fold (#98) writes once, for its last boundary (`applyEventReplayResult`).
    guard !state.isFoldingReplay, let key = anchorKey(state) else { return .none }
    return .run { [chatSnapshot, now] _ in
      chatSnapshot.setTurnAnchor(key, now)
    }
  }

  /// Drop the turn-start anchor at turn end (completion / error / interrupt) so a stopped
  /// turn never leaves a stale anchor that a later hydrate could mistake for a live timer.
  private func clearTurnAnchor(_ state: State) -> Effect<Action> {
    guard !state.isFoldingReplay, let key = anchorKey(state) else { return .none }
    return .run { [chatSnapshot] _ in
      chatSnapshot.clearTurnAnchor(key)
    }
  }

  /// Drop the rollback target for every key this authoritative `SessionInfo` carries: the chip
  /// now holds the server's own value, so the next pick captures it fresh instead of an older
  /// one. Keys the info omits keep their entry — an absent field preserves, it doesn't confirm.
  /// The sheet's current provider takes the info's `provider` with the model
  /// (`ModelPickerFeature.State.confirmModelPick`).
  /// A key still held as a first-send pending pick (r11) is not confirmed: the chip shows the
  /// pick, and the rollback entry is its target.
  private func confirmConfigKeys(_ info: SessionInfo, into state: inout State) {
    if info.model?.nonEmpty != nil, state.pendingModelPick == nil {
      state.pendingConfigRollback.removeValue(forKey: "model")
      state.modelPicker?.confirmModelPick(provider: info.provider)
    }
    if info.reasoningEffort?.nonEmpty != nil, state.pendingReasoningPick == nil {
      state.pendingConfigRollback.removeValue(forKey: "reasoning")
    }
  }

  /// Drop the previous `config.set` rejection when a new pick is made, so a successful retry
  /// isn't read under a stale failure (nothing else clears it: success has no action and
  /// `session.info` leaves the banner alone).
  private func clearConfigError(_ state: inout State) {
    state.errorBanner = nil
    state.modelPicker?.applyError = nil
  }

  /// A model row tapped in the picker (its `.modelSelected` delegate). `providerSlug` is the
  /// slug of the section the row was tapped in (nil when there is none).
  private func selectModel(_ model: String, providerSlug: String?, state: inout State) -> Effect<Action> {
    // Blocked mid-turn (server returns 4009); the picker disables selection too. Also while
    // the first send (r11) runs: a socket drop clears `isSending`, and a new pick would
    // supersede (cancel) the first send's own write, leaving its pipeline waiting forever.
    guard !state.isSending, state.firstSendPhase == nil else { return .none }
    guard let sessionID = state.liveSessionID else {
      // A new chat before its first send (r11): nothing to write to yet. Hold the pick —
      // the chip and the sheet show it now; the first send routes it right after the create.
      guard state.needsFirstCreate else { return .none }
      let previousModel = state.pendingConfigRollback["model"] ?? state.model
      state.pendingConfigRollback.updateValue(previousModel, forKey: "model")
      state.model = model
      _ = state.modelPicker?.applyOptimisticModelPick(providerSlug: providerSlug)
      clearConfigError(&state)
      state.pendingModelConfirmation = nil
      state.pendingModelPick = State.PendingModelPick(model: model, providerSlug: providerSlug)
      return .none
    }
    return routeModelPick(model, providerSlug: providerSlug, sessionID: sessionID, state: &state)
  }

  /// The model write itself — `selectModel`'s routing once a session exists, shared with the
  /// first send's pending pick (r11): `config.set` on a normal host, the fenced
  /// `session.mutate {operation: model}` on a session-authority host. `advancesFirstSend`
  /// reports `.firstSendAdvance` when the server accepted it; a failure or a
  /// `confirmation_required` lands on the usual rollback actions instead.
  private func routeModelPick(
    _ model: String, providerSlug: String?, sessionID: String, advancesFirstSend: Bool = false,
    state: inout State
  ) -> Effect<Action> {
    // Roll back to the last SERVER-confirmed value, not to a still-in-flight pick's.
    let previousModel = state.pendingConfigRollback["model"] ?? state.model
    state.pendingConfigRollback.updateValue(previousModel, forKey: "model")
    state.model = model // optimistic; reconciled by the next session.info
    // The sheet's current-row match is on (provider, model): move its provider with the pick
    // (rolled back with the model by `.configSetFailed`).
    let previousProvider = state.modelPicker?.applyOptimisticModelPick(providerSlug: providerSlug)
    clearConfigError(&state)
    // Desktop parity (`use-model-controls.ts`): the value carries the picker
    // section's provider slug so the gateway's model routing never guesses from
    // the model id alone. A nil slug (no section context) stays a bare model id —
    // the gateway's own detection ladder handles it exactly as before.
    let wireValue = providerSlug.map { "\(model) --provider \($0)" } ?? model
    // A confirmation token answers only the exact target it was issued for (#157).
    let pending = state.pendingModelConfirmation
    state.pendingModelConfirmation = nil
    if state.isSessionAuthority {
      let confirm = pending.flatMap { $0.model == model && $0.provider == providerSlug ? $0.token : nil }
      return mutateModel(
        model: model, providerSlug: providerSlug, confirm: confirm, wireValue: wireValue,
        previousValue: previousModel, previousProvider: previousProvider,
        sessionID: sessionID, fences: state.sessionFences, heal: state.healTarget,
        advancesFirstSend: advancesFirstSend
      )
    }
    return configSet(
      key: "model", value: wireValue, previousValue: previousModel,
      previousProvider: previousProvider, sessionID: sessionID, heal: state.healTarget,
      advancesFirstSend: advancesFirstSend
    )
  }

  /// Monotonic: an older receipt or event never moves the fences backwards.
  private func adoptFences(_ fences: SessionFences, into state: inout State) {
    guard let current = state.sessionFences else { state.sessionFences = fences; return }
    state.sessionFences = SessionFences(
      revision: max(current.revision, fences.revision),
      generation: max(current.generation, fences.generation)
    )
  }

  /// The model pick on a canonical session-authority host (#157): `config.set model` is refused
  /// there (`use_session_mutation_model`); the pick is the revision-fenced
  /// `session.mutate {operation: "model"}` Hermes Desktop sends. Missing fences (or a heal that
  /// swapped the live id) are read first with a message-less `session.resume`; a
  /// `revision_conflict` / `stale_generation` re-reads them and retries ONCE with a new request
  /// id. A guarded target (`confirmation_required`) rolls back and waits for an explicit
  /// re-pick. Failures share `.configSetFailed`'s rollback + banner, and the same cancel id so a
  /// newer pick supersedes an in-flight one.
  private func mutateModel(
    model: String, providerSlug: String?, confirm: String?, wireValue: String,
    previousValue: String?, previousProvider: String?,
    sessionID: String, fences: SessionFences?, heal: State.HealTarget,
    advancesFirstSend: Bool = false
  ) -> Effect<Action> {
    .run { [gateway, uuid] send in
      var payload: [String: JSONValue] = ["model": .string(model)]
      if let providerSlug { payload["provider"] = .string(providerSlug) }
      if let confirm { payload["confirm"] = .string(confirm) }
      var used: SessionFences?
      func mutate(_ targetID: String) async throws -> JSONValue {
        let receipt = try await fencedSessionMutate(
          "model", sessionID: targetID,
          // A heal swapped the live id: the old id's fences don't apply.
          known: targetID == sessionID ? fences : nil,
          profile: heal.profile, gateway: gateway, uuid: uuid
        ) { _ in payload }
        used = receipt.fences
        return receipt.result
      }
      do {
        let result = try await withSessionHeal(
          mutate, sessionID: sessionID, heal: heal, gateway: gateway, send: send
        )
        if result["status"]?.stringValue == "confirmation_required",
           let token = result["confirm"]?.stringValue {
          let message = result["confirm_message"]?.stringValue?.trimmedNonEmpty
            ?? "This model needs confirmation."
          await send(.modelSwitchNeedsConfirmation(
            model: model, provider: providerSlug, token: token, message: message,
            previousValue: previousValue, previousProvider: previousProvider
          ))
          return
        }
        if let learned = SessionFences(
          revision: result["revision"]?.intValue, generation: result["execution_generation"]?.intValue
        ) ?? used {
          await send(.sessionFencesLearned(learned))
        }
        if advancesFirstSend { await send(.firstSendAdvance) }
      } catch is CancellationError {
        // Superseded by a newer pick: that pick owns the optimistic state and any rollback.
        return
      } catch let error as GatewayError {
        await send(.configSetFailed(
          key: "model", value: wireValue, previousValue: previousValue,
          previousProvider: previousProvider, error: error
        ))
      } catch {
        await send(.configSetFailed(
          key: "model", value: wireValue, previousValue: previousValue,
          previousProvider: previousProvider, error: .disconnected
        ))
      }
    }
    .cancellable(id: CancelID.configSet("model"), cancelInFlight: true)
  }

  /// An effort row tapped in the picker (its `.reasoningSelected` delegate).
  private func selectReasoning(_ effort: String, state: inout State) -> Effect<Action> {
    guard !state.isSending, state.firstSendPhase == nil else { return .none }
    guard let sessionID = state.liveSessionID else {
      // Before the first send (r11): held like the model pick, routed after it.
      guard state.needsFirstCreate else { return .none }
      let previousEffort = state.pendingConfigRollback["reasoning"] ?? state.reasoningEffort
      state.pendingConfigRollback.updateValue(previousEffort, forKey: "reasoning")
      state.reasoningEffort = effort
      clearConfigError(&state)
      state.pendingReasoningPick = effort
      return .none
    }
    return routeReasoningPick(effort, sessionID: sessionID, state: &state)
  }

  /// The effort write (`config.set reasoning` inside the #17 heal), shared with the first
  /// send's pending pick (r11) — see `routeModelPick`.
  private func routeReasoningPick(
    _ effort: String, sessionID: String, advancesFirstSend: Bool = false, state: inout State
  ) -> Effect<Action> {
    let previousEffort = state.pendingConfigRollback["reasoning"] ?? state.reasoningEffort
    state.pendingConfigRollback.updateValue(previousEffort, forKey: "reasoning")
    state.reasoningEffort = effort
    clearConfigError(&state)
    return configSet(
      key: "reasoning", value: effort, previousValue: previousEffort, sessionID: sessionID,
      heal: state.healTarget, advancesFirstSend: advancesFirstSend
    )
  }

  // MARK: - First send (r11)

  /// The `session.create` bookkeeping every create handshake shares: the open-time create of
  /// a non-plain slot (`.sessionResult`), a new chat's first send (`.firstSendCreated`) and
  /// the chip-tap create (`.pickerSessionCreated`). `fetchCatalog` false when the first send
  /// fetches the catalog itself, in sequence.
  private func applySessionCreated(
    _ handle: SessionHandle, fetchCatalog: Bool = true, into state: inout State
  ) -> Effect<Action> {
    if let contract = handle.info?.desktopContract { state.desktopContract = contract }
    // `session.create` only — a fresh session has no context yet, so no usage fetch.
    // (Re-hydration of a stored session goes through `.activateResult` instead.)
    state.liveSessionID = handle.sessionID
    state.storedSessionID = handle.storedSessionID ?? state.storedSessionID
    state.status = .ready
    state.awaitsFirstPersist = true // a freshly minted key has no DB row yet (#132)
    // The create handshake IS this chat's hydrate (#80): the handle may carry a
    // `stored_session_id`, which would otherwise flip `showsEmptyHero` off for a chat
    // whose only history is the nothing the server just created.
    if !state.hasHydrated { arm(&state) } // first handshake: nothing before it is read (#74)
    state.hasHydrated = true
    // A fresh session never hydrates (`session.create` resolves directly to ready), so
    // this is its catalog-fetch point (#36) — a no-op when the open-time session-less
    // fetch already loaded it.
    let catalog = fetchCatalog ? commandCatalogEffect(state, sessionID: handle.sessionID) : .none
    return .merge(catalog, readApprovalMode(state))
  }

  /// The next first-send step after the create (and the catalog, when it was due): the
  /// pending model write, then the pending effort write — each waits for the server's accept
  /// (`.firstSendAdvance`) — then the normal `submitDraft` (attachments upload first, then
  /// `prompt.submit` / the slash route) on the new live id.
  private func advanceFirstSend(_ state: inout State) -> Effect<Action> {
    guard let phase = state.firstSendPhase else { return .none }
    guard let sessionID = state.liveSessionID else {
      // The session went away under the send: stop like a failed create, so a detached
      // slot is torn down (r11#03).
      state.firstSendPhase = nil
      keepFirstSendDraft(&state)
      state.isSending = false
      return .send(.delegate(.firstSendStopped))
    }
    if phase != .applyingModel, phase != .applyingReasoning, let pick = state.pendingModelPick {
      state.pendingModelPick = nil
      state.firstSendPhase = .applyingModel
      return routeModelPick(
        pick.model, providerSlug: pick.providerSlug, sessionID: sessionID, advancesFirstSend: true,
        state: &state
      )
    }
    if phase != .applyingReasoning, let effort = state.pendingReasoningPick {
      state.pendingReasoningPick = nil
      state.firstSendPhase = .applyingReasoning
      return routeReasoningPick(effort, sessionID: sessionID, advancesFirstSend: true, state: &state)
    }
    // Everything is in place: hand the draft SAVED AT THE TAP to the ONE submit pipeline.
    // The composer stayed editable meanwhile, so the saved draft goes into it for the submit —
    // `submitDraft`'s composer path clears it on success and keeps it for a retry on failure,
    // exactly as for any other send — and anything typed or attached since the tap is held
    // aside (`firstSendLateEdits`) and comes back once the submit no longer needs the
    // composer: at once for a text/slash submit (it clears the composer synchronously), on
    // the upload's success or failure for an attachment submit. `isSending` is released first
    // — `submitDraft` sets it again on every path that sends — and `canSend` re-checks the
    // remaining gates (a paste still loading just stops here, draft and session kept).
    let draft = state.firstSendDraft
    state.firstSendPhase = nil
    state.firstSendDraft = nil
    state.isSending = false
    guard let draft else { return .send(.delegate(.firstSendStopped)) }
    // `canSend` does not look at the socket: a drop while a pick was in flight stops here
    // too, rather than submitting into a dead socket. Either stop still tells the parent, so
    // a detached slot is torn down (r11#03); the composer keeps what the user has (an emptied
    // one gets the saved draft back).
    guard state.status == .ready else {
      if state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        state.attachments.isEmpty {
        state.composerText = draft.text
        state.attachments = draft.attachments
      }
      state.errorBanner = "Couldn’t start the chat — the connection dropped. Try again."
      return .send(.delegate(.firstSendStopped))
    }
    let edited = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines) != draft.text
      || state.attachments != draft.attachments
    state.firstSendLateEdits = edited
      ? State.FirstSendLateEdits(
        sentText: draft.text, text: state.composerText, attachments: state.attachments
      ) : nil
    state.composerText = draft.text
    state.attachments = draft.attachments
    guard state.canSend else {
      restoreFirstSendLateEdits(&state)
      return .send(.delegate(.firstSendStopped))
    }
    let bargeIn = stopReadAloudPlayback(&state, bargeIn: true)
    let submit = submitDraft(
      text: draft.text, attachments: draft.attachments, fromQueue: false,
      sessionID: sessionID, state: &state
    )
    if draft.attachments.isEmpty { restoreFirstSendLateEdits(&state) }
    return .merge(bargeIn, submit)
  }

  /// A first send stopped before its submit (r11): the saved draft is dropped, but if the
  /// composer was emptied meanwhile it comes back there, so the stopped send loses nothing.
  private func keepFirstSendDraft(_ state: inout State) {
    defer { state.firstSendDraft = nil }
    guard let draft = state.firstSendDraft,
      state.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      state.attachments.isEmpty
    else { return }
    state.composerText = draft.text
    state.attachments = draft.attachments
  }

  /// Puts the edits held aside during a first send's submit (`firstSendLateEdits`) back into
  /// the composer. After a submit that cleared the composer they return minus the text that
  /// was just sent (typing on after the tap leaves only the new words); if the composer still
  /// holds the (failed or refused) saved draft, the two merge so neither is lost: the late
  /// text wins when it already contains the draft's text (the usual "kept typing"), else it
  /// follows the draft's; late attachments join the draft's. No-op when none is held.
  private func restoreFirstSendLateEdits(_ state: inout State) {
    guard let late = state.firstSendLateEdits else { return }
    state.firstSendLateEdits = nil
    let current = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
    let lateText = late.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if current.isEmpty {
      // Sent: keep only what was not part of it.
      state.composerText = lateText.hasPrefix(late.sentText)
        ? String(lateText.dropFirst(late.sentText.count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        : late.text
    } else if lateText.contains(current) {
      state.composerText = late.text
    } else if !lateText.isEmpty {
      state.composerText = current + "\n\n" + late.text
    }
    let present = Set(state.attachments.map(\.id))
    state.attachments += late.attachments.filter { !present.contains($0.id) }
  }

  /// Picks held for the first send, routed as plain picks once a session exists without a send
  /// (the chip-tap create, r11).
  private func flushPendingPicks(_ state: inout State) -> Effect<Action> {
    guard let sessionID = state.liveSessionID else { return .none }
    var effects: [Effect<Action>] = []
    if let pick = state.pendingModelPick {
      state.pendingModelPick = nil
      effects.append(routeModelPick(pick.model, providerSlug: pick.providerSlug, sessionID: sessionID, state: &state))
    }
    if let effort = state.pendingReasoningPick {
      state.pendingReasoningPick = nil
      effects.append(routeReasoningPick(effort, sessionID: sessionID, state: &state))
    }
    return .merge(effects)
  }

  /// A first send's model or effort write failed, or the model needs confirmation (r11): the
  /// send stops. Composer, attachments and the created session stay for the retry; an effort
  /// pick that never went out rolls back with the model. No-op outside a pick step.
  private func stopFirstSendAfterPickFailure(_ state: inout State) -> Effect<Action> {
    guard state.firstSendPhase == .applyingModel || state.firstSendPhase == .applyingReasoning
    else { return .none }
    state.firstSendPhase = nil
    keepFirstSendDraft(&state)
    state.isSending = false
    if state.pendingReasoningPick != nil {
      state.pendingReasoningPick = nil
      if let previous = state.pendingConfigRollback.removeValue(forKey: "reasoning") {
        state.reasoningEffort = previous
      }
    }
    return .send(.delegate(.firstSendStopped))
  }

  private func resetPendingApprovalMode(_ state: inout State) {
    if state.approvalModePending { state.approvalMode = state.approvalModeRollback }
    state.approvalModePending = false
    state.approvalModeRollback = nil
  }

  private func readApprovalMode(_ state: State) -> Effect<Action> {
    guard (state.desktopContract ?? 0) >= 3, !state.approvalModePending,
      state.status == .ready else { return .none }
    let profile = state.profileName
    return .run { [gateway] send in
      let result: Result<ApprovalMode, GatewayError>
      do {
        var params: [String: JSONValue] = ["key": .string("approvals.mode")]
        if let profile { params["profile"] = .string(profile) }
        let response = try await gateway.send("config.get", .object(params))
        result = .success(try Self.decodeApprovalMode(response))
      } catch let error as GatewayError {
        result = .failure(error)
      } catch {
        result = .failure(.disconnected)
      }
      await send(.approvalModeReadResponse(profile: profile, result))
    }
    .cancellable(id: CancelID.approvalModeRead, cancelInFlight: true)
  }

  private static func decodeApprovalMode(_ response: JSONValue) throws -> ApprovalMode {
    guard case let .string(raw)? = response["value"], let mode = ApprovalMode(rawValue: raw) else {
      throw GatewayError.server("Invalid approval mode response")
    }
    return mode
  }

  private func setApprovalMode(_ mode: ApprovalMode, profile: String?) -> Effect<Action> {
    .run { [gateway] send in
      do {
        var params: [String: JSONValue] = [
          "key": .string("approvals.mode"),
          "value": .string(mode.rawValue),
        ]
        if let profile { params["profile"] = .string(profile) }
        let response = try await gateway.send("config.set", .object(params))
        await send(.approvalModeResponse(.success(try Self.decodeApprovalMode(response))))
      } catch let error as GatewayError {
        await send(.approvalModeResponse(.failure(error)))
      } catch {
        await send(.approvalModeResponse(.failure(.disconnected)))
      }
    }
    .cancellable(id: CancelID.configSet("approvals.mode"))
  }

  /// Change a session setting (model / reasoning) over the gateway. If iOS resumed with a
  /// reaped live id, refresh it and replay once rather than letting the optimistic picker value
  /// snap back when the next authoritative `session.info` arrives. A failure that survives that
  /// single replay is surfaced as `.configSetFailed` (rollback + banner, and the 4002 latch for
  /// `reasoning`) — never swallowed.
  private func configSet(
    key: String, value: String, previousValue: String?, previousProvider: String? = nil,
    sessionID: String, heal: State.HealTarget, advancesFirstSend: Bool = false
  ) -> Effect<Action> {
    .run { [gateway] send in
      func setConfig(_ targetID: String) async throws {
        _ = try await gateway.send("config.set", GatewayParams.session(
          "config.set", sessionID: targetID, profile: heal.profile,
          ["key": .string(key), "value": .string(value)]
        ))
      }
      do {
        _ = try await withSessionHeal(
          setConfig, sessionID: sessionID, heal: heal, gateway: gateway, send: send
        )
        // The first send (r11) submits only after the server accepted its pending pick.
        if advancesFirstSend { await send(.firstSendAdvance) }
      } catch let error as GatewayError {
        await send(.configSetFailed(
          key: key, value: value, previousValue: previousValue, previousProvider: previousProvider,
          error: error
        ))
      } catch {
        await send(.configSetFailed(
          key: key, value: value, previousValue: previousValue, previousProvider: previousProvider,
          error: .disconnected
        ))
      }
    }
    .cancellable(id: CancelID.configSet(key), cancelInFlight: true)
  }

}

private func backoffDelay(attempt: Int) -> Duration {
  .seconds(min(30.0, pow(2.0, Double(max(0, attempt - 1)))))
}

/// The `session.steer` round-trip for Steer now. Its #17 heal is RESUME-ONLY: a stale live id
/// re-resumes the stored session (no seed, never a create) and replays once. With no
/// stored id (a new chat, an attached branch) there is no turn to reach, so the steer is
/// undelivered and the entry stays queued — never a `session.create` that would rebind the
/// chat away from the turn being corrected.
private func steerQueuedEntry(
  text: String, sessionID: String, storedSessionID: String?, profile: String?,
  gateway: HermesGatewayClient, send: Send<ChatFeature.Action>
) async -> SteerOutcome {
  func steer(_ targetID: String) async throws -> JSONValue {
    try await gateway.send("session.steer", GatewayParams.session(
      "session.steer", sessionID: targetID, profile: profile, ["text": .string(text)]
    ))
  }
  do {
    do {
      return SteerOutcome(result: try await steer(sessionID))
    } catch let error as GatewayError where error.isSessionNotFound {
      guard let storedSessionID else { return .undelivered }
      let healedID: String
      do {
        healedID = try await resumeLiveSession(
          storedSessionID: storedSessionID, profile: profile, gateway: gateway, send: send
        )
      } catch let error as GatewayError where error.isSessionNotFound {
        return .undelivered // no stored row either: nothing running to steer
      }
      return SteerOutcome(result: try await steer(healedID))
    }
  } catch let error as GatewayError {
    return SteerOutcome(error: error)
  } catch {
    return .failed(.disconnected)
  }
}

/// Self-heal an outbound RPC that failed with "session not found" (#17): obtain a FRESH live
/// session id by re-resuming the stored session (`session.resume`), or — when no stored id is
/// known (a brand-new session whose `session.create` returned no `stored_session_id`) —
/// recreating one (`session.create`). Applies the fresh id to state via
/// `.liveSessionIDRefreshed` (no transcript rebuild, so the optimistic row survives the retry)
/// and returns it so the caller can replay the original RPC ONCE. Throws if the heal itself
/// fails (the caller surfaces the banner — no second retry, no recursion). A nil profile
/// (no profiles API) is omitted so those requests stay byte-identical; any name, including
/// the literal `"default"`, is threaded (#114).
///
/// `heal.fallbackToCreate` (the slot's `awaitsFirstPersist`, #132): only when the resume
/// itself answers "session not found" for a never-saved chat does the heal recreate instead
/// (same profile/seed rules). One extra heal STEP, not a second replay: the caller still
/// replays its op once. A saved chat's resume failure throws as before (banner, never a
/// silent session swap); any other resume error throws too.
private func healLiveSessionID(
  heal: ChatFeature.State.HealTarget,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>
) async throws -> String {
  if let storedSessionID = heal.storedSessionID {
    do {
      return try await resumeLiveSession(
        storedSessionID: storedSessionID, profile: heal.profile, gateway: gateway, send: send
      )
    } catch let error as GatewayError where heal.fallbackToCreate && error.isSessionNotFound {
      return try await recreateLiveSession(
        branchSeed: heal.branchSeed, profile: heal.profile, gateway: gateway, send: send
      )
    }
  }
  // No stored id to resume against — recreate a fresh session so the heal still has a
  // target.
  return try await recreateLiveSession(
    branchSeed: heal.branchSeed, profile: heal.profile, gateway: gateway, send: send
  )
}

/// The heal's `session.resume` step, shared with Steer now's resume-only heal: a fresh live
/// id for the stored session, applied via `.liveSessionIDRefreshed` (no seed, no transcript
/// rebuild) and returned. Throws the resume's own error.
private func resumeLiveSession(
  storedSessionID: String, profile: String?,
  gateway: HermesGatewayClient, send: Send<ChatFeature.Action>
) async throws -> String {
  let result = try await gateway.send(
    "session.resume", GatewayParams.session("session.resume", sessionID: storedSessionID, profile: profile)
  )
  guard let response = result.decoded(ActivateResponse.self), !response.sessionID.isEmpty else {
    throw GatewayError.server("Malformed session.resume result")
  }
  await send(.liveSessionIDRefreshed(
    liveSessionID: response.sessionID, storedSessionID: response.storedSessionID
  ))
  return response.sessionID
}

/// The heal's `session.create` step: no stored id to resume, or a never-saved chat's resume
/// found no row (#132). An unpersisted branch (#34) whose live session was orphan-reaped
/// recreates WITH its client-held seed + parent link, so the replayed prompt lands in a
/// session that still contains the on-screen seeded context and still nests under its
/// parent. Applies the fresh ids via `.liveSessionIDRefreshed` and returns the live id.
private func recreateLiveSession(
  branchSeed: ChatFeature.State.BranchSeed?,
  profile: String?,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>
) async throws -> String {
  var fields: [String: JSONValue] = branchSeed.map(branchSeedFields) ?? [:]
  if let profile { fields["profile"] = .string(profile) }
  let result = try await gateway.send("session.create", .object(fields))
  guard let handle = result.decoded(SessionHandle.self) else {
    throw GatewayError.server("Malformed session.create result")
  }
  await send(.liveSessionIDRefreshed(
    liveSessionID: handle.sessionID, storedSessionID: handle.storedSessionID
  ))
  return handle.sessionID
}

/// The banner for a failed branch. A session-authority host refuses with a bare reason code
/// (`{code: 4001, message: <reason>}`), which reads as jargon, so the known reasons get plain
/// copy; any other server text (a legacy host's prose) stays as the detail.
func branchFailureBanner(_ error: GatewayError) -> String {
  guard case let .server(reason) = error else { return "Couldn’t branch the chat: \(error.message)" }
  switch reason {
  case "session_busy": return "Stop the current turn before branching."
  case branchUnsavedMessage: return reason
  case "not_found": return "Couldn’t branch the chat: it no longer exists on the server."
  case "session_read_only", "cron_session_read_only":
    return "This chat is read-only stored history, so it can’t be branched. Start a new chat instead."
  case "permission_denied", "profile_mismatch", "runtime_coordination_required":
    return "Couldn’t branch the chat: the server doesn’t allow it here."
  case "revision_conflict", "stale_generation":
    return "Couldn’t branch the chat: it changed on the server. Try again."
  case "invalid_params", "runtime_draining", "runtime_retired", "storage_unavailable",
       "admission_conflict", "stale_epoch", "unknown_execution":
    return "Couldn’t branch the chat. Try again."
  default: return "Couldn’t branch the chat: \(reason)"
  }
}

/// The branch boundary refusal (#159): the tapped reply has no stored row in the snapshot.
private struct BranchBoundaryUnsaved: Error {}
let branchUnsavedMessage = "This message isn’t saved yet; wait for it to settle, then branch from it again."

/// One revision-fenced `session.mutate` on a session-authority host (#157 model pick, #159
/// branch). Reads the fences with `session.resume` when `known` is nil (message-less unless
/// `withMessages`, which the branch needs for its boundary), builds the payload from that read,
/// and sends the mutate with a fresh `request_id`. A `revision_conflict` / `stale_generation`
/// re-reads and retries ONCE; cancellation is checked before every follow-up RPC, since an
/// awaited `gateway.send` doesn't observe it (a superseded model pick must not retry past a
/// newer one). Returns the receipt and the fences it was sent with.
private func fencedSessionMutate(
  _ operation: String, sessionID: String, known: SessionFences?, withMessages: Bool = false,
  profile: String?, gateway: HermesGatewayClient, uuid: UUIDGenerator,
  payload: ([SessionMessage]) throws -> [String: JSONValue]
) async throws -> (result: JSONValue, fences: SessionFences) {
  func read() async throws -> (SessionFences, [SessionMessage]) {
    var fields: [String: JSONValue] = [:]
    if !withMessages { fields["omit_messages"] = .bool(true) }
    let result = try await gateway.send(
      "session.resume", GatewayParams.session("session.resume", sessionID: sessionID, profile: profile, fields)
    )
    guard let response = result.decoded(ActivateResponse.self), let fences = response.fences else {
      throw GatewayError.server("Session revision unavailable")
    }
    return (fences, response.messages)
  }
  func attempt(_ fences: SessionFences, _ messages: [SessionMessage]) async throws -> JSONValue {
    // The host routes on `profile` before its contract check; without it the launch profile
    // answers `not_found` for another profile's session (r71).
    try await gateway.send("session.mutate", GatewayParams.session(
      "session.mutate", sessionID: sessionID, profile: profile, [
        "request_id": .string(uuid().uuidString.lowercased()),
        "expected_revision": .number(Double(fences.revision)),
        "expected_generation": .number(Double(fences.generation)),
        "operation": .string(operation),
        "payload": .object(try payload(messages)),
      ]
    ))
  }
  var fences: SessionFences
  var messages: [SessionMessage] = []
  if let known, !withMessages {
    fences = known
  } else {
    (fences, messages) = try await read()
    try Task.checkCancellation()
  }
  do {
    return (try await attempt(fences, messages), fences)
  } catch let error as GatewayError where error.isStaleFence {
    try Task.checkCancellation()
    (fences, messages) = try await read()
    try Task.checkCancellation()
    return (try await attempt(fences, messages), fences)
  }
}

/// The `through_message_id` of a session-authority branch (#159): the stored row of the TAPPED
/// reply, resolved against the parent's fetched snapshot rather than a local turn count (another
/// client's turns reach this transcript without their user bubbles, so local ordinals drift).
/// The reply is matched by its text, as the `occurrenceFromEnd`-th (0-based) assistant message
/// row with that text counted from the newest, over the same set the caller counts locally:
/// every painted assistant message row (final replies AND commentary), never a notice. That row is the answer, the last row of its bubble, so its
/// id is the bubble's highest (Desktop `branchThroughRowId`). Nil when it isn't stored: the
/// caller refuses rather than branch at the wrong point.
func branchBoundaryRowID(_ messages: [SessionMessage], replyText: String, occurrenceFromEnd: Int) -> Int? {
  let target = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
  var seen = 0
  for message in messages.reversed()
  where message.role == "assistant" && message.isPainted && !message.isTimelineNotice {
    guard message.displayText?.trimmingCharacters(in: .whitespacesAndNewlines) == target else { continue }
    if seen == occurrenceFromEnd { return message.rowID.flatMap { $0 > 0 ? $0 : nil } }
    seen += 1
  }
  return nil
}

/// The branch `session.create` extras (#34): the single-assistant-message seed + the
/// parent link. Shared by the first branch create, the orphan-reap replay, and the
/// submit-heal recreate so all three rebuild an identical session.
private func branchSeedFields(_ seed: ChatFeature.State.BranchSeed) -> [String: JSONValue] {
  [
    "messages": .array([.object([
      "role": .string("assistant"), "content": .string(seed.text),
    ])]),
    "parent_session_id": .string(seed.parentSessionID),
  ]
}

/// One `session.create` round-trip shared by the fresh-chat and branch (#34) effects:
/// `fields` carries the per-call extras (empty for a plain create; seed `messages` +
/// `parent_session_id` for a branch), a nil profile is omitted (byte-identical
/// to the single-profile request), and the result decodes to a `SessionHandle` — a
/// malformed shape or a non-`GatewayError` throw maps to the same failures each caller
/// previously produced inline.
private func createSessionRPC(
  fields: [String: JSONValue],
  profile: String?,
  gateway: HermesGatewayClient
) async -> Result<SessionHandle, GatewayError> {
  var fields = fields
  if let profile { fields["profile"] = .string(profile) }
  do {
    let result = try await gateway.send("session.create", .object(fields))
    guard let handle = result.decoded(SessionHandle.self) else {
      return .failure(.server("Malformed session.create result"))
    }
    return .success(handle)
  } catch let error as GatewayError {
    return .failure(error)
  } catch {
    return .failure(.disconnected)
  }
}

/// Run an outbound RPC with transparent self-heal on "session not found" (#17): run `op`
/// against the current live id; if it throws `isSessionNotFound`, re-resume/recreate for a
/// fresh id (applying it via `.liveSessionIDRefreshed`) and replay `op(healedID)` ONCE. A
/// single retry — never recurses. Returns `op`'s value (discardable for fire-and-forget
/// RPCs). This is the SHARED inner mechanism; callers keep their own OUTER catch to map a
/// failure (heal, retry, or any other error) to the right per-call action
/// (`.promptSubmitFailed` / `.attachmentUploadFailed` / `.renameFailed` /
/// `.slashCommandFailed`). `heal` is the slot's `State.healTarget`, captured at the call site.
@discardableResult
private func withSessionHeal<T>(
  _ op: (_ targetID: String) async throws -> T,
  sessionID: String,
  heal: ChatFeature.State.HealTarget,
  isSubmit: Bool = false,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>
) async throws -> T {
  var cursor = HealCursor(sessionID: sessionID, heal: heal)
  return try await withSessionHeal(
    op, cursor: &cursor, isSubmit: isSubmit, gateway: gateway, send: send
  )
}

/// The live id the next op of ONE user action targets, plus the heal it may still spend.
/// A multi-RPC action (the slash pipeline: exec → directive / fallback / alias hop) threads
/// one cursor through every RPC, so the action heals at most once: the first heal spends
/// `heal` (even if it fails) and later ops target the healed id.
private struct HealCursor {
  var sessionID: String
  var heal: ChatFeature.State.HealTarget?
  /// The slot's profile (#212), kept apart from `heal` so it outlives the spent heal.
  let profile: String?

  init(sessionID: String, heal: ChatFeature.State.HealTarget) {
    self.sessionID = sessionID
    self.heal = heal
    self.profile = heal.profile
  }
}

/// `withSessionHeal` over a shared `HealCursor`: a not-found with the heal already spent
/// throws as-is. `isSubmit` (an op whose RPC is `prompt.submit`) also heals a
/// session-authority host's `permission_denied` (#166, `isSubmitUnattached`): the replay
/// carries the same `submission_id` (#158), so an already-admitted send de-dupes.
@discardableResult
private func withSessionHeal<T>(
  _ op: (_ targetID: String) async throws -> T,
  cursor: inout HealCursor,
  isSubmit: Bool = false,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>
) async throws -> T {
  do {
    return try await op(cursor.sessionID)
  } catch let error as GatewayError
    where error.isSessionNotFound || (isSubmit && error.isSubmitUnattached) {
    guard let heal = cursor.heal else { throw error }
    cursor.heal = nil
    cursor.sessionID = try await healLiveSessionID(heal: heal, gateway: gateway, send: send)
    return try await op(cursor.sessionID)
  }
}

/// Split a typed slash command into its `name` (leading slashes stripped, first token)
/// and trimmed argument remainder — the web reference's `parseSlash`
/// (`web/src/lib/slashExec.ts`). Splits on ANY whitespace (tab/newline too — the server
/// and desktop both `split(maxsplit=1)`, so multiline args like `/goal <pasted text>`
/// must parse). Pure; internal for direct unit tests.
func parseSlashCommand(_ command: String) -> (name: String, arg: String) {
  let stripped = command.drop(while: { $0 == "/" })
  guard let space = stripped.firstIndex(where: \.isWhitespace) else {
    return (String(stripped), "")
  }
  let name = String(stripped[..<space])
  let arg = String(stripped[stripped.index(after: space)...])
    .trimmingCharacters(in: .whitespacesAndNewlines)
  return (name, arg)
}

/// Commands `slash.exec` routes to `command.dispatch` **itself**, server-side — a verbatim
/// mirror of the gateway's `_PENDING_INPUT_COMMANDS` (`tui_gateway/server.py`). The CLI
/// queues these onto `_pending_input`, which the slash-worker subprocess has no reader for,
/// so the gateway dispatches them inline and returns the directive as the `slash.exec`
/// result.
///
/// An ERROR for one of these is therefore an error from a dispatch that ALREADY RAN, so the
/// client's `command.dispatch` fallback must be skipped: re-issuing it would re-enter the
/// same handler a second time. Mostly benign (handlers guard-then-act) but not universally —
/// a `/retry` that reached its truncate-and-resend path has already mutated history and would
/// run twice. Same double-execution class as the transport-failure guard.
///
/// `compress`/`compact` are deliberately ABSENT: they no longer reach `executeSlashCommand`
/// at all (routed to the dedicated `session.compress` RPC before the slash branch), so
/// listing them here would be dead + misleading.
private let serverRoutedSlashCommands: Set<String> = [
  "retry", "queue", "q", "steer", "plan", "goal", "moa", "undo", "learn",
]

/// The compress family — the parsed first token (lowercased) that routes to the dedicated
/// `session.compress` gateway RPC rather than the generic `slash.exec` pipeline. HARDCODED
/// on purpose: it must NOT depend on the server `commands.catalog`, because an older agent's
/// catalog mislabels the `/compact` alias (its `canon` self-maps `/compact → /compact`), so a
/// catalog-derived resolution would send `/compact` back down the broken slash-worker path.
private let compressCommandNames: Set<String> = ["compress", "compact"]

/// The typed `command.dispatch` directive `type`s the client acts on — the SINGLE source of
/// truth for both `isDispatchDirective` (the gate) and `runDispatchDirective`'s switch (the
/// behavior). Adding a directive type means adding it here AND a switch case; anything not
/// listed here is treated as a plain `{output, warning}` exec result (never a directive).
private let dispatchDirectiveTypes: Set<String> = ["exec", "plugin", "alias", "skill", "send", "prefill"]

/// True when a slash-pipeline result carries a typed `command.dispatch` directive. A
/// SUCCESSFUL `slash.exec` can answer one too — the server routes `_PENDING_INPUT_COMMANDS`
/// (`/retry`, `/queue`, `/steer`, `/goal`, `/moa`, `/undo`, `/learn`, …) and skill-bundle
/// commands through `command.dispatch` internally and returns the directive as the
/// `slash.exec` result (`tui_gateway/server.py`), so the success path must check for a
/// directive FIRST (desktop parity: `slash.ts` runs `parseCommandDispatch` on the exec
/// result before falling back to the `{output, warning}` shape).
private func isDispatchDirective(_ result: JSONValue) -> Bool {
  guard let type = result["type"]?.stringValue else { return false }
  return dispatchDirectiveTypes.contains(type)
}

/// Act on a typed `command.dispatch` directive (from either surface — a directive-shaped
/// `slash.exec` success or the explicit fallback), decoded LENIENTLY: a malformed/unknown
/// directive is an error surface, never a crash. Fully self-handling (every branch ends in
/// a sent action or a delegated pipeline re-entry) so neither call site can accidentally
/// fall through to a second execution.
private func runDispatchDirective(
  _ directive: JSONValue,
  name: String,
  arg: String,
  submissionID: UUID?,
  cursor: inout HealCursor,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>,
  allowAliasHop: Bool
) async {
  // The cases here MUST cover `dispatchDirectiveTypes` (the gate); the `default` is only
  // reached for a malformed/unexpected directive (e.g. a `command.dispatch` fallback answer
  // with no recognized `type`).
  switch directive["type"]?.stringValue {
  case "exec", "plugin":
    await send(.slashCommandOutput(directive["output"]?.stringValue?.nonEmpty ?? "(no output)"))

  case "alias":
    guard let target = directive["target"]?.stringValue?.nonEmpty else {
      await send(.slashCommandFailed(message: "invalid response: command.dispatch"))
      return
    }
    guard allowAliasHop else {
      // Single hop only — a registry misconfigured with alias → alias must fail,
      // never loop.
      await send(.slashCommandFailed(message: "/\(name): alias resolved to another alias (/\(target))"))
      return
    }
    await executeSlashCommand(
      command: "/\(target)\(arg.isEmpty ? "" : " \(arg)")",
      submissionID: submissionID,
      cursor: &cursor, gateway: gateway, send: send,
      allowAliasHop: false
    )

  case "prefill":
    // `/undo`: the server already rewound history and hands back the undone message for
    // editing (never auto-resubmitted — desktop parity). The `notice` ("↶ Undid …") is
    // the only user-visible confirmation, so it rides the action too.
    guard let message = directive["message"]?.stringValue else {
      await send(.slashCommandFailed(message: "invalid response: command.dispatch"))
      return
    }
    await send(.slashCommandPrefill(
      message: message,
      notice: directive["notice"]?.stringValue?
        .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    ))

  case "skill", "send":
    let isSkill = directive["type"]?.stringValue == "skill"
    // A `send` directive's `notice` (e.g. "⊙ Goal set …" from `/goal`/`/moa`) is the
    // backend's only feedback for the state change — render it BEFORE submitting
    // (desktop parity), as a row-append only (the submit owns the turn lifecycle).
    if let notice = directive["notice"]?.stringValue?
      .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
      await send(.slashCommandNotice(notice))
    }
    guard
      let message = directive["message"]?.stringValue?
        .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    else {
      await send(.slashCommandFailed(
        message: "/\(name): \(isSkill ? "skill payload missing message" : "empty message")"))
      return
    }
    // The directive's message goes through the NORMAL prompt flow, suppressing the
    // duplicate optimistic user row (the typed `/cmd` is already in the transcript).
    // Success only hands the turn off: the ack is `{status:"streaming"}` and the turn
    // streams via events, so `isSending` (already true) follows the standard turn
    // lifecycle and `message.start` writes the turn anchor. `.slashCommandHandedOff`
    // releases the mid-exec hydrate guard without touching the lock.
    let profile = cursor.profile
    do {
      try await withSessionHeal(
        { targetID in
          _ = try await gateway.send(
            "prompt.submit",
            ChatFeature.promptSubmitParams(
              sessionID: targetID, profile: profile, text: message, interrupted: false,
              submissionID: submissionID
            )
          )
        },
        cursor: &cursor, isSubmit: true, gateway: gateway, send: send
      )
      await send(.slashCommandHandedOff)
    } catch let error as GatewayError {
      await send(.slashCommandFailed(message: error.message))
    } catch {
      await send(.slashCommandFailed(message: GatewayError.disconnected.message))
    }

  default:
    await send(.slashCommandFailed(message: "invalid response: command.dispatch"))
  }
}

/// Run a submitted slash command through the gateway's dedicated slash pipeline (#36),
/// mirroring the desktop reference client (`apps/desktop/…/use-prompt-actions/slash.ts`):
///
/// 1. `slash.exec {command (no leading slash), session_id}` covers every registry-backed
///    command. A success is EITHER a typed directive (`_PENDING_INPUT_COMMANDS` and
///    skill bundles — the server routes them through `command.dispatch` internally and
///    returns its directive as the exec result) → `runDispatchDirective`, OR the plain
///    `{output, warning?}` shape → an ephemeral `commandOutput` row (empty output
///    degrades to "/name: no output", a warning is prefixed).
/// 2. On a genuine `slash.exec` rejection fall back to `command.dispatch
///    {name, arg, session_id}` and run its typed directive: `exec`/`plugin` → output row;
///    `alias` → re-enter the pipeline ONCE with the target (single hop — a second alias
///    directive fails to the error path; deliberate divergence from the web reference's
///    unbounded recursion); `prefill` → composer prefill + notice (`/undo`);
///    `skill`/`send` → notice row (when present) then the directive's message through the
///    normal `prompt.submit` with the duplicate optimistic user row suppressed. Two
///    exec failures do NOT fall back: a `-32601` (an agent without `slash.exec` has no
///    `command.dispatch` either — same pipeline, the fallback would only add a second
///    unknown-method roundtrip), a TRANSPORT-shaped failure (timeout/drop — the exec
///    may still be running server-side, `slash.exec` is documented slow, so re-running it
///    via dispatch could execute the command TWICE, e.g. `/retry`'s truncate-and-resend),
///    and any `serverRoutedSlashCommands` name (the server already dispatched it itself).
/// 3. Any remaining failure surfaces `.slashCommandFailed` — never a swallowed `try?`. When
///    BOTH the exec and the fallback fail, the ORIGINAL `slash.exec` error is preferred if
///    the fallback only reported the routing-noise "not a quick/…/skill command" error (a
///    worker timeout/crash must not be buried under it — desktop parity, `slash.ts`).
///
/// Every RPC rides the standard session-not-found self-heal (#17) through ONE shared
/// `cursor`: the first stale-id failure heals once and replays, and every later RPC of the
/// command targets the healed id.
private func executeSlashCommand(
  command: String,
  submissionID: UUID?,
  cursor: inout HealCursor,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>,
  allowAliasHop: Bool = true
) async {
  let (name, arg) = parseSlashCommand(command)

  // Defense in depth: `composerSubmitted` already rejects a degenerate "/" / "/ text"
  // before clearing the composer (so the payload isn't lost), and an alias hop always
  // re-enters with a non-empty target — but never let an empty name reach the wire.
  guard !name.isEmpty else {
    await send(.slashCommandFailed(message: "empty command"))
    return
  }

  // The genuine `slash.exec` rejection, kept so the `command.dispatch` fallback can prefer
  // it over the fallback's own routing-noise error (see below).
  var slashExecError: GatewayError?
  let profile = cursor.profile

  // 1. Primary dispatcher: slash.exec.
  do {
    let result = try await withSessionHeal(
      { targetID in
        try await gateway.send("slash.exec", GatewayParams.session(
          "slash.exec", sessionID: targetID, profile: profile,
          ["command": .string(String(command.drop(while: { $0 == "/" })))]
        ))
      },
      cursor: &cursor, gateway: gateway, send: send
    )
    // Directive-shaped success FIRST (desktop parity): `/retry`, `/queue`, `/goal`,
    // `/undo`, bundle skills, … answer their `command.dispatch` directive as the exec
    // result — dropping it here would silently discard the command's entire outcome.
    if isDispatchDirective(result) {
      await runDispatchDirective(
        result, name: name, arg: arg, submissionID: submissionID,
        cursor: &cursor, gateway: gateway, send: send,
        allowAliasHop: allowAliasHop
      )
    } else {
      let body = result["output"]?.stringValue?.nonEmpty ?? "/\(name): no output"
      let text = result["warning"]?.stringValue?.nonEmpty.map { "warning: \($0)\n\(body)" } ?? body
      await send(.slashCommandOutput(text))
    }
    return
  } catch let error as GatewayError where error.isUnknownMethod {
    // The agent predates the slash pipeline entirely (shouldn't happen once the catalog
    // loaded, but stay defensive) — `command.dispatch` shipped alongside `slash.exec`,
    // so the fallback would only add a second `-32601` roundtrip.
    await send(.slashCommandFailed(message: error.message))
    return
  } catch let error as GatewayError where error.isTimedOut || error.isDisconnected {
    // Transport-shaped failure: the exec may STILL be running server-side (`slash.exec` is
    // documented as blocking its dispatcher "for seconds to minutes"; the client budgets it
    // 120s via `HermesGatewayClient.longRunningMethods`). Falling back to
    // `command.dispatch` would run the command a SECOND time (`/retry` would truncate
    // and resend twice) — fail directly instead.
    await send(.slashCommandFailed(message: error.message))
    return
  } catch let error as GatewayError where serverRoutedSlashCommands.contains(name.lowercased()) {
    // The server already ran `command.dispatch` for this name internally
    // (`_PENDING_INPUT_COMMANDS`) — this error came FROM that dispatch, so our own fallback
    // would only re-enter the same handler. Fail directly.
    await send(.slashCommandFailed(message: error.message))
    return
  } catch let error as GatewayError {
    // Genuine server rejection (unknown to the registry, needs client dispatch) — fall
    // through to the command.dispatch fallback, but KEEP this error: a `slash.exec` worker
    // timeout/crash is the real failure, not the fallback's "not a quick/…/skill command"
    // routing noise (desktop parity: `slash.ts` preserves `slashExecError`).
    slashExecError = error
  } catch {
    // Non-gateway error — nothing informative to preserve; still attempt the fallback.
  }

  // 2. Fallback: command.dispatch answers the typed directive.
  do {
    let directive = try await withSessionHeal(
      { targetID in
        try await gateway.send("command.dispatch", GatewayParams.session(
          "command.dispatch", sessionID: targetID, profile: profile,
          ["name": .string(name), "arg": .string(arg)]
        ))
      },
      cursor: &cursor, gateway: gateway, send: send
    )
    await runDispatchDirective(
      directive, name: name, arg: arg, submissionID: submissionID,
      cursor: &cursor, gateway: gateway, send: send,
      allowAliasHop: allowAliasHop
    )
  } catch let error as GatewayError {
    // If the fallback ONLY reports the routing-noise "not a quick/plugin/bundle/skill
    // command" error (`tui_gateway/server.py`, code 4018), the real failure is the original
    // `slash.exec` error (worker timeout/crash) — surface that instead of burying it under
    // the noise (desktop parity: `slash.ts` ~270-278). Otherwise the dispatch error is the
    // informative one.
    if let original = slashExecError,
       error.message.range(of: "not a quick", options: .caseInsensitive) != nil {
      await send(.slashCommandFailed(message: original.message))
    } else {
      await send(.slashCommandFailed(message: error.message))
    }
  } catch {
    await send(.slashCommandFailed(message: GatewayError.disconnected.message))
  }
}

/// Run `/compress` / `/compact` through the DEDICATED `session.compress` gateway RPC — the
/// desktop's version-independent path (`use-prompt-actions/slash.ts`), sidestepping the
/// `slash.exec` slash-worker subprocess whose registry can't resolve the `compact` alias on
/// older agents ("Unknown command: /compact"). A typed argument threads through as the
/// compression `focus_topic` (the server reads `focus_topic`; omitted when empty for a
/// byte-minimal request). The RPC rides the standard #17 session-not-found self-heal, exactly
/// like the slash / prompt paths.
///
/// Terminal handling reuses the SLASH pipeline's own actions so the composer-lock,
/// `runningChanged`, cross-client `isTurnLive` guard, and post-command server-authoritative
/// refresh (`session.resume` → context-usage pill + rewritten transcript) all behave
/// identically: success → `.slashCommandOutput(confirmation)` (`finishSlashExec(refresh:true)`),
/// failure → `.slashCommandFailed` (`finishSlashExec(refresh:false)`). Never a swallowed `try?`.
private func executeCompress(
  focusTopic: String,
  sessionID: String,
  heal: ChatFeature.State.HealTarget,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>
) async {
  do {
    let result = try await withSessionHeal(
      { targetID in
        var fields: [String: JSONValue] = [:]
        let topic = focusTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !topic.isEmpty { fields["focus_topic"] = .string(topic) }
        return try await gateway.send("session.compress", GatewayParams.session(
          "session.compress", sessionID: targetID, profile: heal.profile, fields
        ))
      },
      sessionID: sessionID, heal: heal, gateway: gateway, send: send
    )
    await send(.slashCommandOutput(compressConfirmation(from: result)))
  } catch let error as GatewayError {
    await send(.slashCommandFailed(message: error.message))
  } catch {
    await send(.slashCommandFailed(message: GatewayError.disconnected.message))
  }
}

/// Build the transcript confirmation for a `session.compress` response, preferring the
/// server's own display text and degrading to a synthesized line so the user always gets an
/// honest acknowledgement (the response shape varies: a rich `summary`, a lock-held
/// `message`, a compute-host `host_ack.output`, a bare `removed` count, or nothing). ANSI is
/// stripped downstream by `appendCommandOutput`.
private func compressConfirmation(from result: JSONValue) -> String {
  // The rich summary (headline + token line + note) — the most informative, when present.
  if let headline = result["summary"]?["headline"]?.stringValue?.nonEmpty {
    let lines = [headline, result["summary"]?["token_line"]?.stringValue, result["summary"]?["note"]?.stringValue]
      .compactMap { $0?.nonEmpty }
    return lines.joined(separator: "\n")
  }
  // Lock-held (another compression already running) carries a human-readable `message`.
  if let message = result["message"]?.stringValue?.nonEmpty { return message }
  // Compute-host isolated sessions return their acknowledgement text under `host_ack`.
  if let hostOutput = result["host_ack"]?["output"]?.stringValue?
    .trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
    return hostOutput
  }
  // A plain compressed count, then the honest catch-all confirmation.
  if let removed = result["removed"]?.intValue, removed > 0 {
    return "Compressed \(removed) message\(removed == 1 ? "" : "s")."
  }
  return "Context compressed."
}

/// Run a `prompt.submit` with transparent self-heal on "session not found" (#17): replay the
/// submit ONCE against a freshly re-resumed/recreated id; on any other failure (or a failed
/// heal/retry) surface `.promptSubmitFailed`.
private func submitPrompt(
  sessionID: String,
  heal: ChatFeature.State.HealTarget,
  gateway: HermesGatewayClient,
  send: Send<ChatFeature.Action>,
  submit: @escaping (_ targetID: String) async throws -> Void
) async {
  do {
    try await withSessionHeal(
      submit, sessionID: sessionID, heal: heal, isSubmit: true, gateway: gateway, send: send
    )
  } catch let error as GatewayError {
    await send(.promptSubmitFailed(message: error.message))
  } catch {
    await send(.promptSubmitFailed(message: GatewayError.disconnected.message))
  }
}

/// Stage what a picker returned: one `attachmentAdded` per loaded file, plus one
/// `attachmentsDropped` when the user's selection was **lost** rather than never made.
///
/// Shared by all three pickers so none of them can quietly go back to swallowing a failed
/// pick: the sheet dismisses either way, so a drop that says nothing is indistinguishable
/// from a cancel. A cancel carries no drops and therefore stays silent.
private func stagePicked(
  _ batch: PickedBatch,
  uuid: UUIDGenerator,
  send: Send<ChatFeature.Action>
) async {
  for item in batch.items { await send(.attachmentAdded(item.attachment(id: uuid()))) }
  if batch.droppedCount > 0 { await send(.attachmentsDropped(count: batch.droppedCount)) }
}

/// Upload one staged attachment to the session via the method its kind dictates (#8).
/// Returns the `@file:` ref for `.file` uploads (nil for image/pdf, which the agent picks
/// up from `attached_images` on the next `prompt.submit`). Mirrors the desktop's remote
/// branch (`image.attach_bytes` / `pdf.attach` / `file.attach`).
private func uploadAttachment(
  _ attachment: ComposerAttachment, sessionID: String, profile: String?, gateway: HermesGatewayClient
) async throws -> String? {
  func params(_ method: String, _ fields: [String: JSONValue]) -> JSONValue {
    GatewayParams.session(method, sessionID: sessionID, profile: profile, fields)
  }
  switch attachment.kind {
  case .image:
    _ = try await gateway.send("image.attach_bytes", params("image.attach_bytes", [
      "content_base64": .string(attachment.base64),
      "filename": .string(attachment.filename),
    ]))
    return nil
  case .pdf:
    // Hermes `PdfAttachParams` declares `filename`, never `name` — an unknown key is a 4000.
    _ = try await gateway.send("pdf.attach", params("pdf.attach", [
      "content_base64": .string(attachment.base64),
      "filename": .string(attachment.filename),
    ]))
    return nil
  case .file:
    let result = try await gateway.send("file.attach", params("file.attach", [
      "data_url": .string(attachment.dataURL),
      "name": .string(attachment.filename),
    ]))
    return result["ref_text"]?.stringValue
  }
}
