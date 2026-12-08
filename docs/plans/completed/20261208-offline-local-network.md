# "This phone is offline" on a satisfied network path (#205)

## Overview

TestFlight report (build 97): the Server step fails Reaching with "This phone is offline" while
the phone is on Wi-Fi and Safari on the same phone loads the agent's `/api/status` over a public
`https://` hostname behind Traefik.

Mechanism (hypothesis, not confirmed with the tester): the hostname resolves to a LAN address on
that network (split DNS / local override). A denied Local Network permission fails the request
as `URLError.notConnectedToInternet` (-1009), which `ProbeFailure.classify` maps to `.offline`.
`showsLocalNetworkHint(for:)` only fires for `address.kind == .localNetwork`, so a public-looking
hostname gets the offline card and no Local Network hint. Safari has its own grant. The launch
path has the same shape: `RESTError(transport:)` maps -1009 to `.offline` and the retry screen
says "You appear to be offline", and the `connect.failed` line says `URLError -1009
notConnectedToInternet` with nothing telling it apart from a real outage.

Fix: when a connection fails as "not connected" (`.offline`), read the device's general network
path through a new `NetworkPathClient`. A satisfied path means the phone is online, so the
failure is reported as "iOS blocked it" with the Local Network hint on every address kind but
loopback.
Reading the path status is not Local Network detection, so TN3179 (no explainer, no denial
detection) still holds.

## Goal / Non-goals

Goal
- Server step: an `.offline` probe failure on a satisfied path becomes the new
  `ProbeFailure.blockedWhileOnline`, whose card says the phone is online but iOS blocked the
  connection, and shows the Local Network hint line on every address kind but `.loopback`.
- Launch retry screen: an `.offline` launch/retry failure on a satisfied path keeps routing as
  `.offline` (retryable) but says the phone is online and points at Local Network access.
- `connect.failed` diagnostics line: the same failure carries ` (network path satisfied)`.

Non-goals
- No change to `RESTError` or its many switches; routing (`isRetryable`) is unchanged.
- No Local Network probing/detection (no Bonjour browse, no `NWConnection` test), per TN3179.
- No change to the WebSocket / ticket-mint `connect.failed` lines, `ReauthFeature`, or any
  other `.offline` banner in the app.
- No change to the other probe cards or to the `localNetwork`-kind `.offline` card.
- Not closing #193 (Tailscale): it may be the same misclassification; mention only.

## Decisions

- **New `ProbeFailure.blockedWhileOnline` case** rather than a flag on `.offline` — the card,
  `failedCheck` (Reaching) and `isTransport` (false, like `.offline`, so the probe stops) are
  exhaustive switches and the compiler routes every site. Source: assumed (alternative:
  `.offline(pathSatisfied:)`).
- **Launch path keeps `RESTError.offline`** and adds `networkPathSatisfied: Bool` to
  `ConnectionFailure` and `ConnectionFailedFeature.State`; `reasonText` switches on it. Source:
  assumed (alternative: a new `RESTError` case, which touches every `RESTError` switch app-wide).
- **`NetworkPathClient.isSatisfied: () async -> Bool`**, live = one-shot `NWPathMonitor`
  (first update, then cancel; `false` if none within 1 s); queried ONLY after an `.offline` failure, never on success or
  other failures. `testValue` returns `false` (unsatisfied), so every existing `.offline` test
  keeps today's behaviour. Source: ticket (path check) + CLAUDE.md (dependency client).
- **The refinement ignores address kind; the card and hint do not.** Any `.offline` on a
  satisfied path becomes `.blockedWhileOnline`. The Local Network hint line shows for it on
  every address kind but `.loopback`: a public-looking name can resolve to a LAN address, and a
  single-label name (`nas`, classified `.tailnet`) is as often a LAN name. Source: issue
  ("any address kind") + review.
- **No mobile-data fix on the new card**: a per-app cellular denial makes the app's
  `NWPathMonitor` path unsatisfied (`.cellularDenied`), so it stays `.offline`, whose card
  already says it.
