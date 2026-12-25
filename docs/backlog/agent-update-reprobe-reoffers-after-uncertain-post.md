---
worth: yes
where: HermesKit/Sources/HermesKit/Features/AgentUpdateFeature.swift:150
added: 2026-11-09
---
# reopening a server's page after an uncertain POST re-offers Update before any status read

A POST that ends `.uncertain` without an action id (a 5xx, a transport failure) persists nothing, so
closing the server's page in Settings and opening it again forgets it: the page's state is new,
`ServerPageFeature.load` (`HermesKit/Sources/HermesKit/Features/ServerPageFeature.swift:583`) sends
`.agentUpdate(.task)`, and `.task` goes `.checking` → `.ready`. Update is enabled before the recovery
status read lands, and stays enabled if that read fails. That breaks the "no second Update button until a
status read settles it" invariant in `docs/features/agent-update.md`. The server's `already_running` guard
limits the damage while the first run is alive.

A load on the open page (Reconnect, a saved token, a sign-in as the same user) keeps the unsettled
request and is not a door; another user's sign-in drops it on purpose. Closing the reopen door needs the
unresolved POST remembered across pages (persisted like `OwnedAgentUpdate`, or hold `.ready` until the
recovery read reports idle). Surfaced reviewing PR #156 (Codex P2 on the same path).
