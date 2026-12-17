```toml
key = "lesson-11"
kind = "lesson"
number = 11
state = "replaced"
version = "l-lesson-11-18f1bb98a1f59948"
seq = 2
base = "l-lesson-11-18f17a1992bd09e0"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "Before a Ticket requires 'make snapshot passes with 0 failures', run the suite on main with the current Xcode. If tests already fail there, check '0 image mismatches' or name the known failures instead, and plan their fix as a separate Ticket."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-16T12:26:30Z
```

Cue: stack: swift; role: analyst
Lesson: Before a Ticket requires 'make snapshot passes with 0 failures', run the suite on main with the current Xcode. If tests already fail there, check '0 image mismatches' or name the known failures instead, and plan their fix as a separate Ticket.
Evidence: snapios27#01: 11 measured tests fail on iOS 26.2 and 27.2 with Xcode 27.2. Earlier, newchatfocus#01 had already reported accessibility-tree layout assertion failures on main, yet the Spec still required 0 failures.; snapios27#01: after the re-record, all 324 images matched, but 12 measured layout tests failed (11 also failed on iOS 26.2 under Xcode 27.2). The 'make snapshot passes with 0 failures' check could not go green under the no-Swift bound (asks 5 and 6).

