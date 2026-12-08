---
worth: maybe
where: HermesKit/Sources/HermesKit/Features/ChatFeature.swift (`legacyRespondFailed`)
added: 2026-12-08
---
# a failed legacy answer is lost when a newer card arrived meanwhile

#204 re-raises a legacy card whose `*.respond` threw, but only when no card stands. If request B
arrives while A's answer is in flight (up to the 30 s request budget) and A's send then fails, A is
stored nowhere: once B is answered, nothing brings A back, and a request-bound A waits out its server
deadline. Same for clarify, sudo and secret.

Not new in kind: the legacy wire never queued cards, so a new `*.request` already overwrites a standing
card with no way back. Fixing either needs a legacy card queue (defer failed answers, present the oldest
after the current card goes, drop approvals at turn end). Only agents up to v2026.9.11 speak this wire.
Surfaced by the Codex review of #204 (round 2).
