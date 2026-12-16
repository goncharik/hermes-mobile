```toml
key = "lesson-9"
kind = "lesson"
number = 9
state = "active"
version = "l-lesson-9-18f1bb98a183c890"
seq = 2
base = "l-lesson-9-18f17794fd29b260"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "When a Spec defers a chat action that already has its own routing (model pick via selectModel's config.set, session.mutate on session-authority hosts), send it through that same routing and test each host kind, never a single-RPC shortcut. When loosening a guard like canSend's liveSessionID check, narrow the new case to the exact state (e.g. isUnpromptedNewChat) so the guard's known race stays closed."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-16T12:26:30Z
```

Cue: stack: swift; role: analyst
Lesson: When a Spec defers a chat action that already has its own routing (model pick via selectModel's config.set, session.mutate on session-authority hosts), send it through that same routing and test each host kind, never a single-RPC shortcut. When loosening a guard like canSend's liveSessionID check, narrow the new case to the exact state (e.g. isUnpromptedNewChat) so the guard's known race stays closed.
Evidence: request 11 (r11), plan check of Ticket 0: the first plan sent the pending model pick as config.set only, and its needsFirstCreate would reopen the branch reap-recovery race at ChatFeature.swift:1172.

