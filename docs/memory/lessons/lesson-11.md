```toml
key = "lesson-11"
kind = "lesson"
version = "l-lesson-11-18f17a1992bd09e0"
state = "active"
seq = 1
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
cue_stacks = ["swift"]
cue_role = "analyst"
short = "Before a Ticket requires 'make snapshot passes with 0 failures', run the suite on main with the current Xcode. If tests already fail there (or the Ticket forbids fixing tests), check '0 image mismatches' or name the known failures, and plan their fix as a separate Ticket."
at = 1797351976
```

Cue: stack: swift; role: analyst
Lesson: Before a Ticket requires 'make snapshot passes with 0 failures', run the suite on main with the current Xcode. If tests already fail there (or the Ticket forbids fixing tests), check '0 image mismatches' or name the known failures, and plan their fix as a separate Ticket.
Evidence: snapios27#01: 11 measured tests fail on iOS 26.2 and 27.2 with Xcode 27.2. Earlier, newchatfocus#01 had already reported accessibility-tree layout assertion failures on main, yet the Spec still required 0 failures.; snapios27#01: after the re-record, all 324 images matched, but 12 measured layout tests failed (11 also failed on iOS 26.2 under Xcode 27.2). The 'make snapshot passes with 0 failures' check could not go green under the no-Swift bound (asks 5 and 6).

