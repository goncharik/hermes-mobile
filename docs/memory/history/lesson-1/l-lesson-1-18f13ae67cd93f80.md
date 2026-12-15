```toml
key = "lesson-1"
kind = "lesson"
version = "l-lesson-1-18f13ae67cd93f80"
state = "replaced"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
cue_stacks = ["swift"]
cue_role = "analyst"
short = "When a Spec changes the wire shape of an RPC, grep the docs and tests for the old shape (\"no `profile`\" and similar) and list each old-rule spot in the Ticket, so the old rule does not stay beside the new one. Also find every sender of a method by grepping the method string across the sources, not only the one the Spec names."
at = 1797282487
```

Cue: stack: swift; role: analyst
Lesson: When a Spec changes the wire shape of an RPC, grep the docs and tests for the old shape ("no `profile`" and similar) and list each old-rule spot in the Ticket, so the old rule does not stay beside the new one. Also find every sender of a method by grepping the method string across the sources, not only the one the Spec names.
Evidence: Request 5 (profilerpc), plan check before ticket profilerpc#01: the first plan missed the ReplayTests events.since no-profile assertion, the replayEventGap doc and docs/architecture.md:654. It also named only GatewayConnection for request.answer, but ChatFeature.answerServerRequest sends it too.

