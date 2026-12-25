# Push notifications (#46, #64)

Normative invariants moved out of `CLAUDE.md` (2026-08-14 restructure). The short rules live in
`CLAUDE.md` → "Push notifications"; this doc is the full contract. Architecture detail:
`docs/architecture.md` → Push notifications. Design history: `docs/plans/completed/`.

**Push-tap recovery.** A prompt push carries no content, so the card comes from the server
after the tap. On a v7 agent the tap's hydrate restores the exact card from the `session.resume`
`open_requests` replay: the real command, a clarify with its answered questions locked, a sudo
or secret prompt. A request with no client attached waits in `open_requests`, which is exactly
the backgrounded-socket case a push targets. Only a legacy agent (v2026.9.11 and older) gets the
generic recovered approval card. Both paths, and the one-shot `expectsPendingApproval` hint they
consume: `docs/features/approvals.md` → "Push-tap approval recovery". The plugin's behaviour on
v7 agents is unverified.

## Three artifacts, three repos

Push notifications span THREE artifacts but only the iOS app lives in this repo: `hermes-push`
(a standalone pip plugin — **hermes-agent is NOT modified**) and the serverless **push gateway**
(holds the `.p8`) live in **separate repos** — plugin: `goncharik/hermes-mobile-push-plugin`
(public); gateway: `goncharik/hermes-mobile-push-gateway` (private, holds the Apple secret).

## Conventions

