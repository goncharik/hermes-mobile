```toml
key = "lesson-9"
kind = "lesson"
number = 9
state = "active"
version = "v-d96732aa99ac21a2"
seq = 3
base = "l-lesson-9-18f1bb98a183c890"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "When a Spec defers a chat action that already has its own routing (for example a model pick: config.set, or session.mutate on session-authority hosts), send it through that same routing and test each host kind. When you loosen a guard such as canSend's liveSessionID check, limit the new case to the exact state (for example isUnpromptedNewChat), so the race it guards stays closed."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-24T22:03:42Z
```

Cue: stack: swift; role: analyst
Lesson: When a Spec defers a chat action that already has its own routing (for example a model pick: config.set, or session.mutate on session-authority hosts), send it through that same routing and test each host kind. When you loosen a guard such as canSend's liveSessionID check, limit the new case to the exact state (for example isUnpromptedNewChat), so the race it guards stays closed.
Evidence: request 11 (r11), plan check of Ticket 0: the first plan sent the pending model pick as config.set only, and its needsFirstCreate would reopen the branch reap-recovery race at ChatFeature.swift:1172.