- **Copy** (assumed, reversible):
  - Card title "Can’t reach \<host\>"; message "This phone is online, but iOS didn’t let Hermes
    connect to \<host\>." plus, on a `.publicHost`, " A name that points to a computer on your
    network needs Local Network access, even when it looks public." Fixes: on `.tailnet`,
    "Turn on Tailscale or your VPN on this phone." and "If the computer is on your home
    network, check this phone is on the same Wi-Fi."; on `.loopback`, "This address points at
    the phone itself. Use the address of the agent’s computer."; otherwise "Check that this
    phone is on the same Wi-Fi as the agent’s computer."; then "Check the address, then try
    again." Details:
    tried URLs + "Not connected to the internet, but the phone’s network is up".
  - Retry screen: "This phone is online, but iOS didn’t let Hermes reach the server. If it’s
    on your local network, allow Local Network access for Hermes in Settings › Privacy &
    Security › Local Network."
  - Diagnostics: `GET /api/sessions: URLError -1009 notConnectedToInternet (network path
    satisfied)`.

## Done criteria

1. `ProbeFailure.offline.refined(pathSatisfied: true) == .blockedWhileOnline`; unsatisfied
   keeps `.offline`; every other case is unchanged either way (unit test).
2. `showsLocalNetworkHint(for:)` is true for `.blockedWhileOnline` on every kind but
   `.loopback`; unchanged for all other cases (unit test).
3. `ServerStep`: a probe whose walk ends `.offline` reports `.blockedWhileOnline` when the path
   is satisfied and `.offline` when it is not; a non-offline failure never queries the path
   (override `isSatisfied` with one that records a call / fails the test).
4. Launch auto-connect and retry-screen probes: a -1009 failure on a satisfied path lands on the
   retry screen with `networkPathSatisfied == true`, reason still `.offline`, and the detail
   line ends ` (network path satisfied)` — asserted on BOTH `State.details` and the
   `connect.failed` `debugLog` entry (the refine runs before the log call); unsatisfied stays
   as today (TestStore tests).
5. `ConnectionFailedFeature.State.reasonText` shows the online copy only for `.offline` +
   satisfied (unit test).
6. New snapshot baselines: the `blockedWhileOnline` card on a public hostname, and the retry
   screen's online-offline variant; every existing baseline unchanged.
7. `docs/features/onboarding.md` (table + Local Network rule) and the CLAUDE.md onboarding
   bullet describe the rule.
