# iPad and iPhone Duo split-view layout (#80, #144)

The short rules live in `CLAUDE.md` → "Gateway & session lifecycle" (#33 bullet) and
"Transcript & chat UI"; this doc is the full contract. Design history:
`docs/plans/completed/20260902-ipad-split-layout.md`. Multi-slot sockets (one socket per
running session, so two chats could stream side by side) are deliberately out of scope —
tracked as **#90**; the app keeps ONE live-chat slot.

## Layout is reducer state; the shell decides it

`AppFeature.State.layout: Layout` (`.compact` | `.regular`, default `.compact`) is reported by
`AppView` through `layoutChanged(Layout)` — the same shape as `scenePhaseChanged`. `.regular`
needs **both** regular horizontal and vertical size classes (`appLayout(horizontal:vertical:)`).
The open iPhone Duo uses the same split view as an iPad. A closed Duo, Slide Over, and a narrow
Stage Manager window use the stack. A Plus/Max iPhone can report regular width in landscape,
but its compact height keeps it on the stack. Either unresolved (`nil`) size class maps to
`.compact` so an early read never flips anything. Both size classes are
read at the `AppView` ROOT and `.onChange(of:initial: true)` observes their resolved layout on `content`
(every root branch), outside the split view: inside a sidebar column the environment reports
`.compact` even on a 13" iPad, and the home-landing fills + the cold-launch push replay read
`state.layout` the moment `home` appears, so the layout must be known before the `.home`
branch exists. A height-only change is observed even if the width class stays regular.
The transition table and invariants are indexed in [`../state-machines.md`](../state-machines.md).

Build with Xcode 27.1 or later for the full iPhone Duo display. Older SDK builds can run
inside a compatibility window; changing the layout gate alone cannot enlarge that window.
See [Apple's preparation guide](https://developer.apple.com/iphone-duo/prepare/).

## `isChatDetached` — the one predicate

```swift
public var isChatDetached: Bool { layout == .compact && path.isEmpty }
```

Before #80, `path.isEmpty` in `AppFeature` meant "the chat is detached (user is on the list)".
In a split view the chat is never detached in regular width — the slot IS the detail column
and the path is always empty there — so a bare `path.isEmpty` would read every regular-width
chat as popped and tear it down. Every former `path.isEmpty` read moved to the predicate:
`currentViewingSessionID` (nil when detached → pushes for that session are NOT suppressed; the push
bridge reads it through `pushSilencedSessionID`, also nil while the chat was not found),
the `chatViewDisappeared` idle-pop teardown guard, the `runningChanged(false)`
detached-turn-end teardown, the `openSession` re-open marker push, and the #32 push-tap dedup.
Compact is byte-identical by construction: with `layout == .compact` the predicate reduces to
the old `path.isEmpty`.

Consequences in regular: `chatViewDisappeared` acts ONLY on a detached slot, so it is a full
no-op here — the view fires it when the chat moves between the stack and the detail column on a
size-class change, and when `slotGeneration` re-creates the detail view over an already-replaced
chat. Forwarding the view-session cleanup (`.viewDisappeared` → `releaseVoiceResources`) in
either case would cancel a live recording under a still-visible composer; a replaced chat had
its `.teardown` instead. `runningChanged(false)` only updates the glow; the slot survives every
layout flip with its socket (one dial, zero terminations across
compact→regular→compact→regular, mid-turn).

## The `ChatScreen` marker is compact-only

`fillLiveChat` clears the path and appends the marker **only in compact**; the `openSession`
re-open branch pushes one only when `isChatDetached`. In regular the path stays empty because
the detail column renders the slot directly — a marker there would render the chat TWICE
(sidebar stack + detail), and a running turn's rows would stream into both.

**Layout transitions** (`layoutChanged`): same layout twice is a no-op. Otherwise `layout` is
set FIRST — so the `chatViewDisappeared` fired by the column move reads the new regime through
the predicate — then the path is reconciled with the slot: regular→compact with a slot SETS the
path to that chat's single marker (`StackState([…])`, never append — one slot ↔ one marker;
a not-yet-created new chat gets a nil-key marker); compact→regular clears the path. The slot
itself (socket, rows, ticker) is untouched either way. Widening with NO slot falls into the
new-chat fill below.

**One seat predicate.** `ChatFeature.State.isDiscardableNewChat` — `isUnpromptedNewChat`
(`!resumesStoredSession && attachLiveSessionID == nil && branchSeed == nil &&
transcript.isEmpty && !isSending && !hasQueuedWork`; a draft, staged attachments, or a
connected-but-unprompted live session do NOT make it prompted) AND no
`hasInFlightComposerInput` (a clipboard load still resolving, or voice mid
permission/recording/transcription — neither survives a draft reset or a teardown) — is what
all three seat decisions below read, so they cannot judge the same seat differently.

`resumesStoredSession` is fixed at init (`resumeStoredID != nil`) and is what makes the
predicate durable: the seat dials immediately in regular but has no server session until its
first send (r11), and the `session.create` handshake that send runs (or an early chip-tap
create) writes a `stored_session_id` back before any DB row exists — so `storedSessionID` alone
cannot tell a fresh seat from a resumed session.

**Narrowing drops a pristine seat.** Regular always keeps a seat in the detail column, and
pushing an unused one onto the stack would land the user on an empty chat with a Back button
instead of the list — then popping it would tear it down anyway.
`ChatFeature.State.isPristineNewChat` (`isDiscardableNewChat` with an empty composer and no
staged attachments) is torn down instead, with no marker; widening seats a fresh one. The
price is one socket dial per widening (the accepted cost below; no session is created) — paid
to keep the narrow window on the list, where the user expects to be. Anything the user has touched — a
draft, staged attachments, or input still resolving — keeps its marker.

## New-chat fill rules for regular width

Regular renders the detail column at all times, so an empty slot would be a blank column.
`detailRefill(state)` is the ONE rule for what that seat is — a new chat on the last used server and
profile (`newChatTarget`; `docs/features/servers.md`, "Where a new chat goes") in regular, `nil` in
compact — and every fill goes through it:

- **Home appearance** — `landOnHome` (the cold-launch replay funnel, shared by the launch probe,
  the retry screen, and manual login). Replay decides first: a stashed App Intent's new chat
  (#93, `docs/features/app-intents.md`), a stashed widget `.openSession`
  (`docs/features/widgets.md`) or a stashed tap's `openSession` fills the slot itself, so a
  replay never has to tear down a throwaway seat; only the no-replay branch and the
  dropped-foreign-origin branches (a tap or a widget `.openSession`) call
  `fillNewChatIfDetailEmpty` (nil slot + `detailRefill`).
- **`layoutChanged(.regular)`** with a nil slot seats one; narrowing never fills.
- **Archive / delete of the on-screen session** — `teardownSlot(thenFill: detailRefill(state))`.
  Delete keeps its `flushSnapshot: false` + snapshot wipe (`docs/features/session-list.md`).
- **Different-user re-auth** — clears everything identity-scoped, ends the reduction with the
  slot nil (so `ifLet` cancels the expired chat's effects), then seats the new user's chat by
  RETURNING `.send(.fillLiveChat(detailRefill(state)))` — the action, not a direct fill, so the
  seat is dialled.
- **The seat does not follow the sidebar's profile (#63).** It follows its target: its own choice in
  the hero's menus, or the last used pair. What moves an open new chat, in BOTH layouts, is news
  about its server's profiles: the 404 verdict, a deleted profile, the capability turning on (a seat
  dialled `nil` before the probe is created again under the literal `"default"`, #114). A
  reducer-level `.onChange(of: \.newChatSignal)`, evaluated after the child reducers, runs
  `updateNewChat`; a chat that already matches is a no-op. The change goes through the standard
  teardown chain and ends in `.switchLiveChat`, which keeps the marker and `slotGeneration`: it is
  still the same empty composer. The draft and staged attachments ride across; a chat with a message
  in it is left alone. A mismatch is DEFERRED, never skipped: `canSwitchNewChat` is part of the signal,
  so a change that lands mid-paste or mid-recording waits for the input and carries it across.
- **"New session" is a no-op over a reusable seat** — `isReusableNewChat(chat, for: target)` =
  `isDiscardableNewChat` AND the same server and profile AND `errorBanner == nil`. Tearing
  such a seat down to fill an identical fresh one would redial the socket for nothing, so it
  resets the composer draft (text → the `initialComposerText` seed or empty; attachments
  cleared) and returns `.none` (the dictation App Intent, which shares this path, also starts
  the mic: `docs/features/app-intents.md`). Everything the reset cannot reproduce falls through to a real
  refill: another server or profile, in-flight composer input, and a surfaced failure — a seat whose
  first-send `session.create` failed (r11) or whose connection dropped gets the real refill,
  which clears the failure, rather than a composer reset that leaves the error standing. Of the
  CONNECTION only the server is
  compared — the credentials are not part of "which chat would be seated", and a same-user re-auth
  refreshes the list's copy alongside the chat's anyway. Compact safety net: a detached empty
  chat in that branch gets its marker re-pushed so a "New" tap always lands on a screen.

**Dialling a regular-width fill, and view identity.** The initial connect is the chat view's
`.task`. In compact the fresh marker's destination is a NEW view, so it fires there. In regular
there is no marker, and the whole `persistNow → .teardown → .clearLiveChat → .fillLiveChat`
chain reduces synchronously (`.send` is a `Just`), so SwiftUI never observes the nil slot. Two
things follow, and both are needed:

- `.fillLiveChat` returns `.send(.liveChat(.task))` when `layout == .regular` (`.none` in
  compact, unchanged) — the half `swift test` can assert, so "a seat is always connected" is a
  pinned guarantee rather than a property of view code.
- `State.slotGeneration` is bumped by every regular-width `seatLiveChat`, and `AppView` keys the
  detail `ChatView` on it (`.id`). Without it the detail view survives the swap and the incoming
  session inherits the outgoing one's transcript scroll offset (row ids are FNV-1a of
  `(sequenceIndex, role, kind)` with no session component, so two ordinary transcripts diff as an
  append, not a `.reset` — the open-at-bottom contract would be skipped) and its composer focus.
  A counter, not `sessionKey`: that flips nil → id on create and would recreate the view mid-turn.

`hasStarted` makes the resulting pair of `.task`s one dial, never a redial.

**Accepted cost.** Every regular-width seat therefore opens a socket with no user action — at
launch, on widening, after an archive/delete refill, and after a profile switch. It does NOT
create a session (r11): on `.ready` a new plain chat sends only the session-less
`commands.catalog`, and its `session.create` runs on the first send (`needsFirstCreate`), so an
abandoned seat is never a session on the agent. The dial itself stays eager — the composer,
the model chip and the slash panel all want a connected chat. Pinned by
`regularSeatRefillCreatesNoServerSession`. The cache does NOT accumulate the
matching debris: `persistSnapshotNow` skips an `isUnpromptedNewChat`, so a discarded seat
leaves no empty snapshot row for a session that has no DB row and nothing to prune it.

## One `NavigationSplitView` for both widths

`AppView`'s `.home` branch is ONE `NavigationSplitView`: the **sidebar column hosts the existing
`NavigationStack(path:)`** (list root, `chatDetail` destination, column width min 280 / ideal
320 / max 400); the **detail column is the same `chatDetail`** `@ViewBuilder` (slot `ChatView` +
`.onDisappear { store.send(.chatViewDisappeared) }`; an implicit empty view when the slot is
nil, which the reducer prevents in regular), keyed `.id(store.slotGeneration)` and rendered
**only when `layout == .regular`**: leaving the detail empty in compact is what stops the
collapsed split view from pushing a second copy of the chat over the marker's destination. In
compact the split collapses to its sidebar column, so the stack is the whole screen — the
pre-#80 iPhone root inside a collapsed container. The default style gives side-by-side columns
in landscape and an overlay sidebar in portrait. Column visibility belongs to the user and the
system's own toggle, with ONE exception: "Chat not found…" is drawn in the list column, so a not-found
push, widget or link opens the list column when it is hidden. `showChatNotFound` bumps
`AppFeature.State.showListRequests` (regular only; a counter, because the same message twice in a
row is no state change), and `HomeSplitView` (in `AppView.swift`) answers by setting its local
`columnVisibility` to `.all`. "Looking for the chat…" does not open the list: the chat may
still be found. Nothing in the app reads the visibility or hides the list.

Until that first request `columnVisibility` is nil and the split view gets NO visibility binding, so
it opens on the system's own default, which shows the list. Never start it at `.automatic`: bound,
that value hides the list on an upright iPad and on a landscape Max (iOS 26.2 and 27.2), where the
empty detail column then leaves a blank screen. Both cases build the same view type, so the first
request updates the split view in place and keeps the chat, its composer and the list.

**Selected-row highlight, no `List(selection:)`.** `AppFeature.State.highlightedSessionID`
(`layout == .regular ? currentViewingSessionID : nil`, unit-tested for both layouts) is passed
into `SessionListView` (`highlightedSessionID: String? = nil`) and the matching row gets
`.listRowBackground(SelectedRowBackground())` — an inset 12pt continuous rounded rect in
`hermesAccent` at 0.18 opacity plus `.accessibilityAddTraits(.isSelected)` (the tint alone says
nothing to VoiceOver or Switch Control); every other row passes `nil` / an empty trait set (a
`Color.clear` would change the iPhone render). Compact reads nil because
`currentViewingSessionID` is non-nil for the whole life of the marker, including the pop
animation and an interactive swipe-back, when the iPhone list is visible again.
`List(selection:)` was rejected because selection would be a
SECOND source of truth for "which session is open", racing the reducer-owned slot on push
taps, archive/delete refills, and layout changes; a new chat whose id hasn't resolved reads
`nil` and highlights nothing. In compact the list is never visible alongside the chat, so the
row stays plain and the 25 pre-existing session-list baselines are unchanged.

## Empty-chat hero: `showsEmptyHero` + `hasHydrated`

```swift
public var showsEmptyHero: Bool {
  transcript.isEmpty && !isSending && streamingRowID == nil
    && (storedSessionID == nil || hasHydrated)
}
```

`ChatView.transcript` swaps the REGION: `ChatEmptyHeroView` when true, else the unchanged
`CollectionTranscriptView` (still the ONLY transcript renderer — the hero has no store). Both
branches are greedy in the same way, so the copy-toast overlay and the
approval-card `layoutPriority` at the call site behave identically. The hero shows on any
device (a brand-new chat on iPhone too): the wordmark `HERMES AGENT` (system serif, `.largeTitle`
semibold, tracking 4, `hermesAccent`) over one of two texts, decided by
`ChatFeature.State.newChatPrompt`:

- **A new chat nothing was sent in** asks "What do you want to make with <profile>?" (#63), the name
  underlined. The whole question is the profile menu's label, because the name has to wrap with the
  sentence. A server without profiles: "What do you want to make?", no menu. Under it, with more than
  one server, "on <server>" is the server menu. Both are off while `NewChatPrompt.isEnabled` is
  false. What the menus do: `docs/features/servers.md`, "Where a new chat goes".
- **An existing chat without messages** (`newChatPrompt == nil`) shows the ONE tagline constant
  `ChatEmptyHeroView.tagline` = "Start a conversation with your agent." (`.body` secondary), one
  combined VoiceOver element with the wordmark.

All of it is centered and wraps (`fixedSize(horizontal: false, vertical: true)`). Text taller than the
region (a large text size, the keyboard on a small phone) scrolls (`ViewThatFits`) instead of being
cut off.

**The no-flash rationale.** `hasHydrated` (internal, false at init, never cleared — per-slot,
unpersisted) is set on every `applyActivate` success (resume / activate / branch probe /
post-slash refresh) AND on the fresh-session `session.create` handshake — which for a new chat
runs on its first send (`.firstSendCreated`, r11; the chip-tap create and the open-time create
of a non-plain slot share the same bookkeeping). A new chat shows the hero until then.
Without the `storedSessionID == nil || hasHydrated` clause a resumed session opened with no
snapshot cache has an empty transcript for the round-trip before history lands and would flash
the hero, then replace it with history. A resumed session whose server history is genuinely
empty shows the hero after the hydrate (correct). The create-handshake set matters because the
handle may carry `stored_session_id`, which would otherwise flip the hero OFF for a chat whose
only history is the nothing the server just created. A running-turn hydrate with empty history
hides it via `isSending`.

## `ChatLayout.readableMaxWidth` — the cap on the OUTER container

`ChatLayout.readableMaxWidth = 760` lives in HermesKit (`ChatFeature.swift`) so the view and
the measured layout test read ONE value. `ChatView`'s outer `VStack` — banner, transcript +
toast, footer, pending card, queued-prompts and slash panels, `Divider`, `ComposerView` — carries
`.frame(maxWidth: ChatLayout.readableMaxWidth)` then `.frame(maxWidth: .infinity)`, so in a
wide column the whole chat is one 760pt container centered by the greedy outer frame and the
composer sits under the text it belongs to. The frames precede `.animation`/`.navigationTitle`
so the nav chrome still spans the window. Every phone width is below the cap → compact is
byte-identical. **The cap is on the OUTER container only**: table cells keep `CappedWidthLayout`
(a `.frame(maxWidth:)` cannot cap anything inside a horizontal `ScrollView` —
`docs/features/markdown-rendering.md`), and `MarkdownTableView` still pans inside the column.

## Project manifest

`destinations: [.iPhone, .iPad]` on both `HermesMobile` and `HermesMobileTests`;
`UISupportedInterfaceOrientations~ipad` lists all four orientations (iPhone keeps Tuist's
default three); **no `UIRequiresFullScreen`** — Slide Over and narrow windows must resolve to
the compact layout. Deployment target stays iOS 18.

## Known limitations

- **The portrait overlay sidebar does not auto-dismiss after a row tap** — the detail updates
  behind it; the user taps outside to close it. Dismissing needs the view to observe the slot
  change and hide the list through `columnVisibility`, which is not a one-line reduce-motion-safe
  change and re-introduces exactly the view-side selection tracking `List(selection:)` was
  rejected for. Left as system behaviour.
- **iPad LANDSCAPE side-by-side columns and rotate-keeps-chat were never verified on a
  simulator** (⚠️): `simctl` has no rotate, the Simulator orientation pref did not rotate the
  device, and System Events is denied assistive access in the sandbox. Portrait (overlay
  sidebar, fill-without-push, hero seat, refill after archive, highlight tracking) was verified
  on an iPad Pro 13" / iOS 26.5. The reducer side of rotation — the socket surviving the layout
  change both ways — is covered by `layoutChangeMidTurnKeepsSocketAndSlotBothWays`.
- **A deferred new-chat change that resolves through a FAILED transcription loses its banner** —
  `voiceInputFailed` clears `recording`, so the change fires in the same breath and the
  replacement chat carries the draft but not the "Couldn't transcribe the audio." message.
  Accepted: `errorBanner` records no origin, so carrying it across would equally resurrect a
  stale failure (e.g. a first-send `session.create`) over a healthy replacement.
- Out of scope by decision: keyboard shortcuts, multi-window / Stage Manager showing two chats,
  a socket per running session (#90).

## Tests that pin each invariant

- `HermesMobileTests/AppLayoutTests.swift` — regular width and height enable the split on
  a phone; narrow/unresolved size classes stay compact; height-only changes update the layout;
  the split renders one chat with its composer in the detail column; the list is shown when the
  split opens (`testTheListIsShownWhenTheSplitOpens`); a not-found chat opens a hidden list, each
  time, and keeps the open chat (`testAChatNotFoundOpensTheHiddenList`).
- `HermesKit/Tests/HermesKitTests/AppFeatureTests.swift` — "Layout regime + the detached
  predicate" (`defaultLayoutIsCompactAndDetachedMeansEmptyPath`,
  `highlightedSessionIsNilInCompactEvenWithTheChatOnScreen`,
  `layoutChangedToRegularClearsPathAndKeepsSlot`,
  `layoutChangedToCompactWithLiveSlotPushesMarker`,
  `layoutChangedToCompactDropsPristineSeat`,
  `layoutChangedToCompactWithDraftedSeatPushesNilKeyMarker`,
  `layoutChangedToCompactWithStagedAttachmentsPushesMarker`, `layoutChangedToSameLayoutIsNoOp`,
  regular `chatViewDisappeared` / `runningChanged` / `currentViewingSessionID`); "New-chat
  filling rules for regular width" (`homeAppearingInRegularFillsNewChat`,
  `onboardingConnectedInRegularFillsNewChat`, `connectionFailedRetryInRegularFillsNewChat`,
  `homeAppearingInRegularWithStashedTapOpensThatSessionInstead`,
  `homeAppearingInRegularWithForeignStashedTapStillSeatsTheDetail`,
  `layoutChangedToRegularWithNilSlotFillsNewChat`, `layoutChangedToCompactWithNilSlotDoesNotFill`,
  `newSessionOverUnpromptedChatClearsComposerOnly`,
  `newSessionOverUnpromptedChatUnderStaleProfileRefills`,
  `newSessionOverUnpromptedChatWithFresherCookiesStillOnlyResetsComposer`,
  `newSessionOverAConnectedSeatStillOnlyResetsComposer`,
  `newSessionOverASeatWithAPendingPasteRefillsInstead`,
  `newSessionOverARecordingSeatRefillsInstead`,
  `newSessionOverNonEmptyChatInRegularTearsDownAndRefills`,
  `openingSessionInRegularOverUnpromptedChatReplacesItWithoutMarker`,
  `slotReplacementInRegularDialsReplacementExactlyOnce`,
  `archivingOnScreenSessionInRegularRefillsNewChat`,
  `regularSeatRefillCreatesServerSessionWithoutUserAction`
  + the compact/delete counterparts); "Push-tap routing in regular width" (on-screen tap
  hydrates in place with an empty path; different session replaces with an empty path;
  cold-launch replay in regular); `differentUserReauthInRegularSeatsNewChatForNewUser` (the
  seat arrives through `.fillLiveChat` and is dialled exactly once); "Acceptance edge cases"
  (`layoutChangeMidTurnKeepsSocketAndSlotBothWays`,
  `chatViewDisappearedDuringColumnMoveKeepsIdleSlotBothWays`,
  `columnMoveWhileRecordingKeepsTheRecording`,
  `identityTeardownsReleaseARecordingSlotsMicrophone`,
  `sameUserReauthRefreshesTheListsConnectionToo`,
  `logoutInRegularLandsOnOnboardingWithNoSlot`,
  `profileSwitchInRegularLeavesTheSeatAlone`, `profileSwitchInRegularLeavesNonEmptyChatAlone`,
  `profilesUnsupportedVerdictMovesTheNewChat`);
  the shared-seat-predicate set (`layoutChangedToCompactWithARecordingSeatPushesMarker`,
  `layoutChangedToCompactWithAPendingPasteSeatPushesMarker`,
  `newSessionOverASeatWhoseSessionCreateFailedRefillsInstead`,
  `profileVerdictDuringAPendingPasteWaitsUntilTheBatchLands`,
  `profileVerdictDuringARecordingWaitsAcrossAResize`).
- `HermesKit/Tests/HermesKitTests/NewChatTargetTests.swift` — `theIPadSeatFollowsTheLastUsedPair` and
  the rest of where a new chat goes.
- `HermesKit/Tests/HermesKitTests/ChatReductionTests.swift` — `isUnpromptedNewChat*` (7,
  including `…SurvivesTheSessionCreateHandshake` and `…FalseForAnUnpersistedBranch`),
  `isPristineNewChat*` (5), `hasInFlightComposerInputCoversPendingPasteAndVoice`,
  `isDiscardableNewChatCoversUnpromptedSeatsWithNothingInFlight` and the
  `showsEmptyHero*` truth table + `hydrateWithEmptyHistoryShowsHeroAndADeltaHidesIt`,
  `hydrateOfRunningTurnWithEmptyHistoryHidesHero`,
  `createHandshakeMarksHydratedSoStoredIDKeepsHero`.
- `HermesKit/Tests/HermesKitTests/HydrateTests.swift` — `persistNowSkipsAnUnpromptedNewChat`
  (no empty snapshot row for a discarded seat; the same flush writes once a row exists).
- `HermesMobileTests/ChatColumnLayoutTests.swift` — measured `UIWindow`-hosted: 1024pt window →
  760pt column at x=132 with the composer centered; the cap boundary from both sides (760 fills
  edge to edge, 800 → 760 at x=20); a 390pt window is never narrowed; a five-column table inside
  the capped column is laid out within it and still pans.
- `HermesMobileTests/ChatEmptyHeroSnapshotTests.swift` — the new-chat question (one server, two
  servers, no profiles) and the tagline, light + dark; the 760pt column; `.accessibility3` wrap, and `testChatView_newChat_showsHero` (the region swap
  above the pinned composer). Every render pins BOTH dimensions (greedy region).
- `HermesMobileTests/SessionSnapshotTests.swift` — `testSessionList_highlightedRow` (+ `_light`)
  via `deviceImage()` (a `.sizeThatFits` layer render of the `List` painted no rows).
