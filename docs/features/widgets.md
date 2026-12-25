# Widgets, controls and the running-agents Live Activity (#138)

The short rule lives in `CLAUDE.md` → "Push notifications" (next to the App Intents bullet whose
routing it reuses); this doc is the full contract. Design history: `docs/plans/completed/`
(`20261106-widgets-live-activity.md`).

Home Screen, Lock Screen and Control Center surfaces, plus ONE aggregate Live Activity that
shows running agents on the Lock Screen and in the Dynamic Island. The thin-client rule holds
all the way out: the widget extension never touches the network or the Keychain, every tap is
a `hermesmobile://` URL the app routes, and freshness is local only. When the app can no
longer observe, the surfaces say "Outdated" instead of guessing. No ActivityKit push: the one
outside input is the existing turn-complete / error push, which the gateway marks
`content-available` so it wakes the backgrounded app (see "Delivered pushes" below).

## Surfaces

All six live in one `WidgetBundle` (`HermesWidgets/Sources/HermesWidgetsBundle.swift`):

| Surface | Families | Tap |
|---|---|---|
| `QuickActionsWidget` ("Hermes") | `systemSmall`: "Ask" pill + Camera + Mic; `systemMedium`: "Ask Hermes" pill + Camera + Photos + Mic | small: `Button(intent: OpenHermesURLIntent)`; medium: `Link` per button |
| `SessionsWidget` ("Sessions") | `systemMedium`: the top row (needs input, else working, else most recent); `systemLarge`: up to 5 rows; both: a round New session button bottom trailing | `Link` per row and for the button (new chat); no `widgetURL` (a tap elsewhere opens the app as is) |
| `NewChatAccessoryWidget` ("New Chat") | `accessoryCircular`: the Hermes glyph | `widgetURL` new chat |
| `NewChatControl` / `DictateControl` | Control Center, Lock Screen, Action button | `ControlWidgetButton(action: OpenHermesURLIntent)` |
| `AgentsLiveActivity` | Lock Screen + Dynamic Island | `widgetURL` to the headline session (none without a headline) |

- **The small pill reads "Ask"**: "Ask Hermes" truncates at 126 pt. VoiceOver still reads
  "Ask Hermes". The voice-conversation waveform waits for #92; the labeled shortcut-grid kind
  is deliberately not built.
- **Controls reuse the #93 titles and symbols** from `LaunchIntent.shortcutTitle` /
  `shortcutSymbolName` ("New Chat" `plus.message`, "Dictate" `mic.badge.plus`). The widget
  circles use plain camera / photo / mic symbols.
- **The glyph** is a template "HA" mask (`HermesWidgets/Resources`, `HermesGlyph`) drawn with
  `.widgetAccentable()`, so tinted and clear Home Screens recolor it.
- **Sessions rows**: title; folder icon + workspace (`Session.workspaceLabel`, omitted when
  `cwd` is blank) · relative time ("12 minutes ago", "yesterday": the iOS 18
  `SystemFormatStyle.DateReference` over `.currentDate`, minutes the finest unit — never
  seconds); a trailing glyph: working = `progress.indicator`
  in system blue, needs input = `questionmark.circle` in yellow, outdated = `clock` in
  secondary, idle = none. Row text uses `Color.primary` / `Color.secondary`: inside a `Link`
  the hierarchical styles resolve to the link tint. Empty states: signed out → "Sign in to
  Hermes"; no sessions → "No sessions yet" plus a New Chat link.
