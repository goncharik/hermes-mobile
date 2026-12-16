```toml
key = "lesson-1"
kind = "lesson"
number = 1
state = "active"
version = "l-lesson-1-18f17a199311a608"
seq = 2
base = "l-lesson-1-18f13ae67cd93f80"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "When a Spec changes an RPC's wire shape, grep docs and tests for the old shape and list each spot in the Ticket. Find every sender by grepping the method string across all sources, not only the one the Spec names."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-15T16:26:16Z
```

Cue: stack: swift; role: analyst
Lesson: When a Spec changes an RPC's wire shape, grep docs and tests for the old shape and list each spot in the Ticket. Find every sender by grepping the method string across all sources, not only the one the Spec names.
Evidence: Request 5 (profilerpc), plan check before ticket profilerpc#01: the first plan missed the ReplayTests events.since no-profile assertion, the replayEventGap doc and docs/architecture.md:654. It also named only GatewayConnection for request.answer, but ChatFeature.answerServerRequest sends it too.