- **The phone registers with every added server** (#63), each with its own plugin, and again on each
  when its device token changes. There is one token and one iOS permission; the probe, the register
  request and `pushAvailable` are per server (`ListServer`). A server added or signed in later
  registers then. Removing a server unregisters only there. The gateway, the plugin and the push text
  know nothing of this.
- **Capability-gate, per server** — `POST /api/plugins/hermes-push/register` 404s → that server's
  `pushAvailable = false` (mirrors attach/profiles). It takes nothing from the other servers.
- **Generic-body privacy rule** — NO message content/args/reasoning/command ever goes in a push;
  only a generic title/body + `session_id` transit the gateway (content is fetched in-app over
  the private net).
- Compile-time **`apns_env`** (`#if DEBUG` → `sandbox`, else `production`) **must match the
  `aps-environment` entitlement** — which is driven **per-build-configuration** via
  `$(APS_ENVIRONMENT)` (Debug → `development`, Release → `production`) in `Project.swift`, NOT a
  static value (Tuist emits the entitlement verbatim with no Xcode export rewrite, so a static
  `development` would ship a sandbox entitlement on Release).
- **Permission is requested only from the session list's push card (#136)**, never on list
  appearance and never at first launch. On appearance `setupPush` probes the plugin and reads
  the permission without prompting: already granted → silent register; never asked → the
  "Turn on" card; plugin missing → the "Ask my agent to install it" card; denied → nothing.
  With several servers the "Turn on" card goes first, and the install card names the first server
  that lacks the plugin.
  Removing a server leaves the card the next launch would show (`Action.serverRemoved`): when no
  server that is left has the plugin, "Turn on" gives way to the install card, or to nothing while
  snoozed. A permission read that ends after that changes nothing.
  Both cards share the one Fibonacci snooze. `PushSetupGuideView` is now reached only from
  Settings. Full matrix: `docs/features/onboarding.md` → "After sign-in: the push card".
- **`PushClient` is iOS-only-guarded** like `AudioRecorderClient` (`#if canImport(UIKit)`;
  non-iOS `liveValue = testValue`); keep pure logic (hex, `apnsEnv`, payload parse,
  foreground-suppression) — and `PushBridge` itself (Foundation-only: `NSLock` + `AsyncStream`)
  — outside the guard so the stream/buffer behavior is macOS-tested.

## No shared secret on the device or in the plugin

**The app does NOT sign pushes, and the plugin holds NO shared secret** — the gateway is the
only place the signing key (`HMAC_SECRET`) lives (a single hosted gateway serves all App Store
users, so a plugin-held shared secret would be world-readable). The gateway instead **issues a
device-scoped capability**: `POST /register {device_token} → {capability}` where
`capability = hex(HMAC-SHA256(HMAC_SECRET, "hpc1:"+device_token))`. The plugin fetches it
lazily, caches it per-device in its token store, and presents it on every `POST /push` (which
**requires** `capability` — the old shared-secret `hmac`-over-all-fields is gone), re-fetching
once on a `403 invalid_capability`. A leaked capability can only push to its own device. The iOS
app is unchanged: it still calls the **plugin's** `/register`
(`{device_token, apns_env, app_version}` → `{ok, device_token, apns_env}`, a different endpoint
from the gateway's capability `/register`) and persists no secret (no Keychain push-secret).

## Collapse id and session routing

The gateway sets `apns-collapse-id` to "s-" + the first 40 hex characters of sha256(session_id)
(42 bytes, under APNs' 64-byte limit), so each session still collapses to one notification;
the full session_id stays in the payload, because the app routes taps by it. The gateway checks
the collapse id length before calling APNs and answers a 400 naming `apns-collapse-id`, never a 502.
APNs `aps.thread-id` stays the full session_id, unchanged (the gateway ignores the plugin's
`thread_id`), and the app never reads a collapse id or thread-id. This change lives in the
gateway repo and was made for the collapse-id Request.

## The four triggers

**All four triggers fire via real plugin hooks** (CLI + gateway): approval
(`pre_approval_request`), turn-complete (`post_llm_call`, gated to ~>10s turns via a
`pre_llm_call` start anchor), error (`on_session_end`, genuine failures only — not
success/interrupt), and clarify (`pre_tool_call` filtered to the `clarify` tool, fired before
the user is prompted — not duration-gated).

## Cold-launch tap replay (#46)

A launch-from-push tap is dropped at two independent points unless both are covered:

- `PushBridge` buffers a tap that fires with no **live** `tapStream()` subscriber and the first
  subscriber drains it **consume-once** (cleared after delivery — a stale tap must not
  re-navigate a later re-subscriber, unlike the idempotent `lastToken` replay; terminated
  continuations are pruned via `onTermination`, so a cancelled observer can't strand a dead
  entry that defeats the `isEmpty` buffer gate).
- A tap arriving before `state.home` exists is stashed in `AppFeature.State.pendingPushTap`
  (single stash, last-wins — also across the App Intent stash, #93
  `docs/features/app-intents.md`; process-lifetime, cleared on logout, badge bookkeeping
  unchanged)
  and re-sent as `.pushTapped` when `home` is created (`.autoConnectSucceeded` AND the
  manual-login `.onboarding(.delegate(.connected))`) — always replay through the one #32 routing
  path (slot dedup, approval-hint arming, the lookup below), never call `openSession` directly.

The stash records no server. Whatever server the user lands on, the lookup finds the chat on one of
the added ones, or says that none has it.

## Which chat a tap opens (#63)

A push names only a session id: no server, no profile. The live slot is looked at first, then the
loaded rows, then every server and profile is asked for the session. Several have it → the one updated
last. The pills never move. An agent without the profiles API is always asked without a profile
(#114). Widget and Live Activity links go the same way, and name their server and profile.
Order, time limits, messages and the badge: `docs/features/servers.md`, "Finding the chat a push
names".

**A session nobody has never becomes a chat.** The app opens the list and says so there, and names
the servers that did not answer.

**The chat can still be gone when it opens**: a loaded row can be stale, or its profile deleted
elsewhere. A chat opened this way carries `ChatFeature.State.isOpenedByID`. Until its first hydrate
lands, a "session not found" shows `sessionNotFoundMessage` instead of the #17 recreate, with the
socket left connected and nothing to send to; the next foreground asks again. Its snapshot is not
saved until then. After the first hydrate it is a chat like any other.

An agent whose profile is gone does not answer "session not found" there. Hermes from v2026.9.14 on
answers error 4064, `Profile '<name>' does not exist.`, and a session-authority host the bare reason
`profile_mismatch`. `GatewayError.isProfileNotFound` matches exactly these two, and only a chat opened
by id treats them as not found (`ChatFeature.isNotFoundByID`). They are not part of
`isSessionNotFound`, which also drives the #17 heal and its `session.create`: a missing profile must
never create a session.

A chat that was not found can stay open (the iPad's detail column). It is marked `wasNotFound`, and
the next tap for it matches neither the slot nor its stale row: the servers are asked, and text typed
in the meantime goes along. It does not silence its pushes either: the push bridge gets
`AppFeature.State.pushSilencedSessionID`, which is nil while the chat on screen was not found and its
id again once it loads.

## Delivered pushes wake the app (#138)

The gateway sends the turn-end pushes (`complete`, `error`) with `content-available: 1` next to
the alert (still `apns-push-type: alert`, priority 10, the generic title/body + `session_id` +
`type` — no new content); approval / clarify need no wake. iOS then also hands it to the
backgrounded app
(`didReceiveRemoteNotification:fetchCompletionHandler:` → `PushBridge.pushDelivered` →
`PushClient.deliveredPushes`, live-only, never buffered), and a `complete` / `error` push corrects
the Live Activity and widgets the app can no longer observe. Taps, foreground suppression and
the badge are unchanged (only taps bump the badge). Contract: `docs/features/widgets.md` →
"Delivered pushes". Without the gateway flag nothing breaks; the surfaces fall back to their
stale date.

## Internal agent forks never push (#64)

Plugin-side only — no iOS/gateway change: a `delegate_task`/`curator` child fires the same hooks
mid-parent-turn with `platform == "subagent"`/`"curator"` and its own `session_id`, so the
plugin drops its `complete`/`error` and keeps its id out of the approval turn-tracker; approvals
are never filtered and never carry the parent's id. Only those exact values are filtered
(anything else fails open), and the deny-list may only ever be widened to a fork that owns its
`session_id` — `agent/background_review.py` (inherits the parent's `platform` AND `session_id`)
is the known-unfixed second root cause. The normative contract lives in the plugin's
`triggers.py`.
