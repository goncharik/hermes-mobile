# Architecture

Hermes Mobile is a **remote-control surface only** — no agent logic runs on the
phone. It talks to a self-hosted
[Hermes Agent](https://github.com/NousResearch/hermes-agent) over REST (session lists
and history)
and a WebSocket JSON-RPC gateway (the live turn: streaming, tool/status events,
approval/clarify requests).

## Repository layout

- **`HermesMobile/`** — the app target: a thin SwiftUI shell (views only). The
  project is defined by Tuist; the `.xcodeproj`/`.xcworkspace` are generated and
  gitignored.
- **`HermesKit/`** — a local Swift package holding the engine: models, dependency
  clients, and TCA reducers. This is where the logic lives. Built and tested
  independently with `swift test` (no simulator needed), which keeps the
  reducer/event-reduction test loop fast. It ships two library products: `HermesKit` and
  the Foundation-only `HermesWidgetKit`, which HermesKit re-exports.
- **`HermesWidgets/`** — the widget extension (#138). It links only `HermesWidgetKit`; its
  `Sources/Views/` are also compiled into `HermesMobileTests` for snapshots. Packaging
  rules: `docs/features/widgets.md`.
- **`HermesMobileTests/`** — an iOS XCTest target for SwiftUI snapshot tests
  (separate from the SPM suite).
- **`Probe/`** — non-shipping harnesses, never referenced by `Project.swift`: a Swift script
  that verifies the Hermes wire protocol against a real server (its `Probe/fixtures/` output is
  gitignored), and the committed `Probe/LoopbackSpike/` OAuth loopback spike. See
  [`../Probe/README.md`](../Probe/README.md).

## Feature tree (TCA reducers, in `HermesKit`)

```
AppFeature                 // root nav + launch auto-connect; onboarding until connected
│                          //   (a RETRYABLE launch failure raises ConnectionFailedFeature instead);
│                          //   presents ReauthFeature on .sessionExpired (identity-aware routing);
│                          //   owns the LIVE-CHAT SLOT (liveChat: ChatFeature.State? via .ifLet)
│                          //   and a nav path of thin ChatScreen markers — slot teardown (idle
│                          //   pop, detached turn end, replacement, archive, delete, logout) is
│                          //   AppFeature policy, never a view event; owns the layout regime
│                          //   (.compact stack | .regular split view, reported by the shell)
│                          //   and isChatDetached = compact && empty path (#80)
├─ ConnectionFeature       // onboarding flow parent (#136): Welcome root + a ConnectionPath
│  │                       //   stack; records lastProbedCapability, re-emits .connected
│  ├─ ServerStep           // ServerAddress → probeStatus over the candidates (:9119 fallback)
│  │                       //   → typed ProbeFailure cards, or .probeSucceeded(ServerProbe)
│  └─ SignInStep           // capability-derived layout (password / OAuth-only / token) +
│                          //   the token, password and OAuth effects (docs/features/onboarding.md)
├─ ConnectionFailedFeature // launch-only "can't reach the server" retry screen (ifLet slot):
│                          //   raised when the launch probe fails for a reason that isn't a
│                          //   verdict on the credentials — i.e. EVERYTHING except 401/403
│                          //   (see ConnectionFailedFeature.isRetryable) — keeping the
│                          //   stored session; manual Retry + foreground auto-retry (the
│                          //   foreground supersedes an in-flight probe rather than being
│                          //   swallowed); delegates connected / credentialsRejected /
│                          //   logoutConfirmed (the logout clearing lives in AppFeature)
├─ ReauthFeature           // re-auth modal: fixed URL, prefilled identity, password/token field
│                          //   or (.oauth) a single "Continue with …" button;
│                          //   same-user resume vs different-user switch vs Quit→onboarding
├─ SessionListFeature      // one list over every server and profile (ListServer, SessionScope),
│  │                       //   narrowed by the server + profile pills (SessionFilter); push card +
│  │                       //   tips row (docs/features/onboarding.md) + pinned + update-date
│  │                       //   sections + Cron Jobs tab / search / create; pin + archive/rename/
│  │                       //   delete on the row's own server and profile; a line per server with
│  │                       //   a problem; working-glow auto-poll; the Settings tab + Archived +
│  │                       //   AddProfile sheets
│  ├─ SettingsFeature      // five-group Form; the Add server sheet (ConnectionFeature);
│  │                       //   SettingsPath stack → ServerPageFeature (one server: sign-in,
│  │                       //   updater, profiles, push plugin, remove) / AppIconPickerFeature /
│  │                       //   DiagnosticsFeature (live debug log + copy report) /
│  │                       //   AcknowledgementsFeature (docs/features/settings.md)
│  ├─ ArchivedSessionsFeature // archived list (?archived=only); restore + open delegate +
│  │                       //   immediate delete — the `deleted` delegate carries the rollback
│  │                       //   payload and the PARENT list runs the DELETE round-trip (a
│  │                       //   presented sheet's effects die on dismissal); `deleteUnsupported`
│  │                       //   mirrors the capability flag
│  └─ AddProfileFeature    // create-then-PUT-soul; inline name validation + server-400 banner
├─ ChatScreen              // navigation-path marker ONLY (session key, no behavior) — pushing/
│                          //   popping it never creates or destroys chat state; COMPACT-ONLY
│                          //   (in regular the slot is the detail column, the path stays empty)
└─ ChatFeature             // SLOT-rooted (composed via .ifLet, NOT a path element), so a running
                           //   turn's socket + streaming effects survive nav pops; owns the WS
                           //   lifecycle + streaming reduction; also folds in approvals,
                           //   clarify/sudo/secret, the turn fold (FoldExpansion) + tool-detail
                           //   sheet, the model/reasoning
                           //   picker, reconnect
```

## Dependency clients

All side effects go through `@DependencyClient` structs (each with a `liveValue` and
a `testValue`/`.inMemory()` variant). Storage and transport are per server: `ServerConnection`
carries a `ServerID`, a chat is a `ChatID` (server + profile + session id), and the server list,
migration and clearing live in `docs/features/servers.md`.

- **`HermesRESTClient`** — status, sessions, archived sessions (`?archived=only`), search,
  archive/rename (`PATCH /api/sessions/{id}`), delete (`DELETE /api/sessions/{id}`), voice
  (`POST /api/audio/transcribe`; `POST /api/audio/speak`, the read-aloud synthesis, with a
  per-request timeout scaled by text length, #74), plus the auth endpoints: `passwordLogin`,
  `nativeTokenExchange`/`nativeRefresh` (`/auth/native/…`), the onboarding `probeStatus`
  (`/api/status` classified into a typed `ProbeFailure`, #136), and a best-effort `logout` —
  this client's one deliberate exception to "surface RPC failures", since it fires after the
  app has already discarded its credentials (the logout's push unregister swallows on the
  same reasoning). Session-scoped
  reads/mutations take an optional `profile`: the literal selected name (incl. `"default"`)
  when the agent has the profiles API, omitted only without it (#114).
- **`HermesProfileClient`** — profile CRUD + SOUL.md (`PUT /api/profiles/{name}/soul`) +
  profile-scoped session lists (`GET /api/profiles/sessions?profile=`). Capability-gated: a
  404 from `GET /api/profiles` hides the selector.
- **`HermesGatewayClient`** — WebSocket JSON-RPC connect/send. The socket is one
  long-running cancellable effect; reconnect/backoff lives in the reducer (testable
  with `TestClock`). Each `send` enforces a per-request timeout (default 30s) so a
  stuck/never-acking RPC throws `GatewayError.timedOut` instead of hanging forever.
  `connect` yields `GatewayFrame`s: each event with its `session_id` / `seq` envelope (see
  "Event frames and the replay cursor" below); it holds no replay logic.
  On the `gateway.ready` frame it sends one `client.capabilities {server_requests: true}`
  per connection and holds the ready frame until that settles or a 5 s cap fires, so the first
  `session.resume` / `session.create` goes out advertised (see "Server→client requests"
  below). Inbound server requests are routed on the receive loop: a rendered prompt is
  yielded as `GatewayEvent.serverRequest`, everything else is skipped, declined or left
  alone per the decline matrix. Every outbound JSON-RPC frame uses
  `JSONRPCRequest.wireEncoder` so wire formatting is consistent.
  `connect` branches on the `AuthSession`: `.token` → `?token=` (byte-identical to the
  legacy path); `.cookie` and `.bearer` SHARE one branch → mint a fresh single-use `?ticket=`
  via `POST /api/auth/ws-ticket` per connect (never cached), the regimes differing only inside
  `mintTicket` (cookie jar vs `Authorization: Bearer`). A `401` from the mint surfaces as
  `GatewayEvent.authExpired` (non-retryable → `.sessionExpired`); other mint failures are
  `.ticketUnavailable(cause:)` (transient → reducer backoff). Any end the client didn't ask
  for — a failed mint, a refused upgrade (Starlette answers a pre-accept close with HTTP 403,
  read off the task's response), a close frame's code + reason, a transport error — is yielded
  as a synthetic `GatewayEvent.connectionFailed(detail:)` just before the stream finishes, so
  the diagnostics log records it (#193); the reducer ignores it and `.gatewayClosed` still
  drives the backoff. A client-initiated `disconnect`/teardown yields nothing.
- **`OAuthLoginClient`** — the whole browser leg of the native PKCE flow behind one
  `signIn(baseURL, provider)` call: PKCE + state → a `LoopbackCallbackListener` (`NWListener`
  on IPv4 `127.0.0.1`, ephemeral port) → `ASWebAuthenticationSession` → the loopback callback →
  `POST /auth/native/token` → a `BearerSession`. The orchestration is extracted behind an
  injected `NativeLoginDriver` so it is testable on macOS without a browser; only
  `ASWebAuthenticationSession` sits behind `#if canImport(UIKit)` (the listener builds and is
  socket-tested on macOS). Details: `docs/features/oauth-sign-in.md`.
- **`BearerTokenStore`** — not a `@DependencyClient` but a lock-isolated `Sendable` **class**:
  the single owner of one server's `.bearer` token pair and the only refresh path
  (single-flight, persist-before-publish, generation-superseded rotations). `\.bearerTokens` is
  the registry `BearerTokenStores`, whose `store(for:)` gives each server its store; `liveValue`
  is the process-wide `.live`, `testValue` a fresh registry.
- **`ServerTransports`** — one `URLSession` with its own cookie jar per server, plus `probe` for
  requests made before a server exists. Every live client takes its session from here.
- **`KeychainClient`** — the persisted `AuthSession` (the only secret), one item per server: a
  static `.token`, a `.cookie(CookieSession)` carrying the rotating session cookies + username +
  provider, or a `.bearer(BearerSession)` carrying the access/refresh pair + expiry + provider +
  `user_id`. `saveSession`/`loadSession` round-trip the whole session (cookies rehydrate into the
  server's jar on launch). A read answers found, not found or unreadable (`KeychainRead`), and
  only "not found" means signed out.
- **`ChatSnapshotClient`** — a **non-authoritative** instant-paint cache + turn-start anchor,
  backed by GRDB (the store uses a private `DatabaseQueue` directly,
  not a shared `defaultDatabase`) and kept entirely behind the client boundary (read
  once, no reactive `@FetchAll`). It persists each session's latest transcript tail, model, reasoning,
  usage, and a per-session turn-start timestamp so a cold open can paint immediately before the
  server responds. The cache can only make the UI appear *faster*, never *differ* from the
  server: on hydrate the server wins, cached rows are replaced wholesale (no merge/dedup), and
  the whole store is wiped on every full sign-out (removing the last server, Log Out on the retry
  screen, Quit on the re-login sheet). One server's part is wiped when that server is removed
  (`docs/features/servers.md`, "Removing a server") and when another user signs in there: a
  re-login as a different user, or a sign-in after rejected credentials (below). A snapshot write
  runs in an effect, so it goes through `unlessWiped`: one still in flight at the wipe of its
  server is dropped, never written back. `.inMemory()` test variant.

  The same store holds the **unsent composer drafts** (#183): the `drafts` table, keyed by
  server + profile + stored session id (a missing profile name is stored as `default`), text only, no
  staged attachments. A draft is not a cache: it never goes to the server, so this is the only
  copy. It is saved with the snapshot (`persistSnapshotNow`) exactly as typed; blank text
  removes it, and an edge on the composer becoming blank removes it at once, whatever emptied
  it. Draft writes run synchronously in the reducer, so a late save can't bring a sent draft
  back. A new chat with no saved session stores none. The 50-session eviction and
  `deleteSnapshot` leave drafts alone; they have their own cap (the 200 newest; both caps count
  per server) and go on the
  server-confirmed delete (`docs/features/session-list.md`).

  **Rejected credentials (401/403 at launch or on Retry) wipe nothing** (#62): the same person
  often comes back with a new password or token. `AppFeature.fallBackToOnboarding` remembers the
  connection in `rejectedConnection`, and the next onboarding sign-in is compared with it before
  the list is built (a replayed push tap opens a chat, and so reads the store, during the landing).
  Anything but the same server and the same user clears the rejected server
  (`ServerDataCleaner.clear`; another server also drops it from the list): cookie → username,
  bearer → `user_id` (an unknown id is another user), token → always the same user (token mode has
  no identity, as in `ReauthFeature`), another auth regime → another user. Every landing and every
  logout forgets it.

  **Drafts follow a profile rename or delete made in the app**, once the server confirms it.
  Rename: `moveProfile` gives them and the snapshots the new name (both names hold a draft for one
  session → the newer stays), and in the same reduction a live slot's `profileName` changes, so its next save can't go
  under the old name. The rename itself is confirmed-first, not optimistic: the list and the pills'
  choice keep the old name until the reply, so a session opened meanwhile saves
  under the old name and a failed rename leaves its text in reach. Nothing is ever moved back: the
  new name can belong to another profile. (A profile refresh can bring the new name before the
  reply; a blank composer opened under it takes in the moved draft.) Delete: `deleteDrafts` removes
  that profile's drafts, and a live slot of it saves none from then on (`isProfileDeleted`). A
  failed rename or delete changes nothing.
- **`PreferencesClient`** — non-secret prefs. The server list (the first entry is the one the app
  runs). Per server: per-chat seen counts, pinned chats, the last used profile, whether it has
  profiles, the owned agent update. Device-wide: the last used server, the choice of the list's pills,
  the order of the pins across servers, the default swipe action, the read-aloud toggle
  (`hermes.auto-speak-replies`, #74), the push-card snooze, the hidden onboarding tips
  (`hermes.onboarding-tips-dismissed`, #136). All cleared/reset on logout.
- **`TTSClient`** — read-aloud playback (#74): `play(data, mimeType)` plays one
  `AVAudioPlayer` clip on a `.playback` session (15 s stall watchdog; an audio-session
  interruption throws `.interrupted`), `stop()` is idempotent and returns after the session
  deactivation attempt. A dumb player — the state machine lives in `ChatFeature`. Pure
  `TTSAudio.parse(dataURL:)` sits outside the `#if canImport(UIKit)` guard. Details:
  `docs/features/read-aloud.md`.
- **`IdleTimerClient`** — `setDisabled(Bool)` over `UIApplication.isIdleTimerDisabled`; the
  reducer's `wantsScreenAwake` predicate owns the keep-awake policy (#74).
- **`PushClient`** — push notifications: `requestAuthorization`/`authorizationStatus`,
  device-token registration as an `AsyncStream<String>` (lowercase-hex, re-emits on OS token
  rotation), an `incomingTaps()` stream of `PushTap` values (carrying `session_id` + optional
  `type`; a tap that fires before any subscriber — launch-from-push, #46 — is buffered in
  `PushBridge`, last-wins, and drained consume-once by the first subscriber), and badge
  control (`setBadgeCount`). The `liveValue` is iOS-only-guarded
  (`#if canImport(UIKit)` over `UNUserNotificationCenter` + `registerForRemoteNotifications`,
  fed by the process-wide `PushBridge` from the app-delegate adapter); the non-iOS fallback is
  `testValue`, plus an `.inMemory()` variant. Pure helpers (hex encoding, the compile-time
  `apnsEnv`, payload parsing, foreground-suppression decision) **and `PushBridge` itself**
  (Foundation-only: `NSLock` + `AsyncStream`, with `onTermination`-pruned subscriber lists so
  a cancelled observer can't strand a dead continuation and defeat the tap buffer) live
  outside the guard so they are unit-tested on macOS.
- **`LaunchIntentClient`** — App Intent launch requests (#93): an `incoming()` stream of
  `LaunchIntent` values fed by the process-wide, Foundation-only `LaunchIntentBridge` (the app
  target's intents call `received(_:)`; same consume-once, last-wins launch-race buffer as
  `PushBridge`, so the `liveValue` needs no UIKit guard). `AppFeature` observes it next to the
  push-tap observer. Contract: `docs/features/app-intents.md`. `received(url:)` maps the
  widgets' `hermesmobile://` deep links (#138) into the same stream.
- **`WidgetMirrorClient`** / **`LiveActivityClient`** (#138) — the App Group mirror the widget
  extension reads and the aggregate ActivityKit Live Activity, both driven from `AppFeature`.
  Live values iOS-guarded; test values are `.noop`. Members and contract:
  `docs/features/widgets.md`.
- **`BackgroundTaskClient`** — a finite background-execution window (~30s) wrapping
  `UIApplication.beginBackgroundTask`/`endBackgroundTask`: `begin(name) → AsyncStream<Void>`
  yields exactly once if iOS expires the window early (then finishes; a normal end finishes
  without a yield), `end()` is idempotent. The client owns the mandatory end-on-expiry
  bookkeeping (every begun task is ended exactly once — explicitly, by replacement, or inside
  the generation-scoped expiration handler). `liveValue` is `#if canImport(UIKit)`-guarded
  (no-op elsewhere); `.inMemory()` exposes a test-drivable `expire()` plus begin/end spies.
- **`PasteboardClient`** — copy.
- **`FilePreviewClient`** — the three `/api/fs/*` routes behind the file preview sheet
  (`read-text`, `read-data-url`, streamed `download` into a per-download temp folder, plus
  `removeTemp`); same `resolveAuth`/`serverDetail` transport, deliberately no capability flip.
  Contract: `docs/features/file-preview.md`.
- **`DebugLogClient`** — an event ring buffer for the in-app debug log; `note(type, summary)`
  adds free-text client entries to the same ring (a swallowed `session.events.since` failure,
  #98).
- **`AppIconClient`** — the alternate app icons: bundle catalog, current icon, `set`.
  Contract: `docs/features/settings.md`.
- **`BundleInfoClient`** — app version/build, iOS version and device model for the feedback
  links and the diagnostics report. Contract: `docs/features/settings.md`.

## Wire protocol

### Auth regimes

The server has **three distinct auth regimes**, modeled by `AuthSession`
(`.token` | `.cookie(CookieSession)` | `.bearer(BearerSession)`) so downstream clients adapt
transport without scattering regime checks. `/api/status` is public (used to validate a server
URL and to probe capability before login).

- **Token mode** (`.token`) — loopback/`--insecure` servers (`auth_required` absent/false).
  REST authenticates via the `X-Hermes-Session-Token` header; WS via `…/api/ws?token=<token>`.
  The token never expires. **This path is byte-identical to the legacy single-token client**
  (a hard backward-compat requirement) — request shapes are unchanged (an agent without the
  profiles API still gets no `profile` param) so old servers behave exactly as before.
- **Gated mode** (`.cookie`) — public-bind servers with `auth_required=true` and a
  password-capable provider. Login is `POST /auth/password-login` `{provider, username,
  password}`; the server returns rotating session cookies via `Set-Cookie` (`hermes_session_at`
  ~12h, `hermes_session_rt` 30d, HttpOnly). REST then authenticates via the server's own cookie
  jar (`ServerTransports`); the
  WebSocket rejects `?token=`, so each connect mints a fresh single-use `?ticket=` via
  `POST /api/auth/ws-ticket` (cookie-authed, 30s TTL) — **never cached**. Token refresh is
  **transparent**: the server middleware re-mints the access cookie whenever a valid refresh
  cookie is presented, so there is no client refresh endpoint — we persist + resend the jar and
  capture refreshed `Set-Cookie`.
- **Gated mode** (`.bearer`, #19) — the same gated servers, signed into with OAuth through the
  gateway's RFC 8252 native-app flow (`/auth/native/authorize|token|refresh`). The browser leg
  runs in an `ASWebAuthenticationSession` against a loopback `redirect_uri` the app serves
  itself; the token exchange yields a `BearerSession` (`accessToken`, `refreshToken`,
  `expiresAt`, `provider`, `userID`). REST authenticates via `Authorization: Bearer`; the WS
  uses the same per-connect `?ticket=` mint as the cookie regime (the two SHARE the `connect`
  branch). Refresh is **explicit and client-side** — there is no server-side re-mint on this
  path — and is owned entirely by `BearerTokenStore`.

**`RequestAuth` is the one place an auth header is written.** `.none | .sessionToken | .bearer`,
resolved per request by `resolveAuth(for:session:tokenStore:)`: `.token` →
`X-Hermes-Session-Token`, `.cookie` → `.none` (the jar carries it), `.bearer` → a token from
`BearerTokenStore.validAccessToken(refresh:)`, whose `authExpired` becomes `RESTError
.unauthorized` so the existing 401 routing holds. `HermesProfileClient` shares the same
resolver.

**`BearerTokenStore` is the single owner of a server's bearer pair** and the only refresh path:
single-flight (the portal's refresh-token reuse detection revokes the session on a concurrent
double-refresh), persists the rotated pair *before* publishing it, and supersedes in-flight
rotations via a generation counter on `seed`/`clear`. It has exactly one synchronization
domain — see the rule stated on the type itself. A refresh 401
clears the store and throws `GatewayError.authExpired`; anything else (503, transport) rethrows
with the tokens intact so backoff can retry. **Ordering contract:** `rest.logout` and
`rest.unregisterPush` both authenticate through the store, so both must fire BEFORE the store's
`clear(claim:)`.

**Capability probe.** `ServerAuthCapability(from: status, providers:)` is a pure mapper over
`/api/status` (`auth_required` / `auth_flows`) + `GET /api/auth/providers` into a struct:
`passwordProvider`, `oauthProviders`, `supportsNativeFlow`. It drives the onboarding
Sign in step's layout (`SignInStep.State.Layout`: password first with provider buttons under
"or", OAuth-only, or token). A gated server with no providers (a providers 404 / unreachable
endpoint on older servers, or an empty list) falls back to `.tokenOnly`. A provider button needs positive evidence on BOTH halves — an OAuth provider
*and* `native_pkce` in `auth_flows`. Full contract, including the notice a provider-advertising
gateway without `native_pkce` gets: `docs/features/oauth-sign-in.md`.

**Onboarding (#136)** is a three-step stack, Welcome → Server → Sign in, over
`ConnectionFeature`'s `ConnectionPath`. The Server step parses the typed text into a pure
`ServerAddress` (network kind, candidate URLs with the `:9119` fallback for http without a
port) and probes it with `HermesRESTClient.probeStatus`, which classifies the raw
`URLError`/HTTP answer into a typed `ProbeFailure` (one card per case) instead of flattening it
to `RESTError`. The success is a `ServerProbe` carrying the URL that answered, and Sign in
connects to and saves that URL. Popping Sign in cancels its effects, including an OAuth
attempt. The launch path keeps `rest.status`/`RESTError`. Entry points, the failure table, the
Local Network hint, the push card and the tips: `docs/features/onboarding.md`. Settings runs the same
two steps in a sheet to add another server (`State(adding:)`).

**Persistence + re-auth.** The `AuthSession` (cookies + username + provider, the bearer pair, or
the bare token) is stored in `KeychainClient` and rehydrated on launch — a `.bearer` restore
seeds the server's `BearerTokenStore` BEFORE the probe. A Keychain that can't be read raises the
retry screen, whose Retry reads it again (`docs/features/servers.md`). When the gated WS ticket mint returns `401`, or a
bearer refresh does, the session is fully dead → `ChatFeature` raises `.sessionExpired`;
`AppFeature` pauses reconnect and presents `ReauthFeature`. Outcome routing uses a pure identity
compare (normalized username for `.cookie`, `user_id` for `.bearer`): **same user** → dismiss +
reconnect in place; **different user** → pop to the session list, force a reload, and clear
identity-scoped prefs (with several servers: only that server's data, `docs/features/servers.md`);
**Quit** → full logout → onboarding, or with several servers **Not now** → the sheet closes. Token mode reuses the same modal
with a token field (identity compare skipped); the OAuth variant is a single
"Continue with <provider>" button.
The gated foreground-reconnect flow shares the same `connect` (which re-mints the ticket) — see
backlog **#18** (session state-sync).

**Launch-probe failures split by kind (#62).** Only with one added server: with several the list opens
at once and each server reports its own problem. The auto-connect probe's error decides the
landing. `RESTError.init(transport:)` — the single funnel every request helper's transport
`catch` uses, and the one `asRESTError` defers to for a raw error — maps the
device-has-no-network `URLError` codes (`.notConnectedToInternet` / `.dataNotAllowed` /
`.internationalRoamingOff`) to `.offline` and every other transport failure to `.unreachable`.
`ConnectionFailedFeature.isRetryable` is then the ONE routing rule, shared by `AppFeature`'s
launch handler and the retry screen's own failure branch, and it is inverted from the obvious
one: **only a credentials verdict — 401 (`.unauthorized`) or 403 — keeps the pre-existing
prefilled-onboarding fallback; everything else raises `ConnectionFailedFeature` with the stored
`AuthSession` untouched.** A stored connection was a working Hermes agent when onboarding
persisted it, so a launch failure that isn't 401/403 — a proxy's `502`/`503`/`504`, the agent's
own `500`, a vanished route's `404`, a `429`, a captive portal's HTML (`.decoding`) — means the
network or the server changed, not the saved sign-in. The screen offers Retry, a foreground
auto-retry (`.sceneBecameActive`, which SUPERSEDES an in-flight probe rather than being
swallowed by `isRetrying` — a probe whose result never lands would latch the spinner), the
`AgentSetupGuideView` help sheet (a tertiary link, view-local `@State` as in onboarding)
and a confirmed Log Out (the clearing itself lives in `AppFeature`). Its reason line splits a
`.server` status three ways — a 5xx (`500..<600`) and the transient refusals 408/425/429 may
clear on their own, every *other* 4xx repeats identically and so surfaces the server's own
`detail` (sanitized: markup dropped, first line, ~200 chars, since `serverDetail(from:)` falls
back to the whole body), which is what makes the agent's host-header `400` actionable instead
of a futile retry loop. The probe is `HermesRESTClient.validateConnection` (the list's one-row
`GET /api/sessions` page) so its failure is a `ConnectionFailure`: the same `RESTError` as
`reason` for all the routing above, plus a secret-free `detail` line naming the step and the
raw cause the `RESTError` funnel flattens (`GET /api/sessions: URLError -1001 timedOut`,
`… HTTP 502 <detail>`), shown under the screen's **Details** disclosure and written to the
diagnostics log as `connect.failed` (#193). Never a URL, header, cookie or
`localizedDescription` — `ConnectionDiagnostics` builds it from codes only. The launch probe is **once per process**
(`AppFeature.State.didRunLaunchProbe`), and scope is the launch path only: manual login keeps
the onboarding Server step's typed failure cards (`ProbeFailure`, each with a setup-guide
button) and a post-login drop keeps the chat reconnect banner. The credentials-verdict
fallback lands on the Server step for the stored URL, which probes on its own and then opens
Sign in with the token prefilled (`ConnectionFeature.State(recovering:token:)`). An `.offline`
failure on a satisfied network path keeps this routing but gets an online reason line and a
` (network path satisfied)` detail suffix (#205, `docs/features/onboarding.md`).

A few protocol facts that shape the reducer (verified against the real Hermes source,
not assumed):

- **Streaming has no message id.** The fold tracks a single in-flight assistant row,
  created lazily on the first delta — a `message.start` with no text would otherwise
  render as an empty bubble. The `session_id` lives on the event *frame*.
- **`message.interim` segments a turn.** `{text, already_streamed, turn_id?, segment?}` seals
  the streaming row as interim commentary; the next `message.delta` starts a new row. A seal
  stamped with `turn_id` + `segment` dedups a re-send, and `message.complete`'s
  `response_reused` stops the final text from landing twice. A turn's FINAL reply is its last
  assistant row (`turnSpans`), and only it gets the action bar, branch and read-aloud.
- **`thinking.delta` is the agent's spinner, not reasoning.** Its frames (`ಠ_ಠ pondering…`,
  provider-wait lines) are rewrites: they replace the transient `turnActivityLabel` shown on the
  turn header and never reach a row. Reasoning comes only from `reasoning.delta` /
  `reasoning.available`, one `.reasoning` row per burst (a tool, a new tool result or an
  assistant delta closes the burst). `status.update` is the live header's caption
  (`turnStatus`).
- **Tool events carry structure.** `tool.start` brings `args` (plus `context` / `args_text`),
  `tool.complete` a parsed JSON `result` (plus `result_text`, `inline_diff`); the two merge on
  `tool_id`. The turn fold, run summaries and per-tool bodies built from them:
  `docs/features/tool-calls.md`.
- **Decode leniently.** Unknown event `type`s decode to `.unknown` and never crash.
- **`review.summary` is live-only** (#47). The background self-improvement review emits it
  to the session's own socket but never writes it to session history, so the chat renders
  it as an ephemeral system row — the next hydrate (`session.resume`) replaces the
  transcript wholesale and the row disappears, until an upstream hermes-agent change
  persists it.
- **Pin order is device-local** — an ordered `[ChatID]` per server in `PreferencesClient`;
  membership syncs with the server (`docs/features/session-list.md`). **Archive is server-side**
  (`PATCH /api/sessions/{id}` `{"archived": …}`), done optimistically.
- **Rename is server-side**, optimistic with rollback (mirrors archive): the session
  list uses `PATCH /api/sessions/{id}` `{"title": …}` over REST; the chat screen uses
  the `session.title` gateway method. Delete is server-side too
  (`DELETE /api/sessions/{id}`, capability-gated); the full contract lives in
  `docs/features/session-list.md`.
- **Profiles are device-local with per-call scoping** — the list shows every profile of every server,
  and each request names the profile of the row or chat it is about; we never call
  `POST /api/profiles/active`. The rows of one profile come from `GET /api/profiles/sessions?profile=`, and an optional `profile` param threads
  into `session.create` and every session-scoped gateway RPC, the archived sheet, search, cron,
  session-scoped archive/rename/delete/unread (REST), and the three `/api/fs/*` file preview
  routes (`docs/features/file-preview.md`). On the gateway every frame with a `session_id` is
  built by `GatewayParams.session` (#212), which adds `profile` only on the methods whose Hermes
  contract declares it (`GatewayParams.profileScopedMethods`: `prompt.submit`, the uploads,
  `session.resume`/`activate`/`events.since`, `config.set`, `model.options`, the slash pipeline,
  …): Hermes `Params` are `extra="forbid"`, so the legacy
  `clarify`/`sudo`/`secret.respond` answers keep their profile-less shape. `session.mutate`
  carries `profile` although its contract doesn't declare it: a session-authority host picks the
  owning profile from the key and strips it before the contract check
  (`gateway/session_controls.py`, v0.22.1+; Desktop sends it too). Without it the launch profile
  refused a model pick or branch in another profile's chat with `not_found` (r71). A multi-profile
  gateway routes a profile-less call to its launch profile, so an RPC on another profile's
  session would fail (`model.options` → `not_found`, `prompt.submit` → `permission_denied`).
  `request.answer` (keyed by request id, no `session_id`) is unchanged. Whenever the agent has
  the profiles API,
  that param is the **literal** name — including `"default"`; it is omitted only when
  the API is absent, so those agents stay byte-identical. The server reads an omitted profile
  as the dashboard's **launch** profile, not `"default"` (#114): under `hermes -p work
  dashboard` an omitted param would mutate/resume `work`'s sessions while the row is
  `default`'s. The capability verdict is persisted per server (`saveProfilesSupported` on every
  successful profiles probe, cleared on its 404 and on logout) and seeds `profilesSupported` before the
  probe answers (`ListServer`). So the probe runs on its own cancel id per server, never a list
  load's: a load (the 10 s poll, a refresh) landing before a slow `/api/profiles` would kill it
  silently, leaving the pill with an empty menu until the next `.task`. A new chat's target and
  reusable seat compare profiles by wire value, so a new chat dialled `nil` before the
  first probe after login is created again under `"default"`. Rows, pins and guards are keyed by
  `ChatID`, where an omitted profile and `"default"` are the same. Search is scoped like the
  desktop's, to what the pills show. The desktop's per-profile color is intentionally omitted.
- **Slash commands have their own pipeline** — `commands.catalog` (discovery,
  capability-gated like attachments) → `slash.exec` → `command.dispatch` fallback. A
  *successful* `slash.exec` can itself answer a typed dispatch directive (the server routes
  `/retry`-style pending-input commands and skill bundles through `command.dispatch`
  internally), so the exec result is parsed as a directive first — desktop parity. The
  dispatch fallback is skipped whenever re-issuing it could execute the command twice: a
  `-32601`, a transport-shaped failure, or a name the server routes internally. Exec output
  is **ephemeral** (never in `session.resume` history), but slash commands DO mutate history
  (`/undo` rewinds, `/compress` rewrites, `/retry` truncates), so a completed command runs
  the full server-authoritative hydrate and carries the ephemeral output rows across the
  wholesale replace. The pipeline's RPCs get a 120s budget (vs the 30s default): `slash.exec`
  can block the gateway for minutes.

### Event frames and the replay cursor (#98)

Since v2026.8.27 the server stamps every session event (`"method":"event"` with a non-empty
`params.session_id`) with a per-session `params.seq`, monotonic from 1, and keeps recent events
in an in-process ring (512 events / 4 MiB per session, 64 sessions; eviction raises a truncation
watermark rather than leaving a silent hole). Session-less globals (`gateway.ready`,
`sessions.changed`, `skin.changed`) and server→client request frames are never stamped;
`request.cancel` is an ordinary event and is.

- **Frame envelope.** `connect` yields `GatewayFrame {event, sessionID, seq, replayEpoch,
  sessionAuthority}`; `GatewayEvent` itself is unchanged. `seq` decodes only from a
  non-negative integral number (anything else is absent). `replay_epoch` and
  `session_authority` are read from the `gateway.ready` payload only. Client-synthesized events
  (`.serverRequest`, `.serverRequestFailed`, `.serverRequestsUnavailable`, `.authExpired`) carry
  no envelope data. `GatewayFrame(eventObject:)` decodes the bare `{type, session_id, seq,
  payload}` object, the shape shared by a live frame's `params` and each `session.events.since`
  element, so live and replayed events decode through one path.
- **Held-ready epoch.** The advertisement gate holds the `gateway.ready` frame itself
  (`heldReady`), not a flag, so the `.ready` it releases (on the acknowledgement or the 5 s cap)
  still carries its epoch and authority flag.
- **Cursor.** The socket effect sends `.gatewayFrame`: it applies the ready rules, advances
  `ChatFeature.State.replayCursor` (`sessionID` + `seq`), then reduces exactly as `.gatewayEvent`.
  A stamped frame advances the cursor only when `seq > cursor.seq` (the event reduces either
  way); a frame for another session id replaces it; a seq-less frame never touches it, so an
  older agent never sees a replay RPC. The cursor is per slot and in memory only: it survives
  `.gatewayClosed`, the backoff redial, `.teardownSocketOnly`, `.resumeAfterReauth` and the
  foreground/reattach re-hydrates, dies with the slot, and is never persisted (a cold launch
  always hydrates). A resume that answers a re-minted live id (an idle session reaped after the
  ~20 s orphan grace) leaves the old cursor unmatched: that reconnect has already read the old id,
  and the next drop hydrates plainly unless the new id's first stamped frame has started a fresh
  cursor by then.
- **Epoch.** `replay_epoch` is a per-process uuid: a gateway restart changes it and resets every
  counter. A ready (or an `events.since` reply) carrying a different epoch than the stored one
  drops the cursor and adopts the new epoch; one without an epoch (older agent) leaves both
  alone. `session_authority: true` (a canonical session-authority host, v0.22.3+) is per
  connection, reset by every ready, and switches replay off: such a host wants a per-session
  epoch the app does not track and would always answer `snapshot_required`.

How the reconnect uses the cursor: "Session re-hydration" → "Reconnect event replay" below.

### Server→client requests (prompt protocol v7, #97)

Since v2026.9.14 Hermes delivers every blocking prompt (approval, clarify, sudo, secret, and
window-owned bridges like `terminal.read`) as a JSON-RPC request from the server:
`{"jsonrpc":"2.0","id":"srq-…","method":"<kind>","params":{…}}`. Older agents (v2026.9.11 and
before) send `*.request` events answered by `*.respond` RPCs; the app keeps that legacy path
unchanged.

- **Wire signal.** `info.desktop_contract` (an Int or a numeric String) is `>= 7` on v7 and 6
  on v2026.9.11. `ChatFeature.State.desktopContract` records it per slot from the hydrate's
  `session.resume` `info` and from `session.info` events. A hydrate counts as v7
  when the contract is `>= 7` or `open_requests` is non-empty. Receiving needs no gate (one
  server never speaks both wires); the signal only drives the hydrate's choice between the
  replay and the legacy clearing rules. A `-32601` on `client.capabilities` does NOT mean
  legacy: v2026.9.14 is v7 without that method.
- **Advertisement ordering.** Since v2026.9.21 the server refuses a prompt when no attached
  client advertised `client.capabilities {server_requests: true}`. The advertisement is per
  socket, so `GatewayConnection` sends it on every connect, before `.ready` reaches the reducer
  (5 s cap, one attempt, no retry). A failure other than `-32601` raises a banner that outlives
  the following hydrate (`GatewayEvent.serverRequestsUnavailable`).
- **Answering.** The app answers through `request.answer {id, result}` →
  `{status: "ok" | "expired"}`, an ordinary RPC, rather than a raw response frame; `expired`
  becomes "Already handled elsewhere". The only raw frame the app sends is the 4404 decline
  for window-owned bridges, and only when the backend advertised `declines_not_shown`.
  Unrendered prompts (`vault.*`, `setup_choose`, `display.install.sudo`) get no reply.
- **Lifecycle.** `ChatFeature` keeps one queue of open requests per slot and presents its head;
  `request.cancel` events and turn end remove entries; the hydrate's `open_requests` replay
  restores them. Request frames carry no `seq` and never ride the event replay ring (#98);
  a `request.cancel` does, so a reconnect replay may fold one before the hydrate.

The full contract (decline matrix, answer shapes, queue rules, clarify forms, push-tap
recovery): `docs/features/approvals.md`.

## Push notifications

Push lets the agent reach the phone when its WebSocket is gone (app backgrounded/closed).
Because the app is a *publishable, multi-user* product and the APNs auth key (`.p8`, tied to
the publisher's Team ID + bundle id) can't be safely distributed to self-hosters' machines,
the feature is split across **three artifacts** — only the iOS app lives in this repo:

```
┌─ User's machine ──────────┐    ┌─ Publisher ──────┐    ┌─ Apple ─┐    ┌ Phone ┐
│ Hermes Agent              │    │ Push gateway     │    │  APNs   │    │  App  │
│  └─ hermes-push (plugin)  │──► │ (serverless fn,  │──► │         │──► │       │
│     hooks + REST route    │POST│  holds .p8/JWT)  │HTTP│         │    │       │
└───────────────────────────┘    └──────────────────┘    └─────────┘    └───────┘
      ▲ device token + apns_env registered by app over private net ───────────┘
```

- **`hermes-push`** — a standalone pip-installable Hermes plugin (uses the public plugin
  entry-point API; **hermes-agent itself is not modified**). It triggers notifications and
  exposes the device-token registration REST route. Lives in its own **public** repo:
  `git@github.com:goncharik/hermes-mobile-push-plugin.git` — self-hoster infra, not in this repo.
- **Push gateway** — a tiny *stateless* serverless function (Cloudflare Workers) the
  publisher operates; the only place the `.p8` / ES256 JWT lives. Lives in its own **private**
  repo: `git@github.com:goncharik/hermes-mobile-push-gateway.git` (it holds the Apple secret).
- **iOS app** (this repo) — `PushClient` + reducer wiring; registers its device token with
  every added server over the private network and handles incoming pushes. A push names only a
  session id, so a tap on a chat that is not loaded asks the servers which one has it
  (`SessionLookup`, `docs/features/servers.md`).

This is the Home Assistant push model. **Privacy:** only a generic title/body + `session_id`
ever transit the gateway; real message content is fetched in-app over the private network.

**Protocol.** The app registers via `POST /api/plugins/hermes-push/register`
`{device_token, apns_env, app_version}` (auth as for any `/api/` route) and tears down via
`/unregister`. **The app never signs pushes**, so registration returns nothing the app must
persist (no secret). A `404` from the register route means the plugin isn't installed → the app
sets that server's `pushAvailable = false` (same capability-gating as attach/profiles).
The system permission prompt fires only from the session list's "Turn on" card (#136); an
already-granted permission registers silently (`docs/features/onboarding.md`).
The plugin POSTs `{device_token, apns_env, type, session_id, title, body, thread_id, capability}`
to the gateway's `POST /push`; the gateway mints an ES256 JWT from the `.p8`, picks the APNs host
from `apns_env` (`api.push.apple.com` vs `api.sandbox.push.apple.com`), and forwards.
**Authorization is a gateway-issued, device-scoped `capability`, not a shared secret** (the old
`hmac`-over-a-canonical-string / `HERMES_PUSH_HMAC_SECRET` scheme is gone — a single hosted
gateway serves all App Store users, so a plugin-held shared secret would be world-readable).
The plugin `POST`s `{device_token}` to the gateway's `/register` once per device, caches the
returned opaque `capability` in its token store, and presents it on every push; a `403
invalid_capability` drops the cached value, re-registers once, and retries the push once. The
plugin never computes the capability, and a leaked one can only push to its own device. The
app's compile-time `apns_env` (`#if DEBUG` → `sandbox`, else `production`) must match the
`aps-environment` entitlement, which is driven per-build-configuration (`$(APS_ENVIRONMENT)`:
`development` for Debug, `production` for Release) so distribution builds ship the right value.
When APNs returns `410 Unregistered` the gateway relays it (HTTP 410) so the plugin drops the
dead token from its store.
The gateway sets `apns-collapse-id` to "s-" + the first 40 hex characters of sha256(session_id)
(42 bytes, under APNs' 64-byte limit), so each session still collapses to one notification;
the full session_id stays in the payload, because the app routes taps by it. The gateway checks
the collapse id length before calling APNs and answers a 400 naming `apns-collapse-id`, never a 502.
APNs `aps.thread-id` stays the full session_id, unchanged (the gateway ignores the plugin's
`thread_id`), and the app never reads a collapse id or thread-id. This change lives in the
gateway repo and was made for the collapse-id Request.

**Triggers.** The plugin fires notifications from real Hermes plugin hooks, working in both
CLI and gateway sessions:
- **approval** — `pre_approval_request`
- **turn-complete** — `post_llm_call`, gated to longer turns via a `pre_llm_call` turn-start
  anchor + the ~>10s duration gate, so quick turns stay quiet
- **error** — `on_session_end`, genuine failures only (not successful or user-interrupted turns)
- **clarify** — `pre_tool_call` filtered to the `clarify` tool, fired before the user is
  prompted; not duration-gated (an input-needed pause, like approval)
- **internal agent forks never push** (#64, **plugin-side only** — no iOS or gateway change) —
  a `delegate_task` child is a full `AIAgent` with
  `platform == "subagent"` and its own `session_id`, so it fires this same hook set mid-parent-
  turn; the curator fork does the same with `"curator"`. The plugin maps a fork's
  `post_llm_call` / `on_session_end` to no push and keeps its id out of the approval
  turn-tracker — a lock-guarded fork-session registry covers the `platform`-less
  `pre_tool_call` and any terminal event that omits `platform`, FIFO-capped because a fork's
  `on_session_end` is not guaranteed to fire (abandoned/timed-out children leak an entry).
  Every drop is logged at DEBUG with the session id. **Approvals are never filtered**
  (they block and need the user), but they do **not** carry the parent chat's id: a child runs
  on its own worker thread and the tracker is per-thread, so a child-raised approval falls back
  to `session_key`, never the parent's id. Today's agent gives each child a fresh one-worker
  executor, so that tracker is simply empty; the documented guarantee is deliberately weaker
  ("empty, or another fork's id — never the parent's") because the plugin does not control the
  agent's threading — a recycled worker carrying a stale *sibling*'s id is characterised by a
  test, not a shape upstream produces. That same threading fact makes the tracker guard and the teardown skip
  defence-in-depth (a child cannot reach the parent's tracker), not the live mechanism.
  Only the exact `"subagent"`/`"curator"` values are filtered — a missing or
  other `platform` fails open (old agents unchanged). **Still unfiltered:**
  `agent/background_review.py` forks an agent that inherits the parent's `platform` *and*
  `session_id`, so it looks like a real turn at the hook boundary and keeps producing a
  spurious extra "Turn complete"; that needs a hermes-agent-side change — a `fork=True` hook
  kwarg or its own `session_id`, **not** just a distinct `platform`. Widening the deny-list is
  only safe for a fork with its OWN `session_id`: the registry is fed by the platform-carrying
  hooks and suppresses every event bearing a registered id, so deny-listing a fork that shares
  the parent's id would silence the user's own pushes.

All payloads stay generic/content-free. (When a clarify push fires during a turn, the
trailing "turn complete" for that same turn is suppressed as redundant.)

## Session re-hydration (`session.resume`)

In-flight turn state (model, context usage, running status, tool/reasoning history, the
elapsed turn timer) is **server-authoritative** and is reconstructed every time a chat
appears — there is no durable client-side mirror of it. This is what keeps navigating
**chat → list → chat**, backgrounding, or a cold restart from blanking the model, zeroing the
context gauge, dropping tool/reasoning rows, or stranding a phantom "working" glow.

**One unified `hydrate(sessionID)` effect** serves open, foreground, and cold launch. Opening a
session with a stored id, foregrounding it (`.foreground`), and a cold-launch socket connect all
funnel through the same `.ready` → `hydrate` path (`ChatFeature`), so there is one code path to
reason about (a reconnect holding a replay cursor reads the gap first; see "Reconnect event
replay" below). `hydrate` calls the gateway's **`session.resume`** RPC, which returns
`{messages, session_id, resumed, info, running, inflight}` (plus `open_requests` on a v7 live
reattach) and serves **both** a stored session
(rebuilt from the DB) and an already-live one (the transport is reattached, in-flight turn
included). We deliberately do **not** use `session.activate` — that is live-only and answers
"session not found" for any stored session opened from the list (every common case). On the
response (`applyActivate`), in order:

1. **Instant paint first.** `ChatFeature.init` reads `ChatSnapshotClient.loadSnapshot`
   synchronously and paints the cached transcript tail + model + usage, so the screen is never
   blank while the socket connects. On an offline `resume` failure the cached paint is kept
   with a subtle "reconnecting" status (never blanked).
   The same init puts the session's **unsent draft** (`loadDraft`, #183) into the composer, with
   or without a cached snapshot, unless the caller passed composer text. It requests no focus. A
   hydrate never touches it: composer text is the client's. A slot that is still alive is
   re-attached, not rebuilt, so its in-memory text wins over the saved one. When the hydrate (or
   the #17 self-heal) gives the slot another stored id, the composer text is saved under the new
   id and the old key is removed; a blank composer takes in the draft the new session already has.
2. **`applyRuntimeInfo(info)`** overwrites model / reasoning effort / usage directly from the
   response (partial info only overwrites present fields) — fixing the blank-model and
   context-0 regressions.
3. **`reconstructTranscript(messages)`** rebuilds the transcript wholesale from the
   authoritative history — reasoning rows (`.reasoning`), assistant text, and
   tool-call rows (with backward-matched `role:"tool"` results), keyed identically to the live
   fold's `toolRowIDs`. Tool rows carry the cooked `args`, `display_metadata.tool_result_metadata
   .inline_diff`, and `content` (sent only for `write_file` / `patch` / `skill_manage`): kept as
   `resultText` always, plus a structured `result` when it parses as a JSON object or array, the
   live `tool.complete` shape. The title is `context ?? name`, as live. Every row gets the
   message's server `timestamp` (0 → none), so a reloaded turn's header can say "Worked for …".
   The cached tail is replaced, never merged.

   **Hermes-authored notices (#124).** Rows the gateway wrote itself carry `display_kind`
   (`SessionMessage.displayKind`, plus `display_metadata`, an object or older agents' JSON text).
   `async_delegation_complete`, `process_complete`, `model_switch`, `auto_continue`,
   `personality_switch` and `failed_turn` rebuild as a `.status(kind: "notice")` line — the
   server's `display_metadata.display_text`, else a fixed label, never the model-facing payload
   (only `failed_turn` shows its own text). `hidden` rows, `display_metadata.model_only` merges and
   legacy untyped heartbeat wakes are dropped. `steer` / `skill_invocation` stay user bubbles. A
   notice is not a user row, so it never opens a turn. The running hydrate applies the same rule
   to `inflight.display_kind`: a turn Hermes started seeds its notice line (or nothing), not a
   user bubble. Desktop parity: `apps/desktop/src/lib/chat-messages/hydration.ts`.

   **#26 running-turn exception.** When `running` is true, the live turn's tool rows (tracked by
   `toolRowIDs`), reasoning bursts (`liveReasoningRowIDs`) and sealed interim commentary
   (`liveCommentaryRowIDs`; all three cleared at `message.complete` / `.error`) are re-appended
   after the rebuilt history and the seeded inflight rows, in their original transcript order
   and under their original ids, since `inflight` carries none of them (a row whose id the
   rebuild already holds is skipped). The three trackers and the open burst's `reasoningRowID`
   are restored, so a later `tool.complete` / `reasoning.delta` reconciles in place and the next
   running hydrate drops and doubles nothing. `inflight.assistant` is the whole turn's text, so
   the seeded streaming row gets only what follows the sealed segments and goes back into the
   client streaming row's slot. Stopped turns stay strict server-wins. The fold's expansion choices
   are ordinal-keyed, so they survive this id rewrite; `fold.prune` drops choices on turns the
   history no longer has (`docs/features/tool-calls.md`).
4. **Working indicator + inflight seed.** `isSending` is set from the authoritative `running`
   flag; `inflight.user`/`inflight.assistant` rows are appended and, when `inflight.streaming`
   is set, an assistant streaming row is seeded eagerly with `streamingRowID` pointed at it so
   the next `message.delta` reuses it instead of lazily creating a duplicate.
   **The prompt seeds only when the history lacks it (#150).** The gateway writes the prompt row
   at submit (and mid-turn flushes add the turn's tool rounds after it), so a running turn's
   `messages` usually already carry `inflight.user`. `persistedPromptIndex` walks back from the
   end over tool rows, a tool round's assistant row (one a tool row follows), steers and
   unpainted rows; a final reply ends the search (so last turn's identical prompt never hides
   this one), and the first other user/notice row is the prompt when it is the same kind of row
   with the same whitespace-collapsed text, not stamped more than 5 s before `started_at`. Then no
   prompt is seeded, and an unstamped persisted row takes the seed's start so "Worked for" still
   holds. Desktop parity: `persisted-live-turn.ts` `locateTurn`.
   **Open prompts** follow the wire signal. On v7 (`desktop_contract >= 7` or a non-empty
   `open_requests`) the server-request queue is reconciled with `open_requests` whatever
   `running` says: unlisted ids drop, listed ones refresh in place (same token), new ones
   append, and the head is presented — this replay is also what push-tap recovery reads. On a
   legacy server a `running == false` hydrate clears a standing approval card, and an armed
   push-tap hint on a running turn synthesizes the generic recovered card. Details:
   `docs/features/approvals.md`.
5. **`reconcileTimer(running, anchor, now)`** restarts the turn timer (`turnSeconds`, shown on
   the running turn's header) from a client-persisted turn-start anchor. **`running` decides
   *whether* the timer runs; the anchor only supplies the *start instant*.** A running turn
   resumes ticking seeded at `now − anchor`; a stopped turn with a stale anchor **discards** the
   anchor (no phantom timer), and its header reads `Worked for <duration>` from row timestamps.
   The anchor is written on `prompt.submit` /
   `message.start` and cleared on `message.complete` / error / interrupt.
6. **Write-back.** A fresh server-authoritative snapshot is persisted (debounced; flushed
   immediately on `.background`/`.inactive` via `persistNow`) so the next cold open paints from
   it.

### Reconnect event replay (#98)

`inflight` carries the user prompt and the assistant text so far, never reasoning, tool or
status rows, so without help a socket drop mid-turn loses every such event emitted during the
gap until the turn ends. On the `.ready` that the advertisement gate releases, the ordinary
stored-session path (not the `attachLive` branch attach, a branch-seed replay or
`session.create`) therefore checks for a replay first: when the slot holds a cursor for its
live session, `replaySupported` is still true, and the connection is not a session-authority
one, it calls `session.events.since {session_id, last_seen}` plus the slot's `profile` when the
profiles API is present (#212: `SessionEventsSinceParams(SessionParams)` declares it, and a
multi-profile gateway would read a profile-less call against its launch profile); still no
`replay_epoch` (the method rejects unknown keys). It hydrates only after the reply
(`applyEventReplayResult`):

- **Fold.** The reply's events fold in order through `reduceGatewayEvent`, the same path as live
  events, behind a seq gate (the cursor's session, `seq > cursor.seq`, advancing per event).
  Legacy `approval.request` / `clarify.request` / `sudo.request` / `secret.request` are skipped
  but still advance the cursor: the app decodes no `*.expire`, so a card that expired in the gap
  would stand forever. The reply's `open_requests` is ignored; the hydrate carries the same list
  moments later (`docs/features/approvals.md`).
- **Past turn boundaries stay past.** `isFoldingReplay` makes `drainQueueIfReady` a no-op.
  `finalizeInFlight` already cleared `isSending` on the drop, so a replayed `message.complete` or
  `request.cancel` would otherwise fire a queued prompt (#66) against a turn the server may still
  be running. A replayed `.error` does not park the queue, the fold emits no `runningChanged`,
  and the turn anchor gets one write for the last boundary folded; the fold never starts the
  turn timer. The hydrate's `running` is the only trustworthy idle edge (and the only timer
  start), and its own drain runs as usual. A replayed `message.complete` is never read aloud
  either (#74): auto-speak is inert under `isFoldingReplay`, and the fold consumes the reply
  (arms the anchor), so the trailing hydrate's re-base keeps it consumed —
  `docs/features/read-aloud.md` → "Replay rule".
- **Then the hydrate, unchanged.** `applyActivate` stays the authority. A running turn keeps the
  tool rows, reasoning bursts and sealed commentary the fold built or extended (#26); streamed
  assistant text is the hydrate's alone (the fold skips `message.delta`s and STREAMED
  `message.interim` seals and materialises no `message.complete` row, so a reply never shows
  twice; an unstreamed seal, the only delivery of its text, lands as commentary); a completed
  turn is replaced wholesale. Replayed status rows (`review.summary`, a
  "Timed out" row) are wiped, as live ones are (accepted, #47). After a `.gatewayClosed` drop
  `finalizeInFlight` has closed the pre-drop reasoning burst, so replayed reasoning starts a new
  burst; the closed one is still in `liveReasoningRowIDs`, so the running hydrate KEEPS it next to
  the new one. After `.teardownSocketOnly` nothing was finalized and replayed reasoning extends
  the open burst.
- **Fallbacks** fold nothing and hydrate: `truncated` (the gap fell off the ring; the cursor
  advances to `latest_seq`, desktop parity, so the next drop doesn't re-ask for the evicted
  window); a reply epoch that differs from the stored one (drop the cursor, adopt the epoch);
  `-32601` (an agent without the ring; latches `replaySupported = false` for the slot); any other
  failure or a malformed result (a timeout spends the hydrate's same-socket retry). A result
  that lands after the socket died again (`status != .ready`, or a `.disconnected` failure) is
  dropped, and the next `.ready` replays from the same cursor; `.teardown`,
  `.teardownSocketOnly` and `.gatewayClosed` cancel a read in flight.
- **Deliberate carve-out from "surface RPC failures".** A failed read is written to the debug log
  (`DebugLogClient.note`, by the effect) and never to `errorBanner`. The user-visible outcome is
  the plain hydrate, and a banner would fire on every reconnect to an agent without the ring.
- **Why before the resume, and no parking buffer.** Only a reattaching RPC (`session.resume`,
  `session.activate`, `prompt.submit`) binds the session to the new socket; `client.capabilities`
  and `events.since` attach nothing. Until the resume the server routes the session's events and
  request frames to its detached drop sink, so no live session frame can race the fold, and the
  desktop's park-and-flush buffer is unnecessary. Nothing attaches the socket mid-read: while
  `isReplayReadPending`, a healthy-socket `.foreground` / `.reattached` defers to the replay's
  hydrate, `canSend` / `drainQueueIfReady` hold the `prompt.submit`, and a prompt-card answer
  is a no-op (it would unblock the agent mid-read). The cost is a one-RTT window between the
  read and the attach whose frames are stamped but dropped; the desktop has the same window.
  Reading after the advertisement gate rather than at socket open (as the desktop does) widens
  it by up to the advertisement RTT (worst case the 5 s cap), accepted to keep a single `.ready`
  path.
- **Server floor.** The ring needs v2026.8.27; the v7 prompts + ring combination this was built
  against starts at v2026.9.14 (current v0.22.x). A first connect (no cursor), an older agent
  (no `seq`, or `-32601`) and a session-authority host all get the plain hydrate, byte-identical
  to before. ⚠️ v2026.8.27 – v2026.9.7 could restart an evicted session's seq at 1 in the same
  epoch; the cursor then sticks high and each replay folds nothing before the plain hydrate. Not
  worked around.

### Session-not-found self-heal (#17, #132)

An outbound RPC against a stale live id (the server reaped the session while the app was away)
answers "session not found" (`GatewayError.isSessionNotFound`). These session-scoped calls —
`prompt.submit` (composer and queue drain), the attachment upload→submit sequence, `slash.exec` /
`command.dispatch` / `session.compress`, `session.title`, `config.set` — go through ONE
mechanism, `withSessionHeal`: on that error, `healLiveSessionID` re-resumes the stored id
(`session.resume`, profile threaded per #114) or, with no stored id (an agent whose
`session.create` returned no `stored_session_id`, or an unpersisted #34 branch, whose row-less
key `healTarget` hides), recreates via `recreateLiveSession` (`session.create`, with the
branch's seed + parent link when there is one). Either path applies the fresh ids via
`.liveSessionIDRefreshed`, then the op is replayed **once**. A heal failure or a second failure
throws to the caller's own catch, which banners (`.promptSubmitFailed`,
`.attachmentUploadFailed`, …). There is no retry loop and no recursion. A multi-RPC action (the
slash pipeline: exec → directive / `command.dispatch` fallback / alias hop) threads one
`HealCursor` through its RPCs, so it heals at most once and every later RPC targets the healed id.

The hydrate's own `session.resume` recreates on the same error, with one exception: a chat opened by
a push or widget tap that was never hydrated shows "not found". It does the same when the agent
answers that the profile itself is gone (`isProfileNotFound`)
(`docs/features/push-notifications.md`, "Which chat a tap opens").

On a canonical session-authority host (`session_authority: true` on the ready, v0.22.3+),
`prompt.submit` must carry a `submission_id` or it is refused with `invalid_params` (#158). The
reducer mints one per user send (`mintSubmissionID`) and threads it through that send's heal
replay and slash `send`/`skill` directive, so a retried send keeps its identity and the gateway
can de-duplicate it. A legacy host rejects the key as an unknown param, so it is sent only to an
authority host.

The same hosts never send the "session not found" text (#166): a refusal is
`{code: 4001, message: <reason>}`. `isSessionNotFound` also matches the bare `not_found` reason
(a session deleted or unknown to the host), so the heal and the foreground hydrate's recreate
fire there too. `prompt.submit` additionally heals `permission_denied`
(`GatewayError.isSubmitUnattached`): the host's `submission()` raises it when this connection
isn't attached to the session (a submit racing a new socket's hydrate, or a subscription the
server dropped), and a re-resume attaches it. Only submits (composer, drain, attachment upload,
slash directive) pass `isSubmit: true`, because the same reason is a real authz refusal on other
RPCs. Still one replay: a real refusal fails the replay and banners, and the replay's reused
`submission_id` de-dupes a send the host had in fact admitted.

On the same hosts, `config.set model` is refused with `use_session_mutation_model` (#157). The pick there is
`session.mutate {operation: "model", payload: {model, provider}}`, fenced by
`expected_revision` / `expected_generation` (`State.sessionFences`, adopted monotonically from
the hydrate snapshot, `session.info` and mutation receipts; read with a message-less
`session.resume` when unknown). A `revision_conflict` / `stale_generation` re-reads and retries
once. A guarded target answers `confirmation_required` with a one-time token: the pick rolls back
and the banner asks for a second tap on the same model, which sends `payload.confirm`.
Reasoning keeps `config.set`, which the host still accepts.

**Never-saved fallback (#132).** `session.create` mints the stored key, but the server writes
the DB row lazily on the first prompt. On agents without `_resume_materialize_minted`,
`session.resume` of a reaped, never-prompted session answers 4007 "session not found", so the
heal's own resume failed and an attach in a new untitled chat bannered. `ChatFeature.State
.awaitsFirstPersist` tracks that window: it starts false and is set by every `session.create`
handshake (`applySessionCreated`) — a new chat's, which runs on its FIRST SEND (r11,
`.firstSendCreated`; or on a chip tap the agent can't serve session-less,
`.pickerSessionCreated`), the foreground not-found recreate and the branch degrade
(`.sessionResult`; a primed branch never handshakes; the #34 branch bookkeeping owns its
window). Before that send a new chat has no session at all, so there is nothing to heal. It is
cleared only on positive evidence of a row: the first `message.start`, or a hydrate carrying
server history or `running == true`. An empty hydrate and a heal's `.liveSessionIDRefreshed`
keep it, because upstream's `_resume_live_unpersisted` also resumes a still-live row-less
session successfully, so a successful resume proves nothing. Every call site captures
`State.healTarget` (stored id under the #34 branch rule, seed, profile, and the flag as
`fallbackToCreate`). When it is true AND the resume itself throws `isSessionNotFound`, the heal
falls back to `recreateLiveSession` (same profile and seed rules). This is one extra heal step,
not a second replay: the op still replays once. A saved or resumed chat whose resume fails
still banners and never has a session silently swapped in, and any other resume error
(transport, timeout) throws as before. Newer agents that
materialise the row on resume never reach the fallback. The foreground `session.resume`
hydrate already recreated on not-found for every chat, so the heal was the only gap. Known
limitations: two heals in flight at once in a never-saved chat each create a session and the
last `.liveSessionIDRefreshed` wins (the no-stored-id branch path shares this); and a recreated
session starts on the profile's model/reasoning, not the chip's earlier `config.set` pick (the
foreground recreate shares this). Tests:
`SelfHealTests` ("never-saved flag (#132)", `neverSaved*HealFallsBackToCreateWhenResumeFails`,
`savedChatHealResumeFailureBannersWithoutCreate`).

### App lifecycle and navigation

App lifecycle (`scenePhase`, observed in the SwiftUI shell and dispatched as
`AppFeature.scenePhaseChanged`): `.active` ends any background grace task, then routes the live
chat's `.foreground` (re-hydrate via `session.resume`; the socket reconnects **only if it isn't
`.ready`** — a healthy one is never cancel-and-redialed) plus an immediate session-list refresh.
`.inactive` (transient occlusion) is an immediate snapshot/anchor flush only. `.background`
first sends the live chat `.sceneBackgrounded` (stops read-aloud, holds auto-speak — #74,
`docs/features/read-aloud.md`), then flushes too, and — when a turn is RUNNING — additionally
begins a finite ~30s `BackgroundTaskClient` window so the socket simply keeps streaming past
suspension. If iOS
expires that window while still backgrounded: one final flush, then a clean socket-only
disconnect (`.teardownSocketOnly`) that keeps the chat state and the replay cursor in memory, so
the foreground redial first replays the gap (#98, above) and the hydrate then re-attaches with
the #26 live-row preservation; push covers the user while the app stays suspended. An idle chat
backgrounds with no task (no battery burn), and a stale expiry that races `.active` is guarded
to a no-op. The nav stack is **not** auto-restored on cold launch — opening a session is enough.

Navigation shares the same keep-alive policy (#33): the open chat's state lives in the
`AppFeature`-owned slot (`liveChat`), and the navigation path holds only thin `ChatScreen`
session-key markers — popping to the list destroys nothing while a turn runs (the socket
streams on detached, and re-opening re-attaches via `.reattached` without redialing a healthy
socket); an idle chat is torn down only after the pop animation finishes (the destination's
disappearance routes through `AppFeature.chatViewDisappeared`).

The root is ONE `NavigationSplitView` for both widths (#80): its sidebar column hosts the
`NavigationStack(path:)` (list root, chat destination), its detail column renders the slot's
`ChatView` directly. `AppFeature.State.layout` (`.compact` | `.regular`) is `.regular` only for a
regular size class on the pad idiom — Slide Over and every iPhone get the phone layout — and
**"detached" means compact AND empty path** (`isChatDetached`): in compact the split collapses
to the stack and an empty path means the chat was popped; in regular the slot IS the visible
detail, the path stays empty (the marker is compact-only — one there would render the chat
twice), and a chat is never detached, so the pop-teardown and detached-turn-end policies never
fire. A layout change sets `layout` first, then reconciles the path (regular→compact pushes the
slot's marker, or drops a pristine seat; compact→regular clears it) and keeps the socket.
Regular never shows a blank detail: a fresh new chat is seated on home appearance / widening /
archive-delete refill / different-user re-auth, and "New session" over that
empty seat only resets the composer. Full contract, the empty-chat hero, the readable-width
cap, and the known limitations: `docs/features/ipad-layout.md`.

The session-list **working glow** is driven event-driven by `ChatFeature.Delegate.runningChanged`
(emitted on `message.start`/`complete`/`error` and from the `session.resume` `running` flag),
routed by `AppFeature` to `SessionListFeature` so the row's glow clears/lights instantly. The
existing poll stays the backstop for not-open sessions; a cached `running-guess` **never** starts
a glow on its own — only one the server confirms.