- **New session button**: with rows on screen, a 40 pt circle bottom trailing (the tab bar's
  `square.and.pencil`, `widgetAccentable()`) is a `Link` to `hermesmobile://new`. It is an
  overlay, so it takes no space from the rows; it is left out signed out (nothing to start)
  and with no sessions (the empty state's link already does it).
- **Live Activity, lock screen** — T3 Code's banner: on iOS 26 a clear
  `activityBackgroundTint` reveals the Liquid Glass platter (earlier iOS keeps the standard
  surface); 13 pt semibold text in hierarchical `.primary` / `.secondary` (the system's
  vibrancy), 11 pt for the status, 14 pt padding. The glyph and "Hermes" top leading, and a
  header centred on the banner when it fits there (balanced against a hidden copy of the brand,
  so it never runs under it), else trailing (`ViewThatFits`):
  "N active agent(s)", with "· Needs input" tinted while the headline waits on the user;
  "Agent work completed" (green) when Done; "Agent status out of date" when stale. Below it the
  headline title (truncating first) and a trailing status: Working (sky), Needs input (amber),
  Done (emerald) — T3's palette, lighter on the dark material, deeper on a light one — or
  Outdated (secondary, when `context.isStale`); every tint is secondary on the dimmed
  Always-On display. No workspace / project label. Titles off: the row shows only the status.
  **Dynamic Island**: compact leading = glyph; compact trailing = the count, `?` when the
  headline needs input, a checkmark when Done, a secondary count when stale; minimal = glyph;
  expanded = the lock-screen layout in the bottom region.
- The wording (`displayStatus(isStale:)`, `countLabel`, `headerTitle(isStale:)`,
  `headerAttention(isStale:)`, `tapIntent`) lives on `AgentActivityContent` in HermesWidgetKit
  and is unit-tested (`AgentActivityPresentationTests`); the views only lay it out. The glass
  itself only the system draws, so the snapshots show the layout on a plain background.

## Packaging: `HermesWidgetKit`

HermesKit can't be linked into an extension (`UIApplication.shared` in `PushClient`,
`QuickActionsClient`, `IdleTimerClient`, `BackgroundTaskClient`, `OAuthLoginClient`), so the
package has a second, **Foundation-only** library product, `HermesWidgetKit`, with no package
dependencies. HermesKit depends on it and re-exports it
(`HermesKit/Sources/HermesKit/HermesWidgetKitExports.swift`, `@_exported import`), so app code
sees one module.

- **The extension links ONLY `HermesWidgetKit`** (no TCA, no GRDB, no HermesKit) and is built
  with `APPLICATION_EXTENSION_API_ONLY = YES`. The built `.appex` links only system frameworks
  (ActivityKit, AppIntents, Foundation, SwiftUI, UIKit, WidgetKit).
- **What lives there**: everything both processes must agree on. `SessionStatus` and
  `LaunchIntent` (moved down from HermesKit; `SessionStatus` gained a `String` raw value so its
  Codable form is the stable case names), `LaunchAction`, `AppGroup`, `WidgetDeepLink`,
  `WidgetSessionRow` / `WidgetSessionSnapshot`, `WidgetStaleness`, `AgentActivityContent`.
- **`HermesActivityAttributes`** (`ContentState = AgentActivityContent`, no static
  attributes) is there too, under `#if os(iOS) && canImport(ActivityKit)`. ActivityKit matches
  an activity to its UI by type, so the app (which requests it) and the extension (which
  renders it) must share ONE definition. The macOS test build compiles it out; the pure content
  type stays outside the guard.