8. `[person]` On a device with Local Network denied for Hermes, a hostname resolving to a LAN
   address shows the new card (and the retry screen's online copy) — needs the tester or a
   device with split DNS.

## Verification

- `make test` (HermesKit, macOS). One suite: `scripts/test.sh --filter <Suite>`.
- `make snapshot` (iPhone 17 Pro, iOS 26 runtime). New files need `tuist generate` first; in
  this worktree create an empty untracked `Tuist/` dir at the root before `tuist generate`.
  To add ONE snapshot, run the suite twice (first records + fails, second asserts). Do NOT use
  `make snapshot-record`. The simulator is shared with another thread (#204): check
  `pgrep -fl xcodebuild` before running and wait if another worktree's run is active.
- Never commit `HermesKit/Package.resolved` drift (`git checkout --` it) or the `Tuist/` dir.
- Commit messages: capital verb, no conventional prefix, one line.

## Implementation Steps

### Task 1: NetworkPathClient and pure refinements

**Files:**
- Create: `HermesKit/Sources/HermesKit/Clients/NetworkPathClient.swift`
- Modify: `HermesKit/Sources/HermesKit/Models/ProbeFailure.swift`
- Modify: `HermesKit/Sources/HermesKit/Models/ConnectionFailure.swift`
- Modify: `HermesKit/Tests/HermesKitTests/ProbeFailureTests.swift`
- Modify: `HermesKit/Tests/HermesKitTests/ConnectionFailureTests.swift`

- [x] `NetworkPathClient` (`@DependencyClient`, `isSatisfied`), spelled-out
      `testValue = Self(isSatisfied: { false })` (a bare macro default would report
      "Unimplemented" in every existing `.offline` test), live
      one-shot `NWPathMonitor` (resume once via `LockIsolated`, cancel after the first update),
      `DependencyValues.networkPath`, plus an `refine` helper for each failure type that queries
      the path only for `.offline`
- [x] `ProbeFailure.blockedWhileOnline` (not transport, fails Reaching, Local Network hint on
      every kind but `.loopback`) and pure `refined(pathSatisfied:)`
- [x] `ConnectionFailure.networkPathSatisfied` + pure `refined(pathSatisfied:)` (only an
      `.offline` reason changes; detail gains ` (network path satisfied)`)
- [x] Unit tests for criteria 1, 2 and the `ConnectionFailure` refinement
- [x] `make test` passes

### Task 2: Wire the path check into the three probes

**Files:**
- Modify: `HermesKit/Sources/HermesKit/Features/Onboarding/ServerStep.swift`
- Modify: `HermesKit/Sources/HermesKit/AppFeature.swift`
- Modify: `HermesKit/Sources/HermesKit/Features/ConnectionFailedFeature.swift`
- Modify: `HermesKit/Tests/HermesKitTests/ServerStepTests.swift`
- Modify: `HermesKit/Tests/HermesKitTests/AppFeatureTests.swift`
- Modify: `HermesKit/Tests/HermesKitTests/ConnectionFailedFeatureTests.swift`

- [x] Add `networkPath` to each effect's capture list (`ServerStep` `[rest]`, `AppFeature`
      launch `[rest, keychain, bearerTokens, debugLog]`, `ConnectionFailedFeature.probe`
      `[rest, debugLog]`)
- [x] `ServerStep` refines the walk's final failure before reporting it
- [x] `AppFeature` launch catch and `ConnectionFailedFeature.probe` refine the
      `ConnectionFailure` BEFORE logging it, so the `connect.failed` line carries the suffix
- [x] `ConnectionFailedFeature.State.networkPathSatisfied` (defaulted `init` parameter so the
      existing `State(connection:reason:)` call sites compile), seeded in
      `AppFeature.autoConnectFailed` from `failure.networkPathSatisfied` and refreshed on every
      `retryFailed`; `reasonText` online copy for `.offline` + satisfied
- [x] TestStore tests for criteria 3, 4, 5
- [x] `make test` passes

### Task 3: Card and snapshots

**Files:**
- Modify: `HermesMobile/Sources/Features/Onboarding/ProbeFailureCard.swift`
- Modify: `HermesMobileTests/ConnectionSnapshotTests.swift`
- Modify: `HermesMobileTests/ConnectionFailedSnapshotTests.swift`

- [x] `ProbeFailureCard` case for `.blockedWhileOnline` (copy above)
- [x] `ConnectionFailedSnapshotTests.store(...)` helper gains a `networkPathSatisfied` param
- [x] Snapshot `testServerFailure_blockedWhileOnline` (public hostname, e.g.
      `hermes.example.com`, https) and `testConnectionFailedView_offlineWhileOnline`
- [x] `make snapshot` twice (record, then assert); only the two new baselines are added
      (new baselines pass; 220 pre-existing failures are Xcode 27.2 drift, also failing on
      origin/main)

### Task 4: Docs

**Files:**
- Modify: `docs/features/onboarding.md`
- Modify: `CLAUDE.md`

- [x] onboarding.md: `blockedWhileOnline` row in the `ProbeFailure` table, the path rule in
      "The Local Network rule (TN3179)", and the retry-screen / diagnostics note
- [x] onboarding.md: rewrite "It's a view decision with no reducer state" (the refinement now
      runs in the probe effect) and add a sibling row next to `offline`
- [x] CLAUDE.md onboarding bullet: one clause for the rule (keep the bullet within 8 lines)
- [x] Snapshot count 407 → 409 in `CLAUDE.md` and `docs/development.md`
- [x] Move this plan to `docs/plans/completed/` (done by the orchestrator at completion)
