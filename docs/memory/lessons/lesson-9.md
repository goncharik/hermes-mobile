```toml
key = "lesson-9"
kind = "lesson"
version = "l-lesson-9-18f17794fd29b260"
state = "active"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
cue_stacks = ["swift"]
cue_role = "analyst"
short = "When a Spec moves or defers a chat action that already has its own routing (model pick via selectModel: config.set, or session.mutate on session-authority hosts), send the deferred action through that same routing and test each host kind. Do not plan a single-RPC shortcut. When loosening a guard like canSend's liveSessionID check, narrow the new case to the exact state (e.g. isUnpromptedNewChat) so the guard's documented race stays closed."
at = 1797349208
```

Cue: stack: swift; role: analyst
Lesson: When a Spec moves or defers a chat action that already has its own routing (model pick via selectModel: config.set, or session.mutate on session-authority hosts), send the deferred action through that same routing and test each host kind. Do not plan a single-RPC shortcut. When loosening a guard like canSend's liveSessionID check, narrow the new case to the exact state (e.g. isUnpromptedNewChat) so the guard's documented race stays closed.
Evidence: request 11 (r11), plan check of Ticket 0: the first plan sent the pending model pick as config.set only, and its needsFirstCreate would reopen the branch reap-recovery race at ChatFeature.swift:1172.