- **Widget views take plain values** (no `TimelineEntry` / `ActivityViewContext`), so
  `HermesMobileTests` compiles `HermesWidgets/Sources/Views/**` directly and snapshots them (an
  extension can't be imported). That is why the row view is `SessionsWidgetRowView`: the app
  already has a `SessionRowView`.
- **Targets** (`Project.swift`): the `HermesWidgets` `.appExtension`
  (`me.honcharenko.HermesMobile.Widgets`, iOS 18, the `com.apple.widgetkit-extension` point) is
  embedded in the app. Both targets carry the App Group `group.me.honcharenko.HermesMobile`
  and share the `marketingVersion` / `currentProjectVersion` / `appGroupIdentifier` constants,
  so they can't drift. The app adds `NSSupportsLiveActivities = true` and the `hermesmobile`
  `CFBundleURLTypes` scheme. Signing: `docs/development.md`.

## Every tap is a URL

| URL | `LaunchIntent` |
|---|---|
| `hermesmobile://new` | `.newChat` |
| `hermesmobile://new?with=dictation` | `.newChatWithDictation` |
| `hermesmobile://new?with=camera` | `.newChatWithCamera` |
| `hermesmobile://new?with=photos` | `.newChatWithPhotos` |
| `hermesmobile://session/<id>[?profile=<name>&server=<id>]` | `.openSession(id:profile:server:)` |

- **`WidgetDeepLink`** builds and parses them. The id, the profile and the server id are strictly
  percent-encoded (a `/`, `&`, `+` or space round-trips byte for byte); scheme and host match
  case-insensitively. Anything else is `nil`: another scheme or host, an empty id, an extra
  path segment, an unknown `with=` value. An empty `profile=` or `server=` decodes to `nil`. A link
  made before the server id existed still reads, and is resolved like a push.
- **The app has ONE entry point**: `HermesMobileApp`'s `.onOpenURL` calls
  `LaunchIntentBridge.shared.received(url:)`, which maps through `WidgetDeepLink.intent(from:)`
  and ignores a `nil`. The mapping lives in HermesKit so "unknown link ignored" is unit-tested.
  There is no scene-delegate `openURLContexts` handler (it would double-deliver). The in-app
  `hermes-file://` scheme (`docs/features/file-preview.md`) is separate.
- **From there it is the #93 path** (`docs/features/app-intents.md`): cold-launch buffer, stash
  before sign-in, last-wins with a push tap, cleared on every logout.
- **`OpenHermesURLIntent`** (`isDiscoverable = false`) is what the small widget and the
  controls run, because neither can host a `Link`. Its `perform()` only returns
  `.result(opensIntent: OpenURLIntent(url))`; it routes nothing. A target that
  `WidgetDeepLink` doesn't recognise opens a plain new chat.
- **`.openSession` follows push-tap routing (#32)** through the shared
  `reduceOpenSessionRouting`: on screen → in place; a detached compact slot → re-attach;
  otherwise replace the slot, never stack. It dismisses list presentations first and adds no
  approval bookkeeping of its own: like a list open, a session already badged gets the #30
  hint on re-attach / replace; in place it only clears the badge entry. A loaded row opens on
  its own server and profile, and the pills stay as they are. A session that is not loaded is asked
  for on the link's server only. A server that was removed since, or that does not have the session,
  opens the list with a message and creates no chat (`docs/features/servers.md`, "Finding the chat a
  push names").
- **Its stash needs no guard.** Before `home` exists, `.openSession` waits like any intent; the
  server id in the link says where it belongs, whatever server the user lands on.
- **Camera and photos** seat a new chat with a one-shot `pendingLaunchAction`
  (`docs/features/app-intents.md`).

## The projection and the ONE edge

`AppFeature.State.agentStatus: AgentStatusProjection?` is computed, pure and `Equatable`, with
no timestamps, so its edge fires only on a real change. Built by
`AgentStatusProjection.make(sessions:needsInput:slotRunning:slotSession:showsTitles:profile:finishedByPush:)`
from `State.agentStatusInputs` (the raw inputs plus the list's connection):

- **Source = `SessionListFeature.State.statusSessions`**, the rows of EVERY server and profile,
  whatever the pills show (#63): `nil` until the first server of the process answered. Each
  answer replaces only the rows of its own server and profile. A search never touches it; the
  same `runningChanged` mutation that sets a row's `isActive` patches it, and an archive or
  delete takes the row out.
- **A server that does not answer ends nothing.** A silent one brings no rows; one that fails later
  keeps the rows it had until the app restarts, so its running chats still count. Only a server or
  profile that is gone from the list takes its rows with it.
- **`nil` means unknown**: no `home`, or no server answered yet. **A cached guess never starts
  anything**: the GRDB paint never feeds the projection.
- **Rules**: interactive sessions only (cron excluded); status from `needsInputSessionIDs` and
  the working flag, never `.unread` (the widgets paint no unread state, and a read flip must
  not churn the mirror). The live slot's running flag overrides its row's polled `isActive`,
  matched by the whole `ChatID` (server + profile + session id), and a delivered
  turn-end push overrides the slot's flag in turn (`finishedByPush`, see "Delivered pushes"
  below). A running or needs-input
  slot the list doesn't carry yet (a new chat's first turn) gets its own row (`slotSession`),
  titled by its first prompt, on any listed server.
- **Each row links under its own server and profile** (from its `ChatID`; no profile on a server
  without the profiles API). `WidgetSessionRow.id` is made of server, profile and session id, so
  the same session id on two servers gives two rows. The Live Activity content carries the headline's server the
  same way. A mirror file or an activity written before that has no server and still reads.
- **A removed server's rows go at once**, with its badge entries. An activity that headlines one of its
  chats moves on to the next active chat, or ends without the "Done". Before the first answer of any
  server the projection is `nil`, so `AppFeature.removeServer` writes an empty mirror itself.
- **Text is clamped**: every row's title and workspace keeps its first line, cut to
  `maxTextScalars` (120) Unicode scalars with an ellipsis, so an untitled session named by a
  pasted multi-KB prompt can't push the activity content past ActivityKit's ~4 KB limit.
- **Order**: needs input, then working, then `updatedAt` newest first, server order breaking
  ties. `rows` is capped at `WidgetSessionSnapshot.maxRows` (5); `activeCount` counts every
  needs-input or working row of the whole list; `headline` = the first active row.
- **`activityContent`** is `nil` when nothing is active. It carries the headline title only
  while "Show session titles" is on. `showsTitles` is part of the projection, so flipping it is
  a projection change: the Live Activity drops the title, the Home Screen widgets don't.

**One `.onChange(of: \.agentStatusInputs)`** in `AppFeature`, evaluated after every child
reducer (same pattern as `offersQuickActions`), is the only path that derives content: it
builds the projection only when an input moved and drives `syncMirror` and `syncLiveActivity`.
A `nil` projection HOLDS: no new content, never end. It is `nil` only while signed out or before
the first answer; a logout and a new user clear the surfaces themselves. The pills never move it.
The other paths only
restamp (the scene edges) or end / clear (the toggle off, the landing sweep, logout); a
delivered turn-end push only moves the inputs and applies them at once. Never add a writer in
`SessionListFeature` or `ChatFeature`.

## The App Group mirror

`WidgetMirrorClient` (`write` / `clear` / `reloadTimelines`) is the extension's ONLY data
source: a `WidgetSessionSnapshot` JSON file (`AppGroup.snapshotFileURL()`,
`widget-sessions.json`) in the App Group container.

- **Writes**: debounced 1 s on `continuousClock` (`surfacesSyncDebounce`), last-wins under
  `CancelID.mirrorSync`, so a list fetch landing next to a slot's running flip is one write.
  Each write reloads the sessions widget's timelines (`AppGroup.sessionsWidgetKind`). The file
  is written `.atomic`, so the widget never reads a torn file. A failed write is only
  debug-logged: the mirror is a non-authoritative cache the next change rewrites.
- **The snapshot** is versioned (`currentVersion = 1`). `decodeLeniently` reads a version
  header first and returns `nil` for corrupt bytes or a newer version; the provider treats a
  missing or unreadable file as `.signedOut`.
- **Logout**: `clearSurfaces` writes `.signedOut` (`isSignedIn = false`) and reloads, at every
  identity teardown that clears `pendingPushTap` (removing the last server, the retry screen's
  Log Out, re-auth's "Quit to start", a different-user re-auth with one server). It shares the sync cancel id,
  so a write still waiting out its debounce can't land after it.
- `liveValue` is the file-backed client over the App Group container plus
  `WidgetCenter.shared.reloadTimelines(ofKind:)`, iOS-guarded. `fileBacked(at:reloadTimelines:)`
  holds the file logic, so macOS tests cover it. `testValue`, the off-iOS `liveValue` and demo
  mode use `.noop` (every logout and list fetch reaches it).

## Staleness: `freshUntil`

The app vouches for what it wrote until `freshUntil`; past it nothing observes the agents.

- **Foreground writes**: `now + 8 h` (`foregroundFreshness`). It only bounds a crash or kill
  that skips the background edge.
- **`.background`**: written at once, not debounced (an idle app may be suspended within
  seconds): `now + (running slot ? 30 s : 0) + 10 s`. The stamp is kept in
  `State.backgroundFreshUntil` and reused by every edge write until `.active`, so a change
  during the grace window can't extend the promise.
- **`.active` after a real background**: clears the stamp and rewrites at once with
  `now + 8 h`, so the scheduled "Outdated" doesn't fire under a live app. A brief `.active`
  (Control Center, the notification shade) never left the foreground freshness and writes
  nothing.
- **Unknown under the same list**: `min(freshUntil, now + 10 s)` (`unknownFreshUntil`, see the
  edge above).
- **The widget**: `WidgetStaleness.timelineDates` = an entry for now plus an "outdated" entry
  at `freshUntil` while that is ahead; policy `.never` (the app reloads after every write).
  Exactly at `freshUntil` is already outdated. Past it, working / needs-input glyphs become the
  clock; titles stay.
- **The Live Activity**: `staleDate = freshUntil`, the same promise, so it reads "Outdated" at
  the same instant the widget does. Every update / end is debug-logged (`live.activity`, with
  the seconds until stale), so Diagnostics shows what the app last promised.

## Delivered pushes (the background wake)

Backgrounded, the app is blind: the socket drops after the grace window and the list poll
stops. The plugin's existing pushes are the only news, and the gateway marks the turn-end ones
(`complete`, `error`) `content-available: 1` (alert + background wake, still the generic
title/body + `session_id` — the privacy rule is untouched), so iOS hands such a push to
`application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`. `PushAppDelegate`
forwards it to `PushBridge.pushDelivered` (live-only: a push with no subscriber is dropped — a
relaunched process has no surfaces state, and its landing sweeps old activities anyway) and
calls the completion 3 s later, so the ActivityKit call and the mirror's 1 s debounced write land
before iOS suspends the app again. `PushClient.deliveredPushes` feeds
`AppFeature.deliveredPushReceived`:

- **Only while backgrounded, only a turn end** (`PushTap.endsTurn`: `complete` or `error`).
  In the foreground the app observes itself; an approval / clarify push is no turn end.
- **The list row is patched** exactly as a slot event patches it
  (`.home(.setSessionRunning(running: false))`); the next fetch overwrites it with server truth.
- **A slot still on its socket is left alone**: inside the grace window (`status == .ready`)
  the slot's events are the truth for its session, and the push for turn N can land after
  turn N+1 (a drained queue, another client) already started there. Only a socket-less slot
  is blind.
- **The socket-less slot's stale running flag and needs-input card are overridden** while its
  id is in `State.pushFinishedSessionIDs` (passed to the projection as `finishedByPush`; a
  turn that ended has no prompt open either). Only the slot's own session is marked; the mark
  goes on the slot's next `runningChanged` for it (a new turn, a foreground hydrate), on any
  slot change (`clearLiveChat`, `seatLiveChat`) and on every logout / user switch.
- **Then the activity syncs at once** (`liveActivitySyncDue`, no debounce: the wake is short).
  The last working session ending ends the activity "Done" (no stale date); with another agent
  still working the activity updates to it under the background promise, so it still reads
  "Outdated" once that passes.
- **Not guaranteed**: iOS may delay or drop a background wake (Low Power Mode, throttling) and
  never delivers one to an app the user swiped away; turns under ~10 s push nothing. The stale
  date stays the fallback.

## Live Activity lifecycle

`LiveActivityClient` (`areActivitiesEnabled`, `start`, `update`, `end`, `endAll`, `isActive`):
the live value wraps ActivityKit under `#if os(iOS) && canImport(ActivityKit)` and requests
with `pushType: nil`. `testValue` and the off-iOS `liveValue` are `.noop`, which reports
activities disabled; demo mode uses `.noop` reporting them allowed (the start throws and is
only logged). `AppFeature` decides everything in `syncLiveActivity`, so every transition is a
`TestStore` assertion.

- **`State.liveActivity: LiveActivitySeat?`** holds the id (nil while the start is in flight),
  the last content sent and the start's request token; `liveActivityID` is computed from it.
- **Start**: agents active, no seat, the pref on, the scene NOT backgrounded and iOS allowing
  activities. The seat is taken at once with a fresh token (`State.liveActivityRequests`), so a
  second change can't start a second activity. The start first runs `endAll`, so a previous
  activity's lingering "Done" never stacks. It is NOT debounced: `Activity.request` is
  foreground-only and the user may background within the second.
  `liveActivityStarted(id:request:)` adopts the id only for the seat with that token and
  catches up with anything that changed meanwhile (a restamp when backgrounded or unknown by
  then). A start failure is only debug-logged (`liveActivityStartFailed(request:)` frees that
  seat for the next change), never a banner.
- **Update**: debounced 1 s via `.liveActivitySyncDue` under `CancelID.liveActivitySync`, so a
  turn ending right before the next queued turn starts updates the activity instead of ending
  and restarting it. Unchanged content is not re-sent.
- **End**: nothing active → end with the last headline as `.done` content
  (`activeCount = 0`), dismissed after 5 min (`liveActivityDismissal`).
- **Scene edges restamp** the stale date at once (`.background` with `backgroundFreshUntil`,
  `.active` after a real background with `+8 h`). That `.active` first drops a seat whose
  activity iOS no longer shows (`isActive`: swiped away or timed out), then starts a missed one
  when agents are active and none is up. The background edge never starts one; a brief
  `.active` does nothing.
- **Unknown**: a projection going unknown under the same list restamps the activity's content
  with the short stale date (see the edge above); coming back restamps it.
- **Orphans end at once**: a start that lands with no seat (toggle off or logout mid-request)
  or for a seat another request took (a fast off→on — the token doesn't match) ends that
  activity immediately.
- **Every landing sweeps**: `landOnHome` ends every activity on screen. None can be this
  landing's (a start needs the first fetch, which comes after), so it belongs to a previous
  process, killed in the background or crashed, that nothing would ever update or end. A
  still-active agent restarts it after the first fetch.
- **Logout** (every `clearSurfaces` site) ends every activity and drops the seat.

## Settings toggles

Two device-local prefs in `PreferencesClient`, both default on: `liveActivityEnabled`
("Live Activity") and `liveActivityShowsTitles` ("Show session titles", shown only while Live
Activity is on). Rows, footer and seeding: `docs/features/settings.md`.

- **Off** → `endAll`, drop the seat, cancel a pending update. **On** → sync at once (starts
  if agents are active). Show-titles goes through the projection edge.
- Settings persists and delegates; the list forwards; `AppFeature` handles the delegate
  through `setLiveActivityEnabled`. `landOnHome` seeds both from prefs on every landing.
- **Titles off OMITS the title** from the activity content (the row shows only the status),
  not `.privacySensitive()` redaction. The Home Screen widgets are unaffected.
- `clearLiveActivityPrefs()` resets both on every full sign-out (`ServerDataCleaner.clearAll`). A different-user re-auth ends the activity but keeps the device prefs.

## Accepted residuals

- **Start is foreground-only.** A turn that starts while the app is backgrounded or killed
  (including one started from the desktop) gets no activity until the app is next opened.
  Pushing the activity (ActivityKit pushes) would need plugin and gateway work, and its content
  state would have to carry the session title through the gateway — against the generic-body
  privacy rule — so it isn't done.
- **A foreground crash or kill skips the background edge**, so the mirror stays "fresh" for
  up to 8 h and the widgets keep the last working / needs-input glyphs until the app runs
  again. The activity, stamped with the same 8 h, keeps its last status until the next landing
  sweeps it (or iOS's own Live Activity time limit ends it).
- **Other sessions' states follow the list's fetches.** A turn started or finished elsewhere
  (the desktop, another device) shows up at the list's next fetch or poll, not instantly. In
  compact the poll is stopped while a chat is pushed, so other sessions' rows can stay
  "Working" / "Needs input" in the projection until the user pops back to the list; once the
  app is backgrounded the surfaces read "Outdated" anyway.
- **Any app can open a `hermesmobile://` URL**, including the dictation, camera, photos and
  session links. Bounded: the app comes to the foreground, the mic indicator shows while
  dictating, and nothing is sent without the user.
- **Not verified on a device yet**: `OpenURLIntent` opening the app from the small widget and
  the controls on iOS 18 (fallback if not: one `widgetURL` new chat for the small widget and
  `openAppWhenRun` intents compiled into both targets for the controls); `.onOpenURL` cold and
  warm; a widget Camera / Photos tap while a sheet is up or being dismissed (the picker waits
  up to 2 s for the presentation to settle; one UIKit refuses finishes as an empty batch);
  the tinted and clear rendering modes (`widgetRenderingMode` can't be injected into a
  snapshot).

## Tests

- HermesWidgetKit (`swift test`, macOS): `LaunchIntentTests`, `SessionStatusTests`,
  `WidgetDeepLinkTests` (every case round-trips, malformed URLs → `nil`), `WidgetSnapshotTests`
  (lenient decode, cap, staleness boundaries, glyphs, timeline dates, mirror read),
  `AgentActivityPresentationTests`.
- HermesKit: `AgentStatusProjectionTests`, `AppAgentStatusTests`, `WidgetLaunchRoutingTests`
  (URL routing, `openSession`, stash, last-wins, logout, camera / photos),
  `WidgetSurfacesTests` (debounce on `TestClock`, background / foreground stamps, every Live
  Activity transition, orphans, the landing sweep, logout, delivered pushes), list
  `statusSessions` tests, `PushClientTests` (the delivery stream, `endsTurn`),
  `SettingsFeatureTests` (toggles), `PreferencesClientTests`.
- Snapshots (`HermesMobileTests/WidgetSnapshotTests.swift`): quick actions small / medium,
  accessory circular, sessions medium / large (light, dark, outdated, signed out, empty) with
  pinned relative times (`WidgetRelativeTime.fixed(now:)`), and the activity views (working,
  needs input, done, outdated, title omitted, expanded, compact trailing). The Settings rows
  are in `SettingsSnapshotTests`.
