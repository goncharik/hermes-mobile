# Message action bar & branching (#34)

Normative invariants moved out of `CLAUDE.md` (2026-08-14 restructure). The short rules live in
`CLAUDE.md` → "Transcript & chat UI"; this doc is the full contract — **read it before touching
`canBranch`, `branchSeed`, or the branch recovery paths**. Session-list branch *nesting* is in
`docs/features/session-list.md`. Design history: `docs/plans/completed/`.

## Action bar & copy

Completed FINAL replies get a `MessageActionBar` — a finished turn's last assistant message
(`State.finalReplyRowIDs`, from `turnSpans`); interim commentary and every segment of the running
turn get none, and `.branchFromMessage` re-guards it: **copy** reuses `.copyRow` with checkmark
feedback via the shared `copyWithFeedback`/`rowCopyToken` mechanism (row-scoped token, 1.5s clock
expiry, `cancelInFlight`). **Quote** sits right after Copy (see "Quote" below). The **Read
aloud** button (#74) is specified in `docs/features/read-aloud.md` → "UI".

## Quote

Client-only: no server field, no protocol change. An agent reply can be quoted into the composer
as a Markdown `> ` blockquote two ways:

1. **Selection menu** — agent prose (`SelectableText`) adds a "Quote" item (`text.quote`) to its
   edit menu (`textView(_:editMenuForTextIn:suggestedActions:)`) when the selection is non-empty:
   the suggested actions plus Quote, which sends `.quoteText` with exactly the selected substring.
   An empty range gets the suggested actions only. The file-link rules (`primaryActionFor`,
   `menuConfigurationFor`) are unchanged. `onQuote` is threaded ChatView → MessageBubbleView →
   MarkdownText → SelectableText like `onCopyCode`, and only for a final reply's agent prose —
   user bubbles, reasoning, interim commentary, tool, status and notice rows get no Quote.
   Headings, blockquotes and table cells (SwiftUI `.textSelection`) and code blocks
   (`CodeBlockView`) get no menu item either; the whole-reply button covers them.
2. **Action bar** — the Quote button (accessibility label "Quote message") after Copy, shown
   only where the bar is, sends `.quoteRow(id:)`: the row's `copyText` under the same guard as
   `.copyRow` (a missing row or empty text is a no-op).

**Insert rules** (pure `QuoteComposer`): `blockquote` trims surrounding whitespace/newlines and
prefixes every line with `> `; an empty line inside becomes `>`; blank input → `nil` (no-op).
`inserting` turns an empty or whitespace-only draft into `quote + "\n\n"`; otherwise it appends
after exactly one blank line (the draft's trailing newlines are collapsed, never repeated),
followed by `"\n\n"` so the caret lands below the quote. Existing text is never replaced or
reordered.

**Focus** reuses the #187 request — `state.requestComposerFocus(for: .quote)`, no second token.
`composerFocusReason` records where the request came from: a `.newChat` request yields a
`composerFocusToken` only while the chat `isPristineNewChat` (unchanged #187 behaviour); a
`.quote` request skips that check, since the draft it just filled makes the chat non-pristine.
Both require `pendingInteraction == nil`, and `present(_:)`, `.teardown` and
`composerFocusRequestHandled(token:)` clear either. Quoting works while a turn runs, while
recording and under a prompt card (the text lands; no focus while the card stands — the request
then waits, and the composer takes focus once the card is gone, as a #187 request does); it never
touches `canSend`, attachments, the prompt queue (#66), the slash pipeline or `prompt.submit`.

## Branch creation

**Branch** is desktop parity. On a legacy host no branch RPC exists, so `.branchFromMessage` fires a one-shot
`session.create` seeded with ONLY the selected assistant message (`messages`) +
`parent_session_id` (**no `title`** — server auto-titles on first submit), gated by `canBranch`
(**requires `storedSessionID` AND `attachLiveSessionID == nil` AND `branchSeed == nil`** — a
live-only handle, or an unpersisted branch's row-less `session_key`, would stamp a parent link no
list row ever matches; a standing `branchSeed` covers the window where an interrupted replay has
already nilled `attachLiveSessionID` but `storedSessionID` still points at the OLD dead session;
turn not running; `isBranching` double-fire; **AND `status == .ready`** — a `.gatewayClosed`
finalizes a mid-stream row as `isComplete` and clears `isSending` the instant the socket drops, so
without the connected-status gate a truncated reply would look branchable while `.reconnecting`
and the RPC would just fail against the dead socket).

**`canSend` also requires `!isBranching`** — a branch `session.create` in flight must block a NEW
parent turn, since `AppFeature` tears down this whole slot on `branchCreated` and a just-submitted
turn would be silently lost (cancelled effects, no server response ever observed).

## Session-authority hosts (#159)

On a canonical session-authority host (`session_authority: true` on the ready, v0.22.3+) the
seeded `session.create` is refused (closed key set) and `session.activate` is gone. There a
branch is the parent's `session.mutate {operation: "branch", payload: {through_message_id}}`,
through the shared `fencedSessionMutate` (fences from `session.resume`, one re-read and retry
on `revision_conflict` / `stale_generation`, the same helper as the #157 model pick).

- **Boundary.** `through_message_id` is the tapped reply's own stored `row_id`, matched in the
  parent's fetched snapshot by text and position from the newest, over every painted assistant
  message row (commentary included, notices skipped), the same set the client counts in its
  transcript. A reply the snapshot doesn't hold is refused ("This message isn't saved yet…"),
  never guessed.
- **No seed, no live-id attach, no reap recovery.** The child is a persisted copy of the history
  through that turn, so `branchCreated` carries `seed: nil` and `AppFeature` opens it by stored
  id, in the source chat's profile. `branchSeed`, `attachLiveSessionID` and the orphan-reap
  replay are unreachable on this path.
- **Gates unchanged.** `canBranch` and `isBranching` apply as above.
- **Refusals.** The host answers a bare reason code; `branchFailureBanner` maps the known ones to
  plain copy (`session_busy` → "Stop the current turn before branching.", `not_found`, the
  permission family, an exhausted fence retry, and the transient/server-state family) and keeps
  any other text as the detail.

## The primed slot

**A fresh branch has NO DB row until its first prompt** (server-lazy), so `Delegate.branchCreated`
carries the `SessionHandle` **plus the `BranchSeed`** (text + parent id) and `AppFeature` fills
the slot with a chat PRIMED from the create response (`resumeStoredID` + `attachLiveSessionID` +
`branchSeed`) + a list refetch — **never** the resume-by-stored-id `openSession` flow
(`session.resume` 4007s row-less ids and the self-heal would strand the user in an unrelated
empty session). The primed chat hydrates via **`session.activate` by LIVE id** (re-binds the new
socket's transport, returns the seeded history) until the first `message.start` clears
`attachLiveSessionID`/`branchSeed`.

## Reap recovery: probe before seed replay

**The server reaps a detached never-prompted branch after ~20s** (`_WS_ORPHAN_REAP_GRACE_S`) — a
"session not found" (hydrate OR the submit heal) **replays the SEEDED create from the client-held
`branchSeed`** (one replay per hydrate via `hasReplayedBranchSeed`; the heal keeps
attach-by-live-id mode), rebuilding context + nesting.

**Before ever replaying the seed, a hydrate not-found from `session.activate` probes
`session.resume`, by the branch's PERSISTED `storedSessionID`**: the server persists the branch's
DB row in `prompt.submit` (`_ensure_session_db_row`/`_persist_branch_seed`) **before**
`message.start` reaches the client, under the row's primary key `session_key` (`session.create`'s
`stored_session_id`, i.e. mobile's `storedSessionID`) — a **DIFFERENT** value from the live
runtime `session_id` (`attachLiveSessionID`) `session.activate` just 404'd on (probing with the
live id always 404s even when the row exists, fully defeating the probe — fixed by probing with
`storedSessionID`). A socket drop/server restart landing in that window would otherwise land
straight in the seed-replay path and DISCARD a real, already-persisted turn. `session.activate`
is live-only (no DB fallback) and 404s regardless of a persisted row; `session.resume` DOES fall
back to the DB by `session_key`. A probe success is treated exactly like `message.start` (clears
`attachLiveSessionID`/`branchSeed`, hydrates wholesale via the normal path).

**STRUCTURAL INVARIANT (2026-07-24 review — replaced a one-shot spend/refund
`hasProbedBranchResume` flag that leaked its "spent" bit both on effect cancellation and on
non-not-found probe failures, either of which let a LATER not-found skip the probe entirely and
replay the bare seed over possibly-persisted history): there is no probe budget to spend or
refund.** The probe is read-only and safe to re-issue on EVERY not-found as long as this hydrate
hasn't already replayed the seed (`!hasReplayedBranchSeed` alone gates it). ONLY a genuine
not-found returned **by the probe itself** is positive evidence the row is absent and falls
through to the seed-replay branch; a probe **cancelled** by a superseding
`.foreground`/`.reattached`/`.teardownSocketOnly` (all share `CancelID.hydrate`; TCA drops a
cancelled task's trailing `send`, so no result ever lands for that attempt), a **transient**
failure (`.disconnected`/`.notConnected`/`.timedOut`, self-redialing on timeout), or **any other
non-not-found server error** (session cap, internal error, malformed payload — none of which
prove absence) all simply re-arm status-only, so the next `.ready`/`.foreground`/`.reattached`
retries the probe from scratch — never assuming absence without the probe's own affirmative
verdict.

The companion half of the fix is in `canSend`: **the stale `liveSessionID` a hydrate just 404'd
on is nilled the INSTANT the probe decision is made** — before the probe's result is even
awaited — so a prompt submitted mid-recovery can't race the reducer's own recovery with its own
independent self-heal `session.create` (`withSessionHeal`), which would otherwise birth two live
sessions from one seed with the typed message landing in the untracked one.

## Recovery keys on the durable seed

**Recovery keys on the DURABLE `branchSeed`, never the transient `attachLiveSessionID`** (the
replay trigger consumes the attach redirect before its create resolves, so an interrupted replay
must still recover on the next hydrate/`.ready`); a **transport-interrupted replay
(`.disconnected`/`.notConnected`/`.timedOut`) KEEPS the seed + refunds the budget** (status-only,
mirroring `.sessionResult(.failure(.disconnected))`; timeout redials itself — half-open socket),
never firing a create into a dead socket. Only a genuine server rejection (or `-32601`, or a
spent budget) degrades to a fresh create **with an honest "Couldn’t restore the branch" banner —
never silently** (the cached paint still shows the seed), always **clearing the seed** so it
can't dangle on the plain session and mis-arm attach mode via `liveSessionIDRefreshed`.

Old agents silently ignore the seed params (no `-32601` on create) → plain empty chat; no
capability gate. No optimistic list row — an abandoned branch never appears.
