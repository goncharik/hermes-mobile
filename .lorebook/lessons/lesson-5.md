```toml
key = "lesson-5"
kind = "lesson"
number = 5
state = "replaced"
version = "l-lesson-5-18f142aba3516580"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "Before a Ticket says 'make snapshot passes with 0 failures', check if any test already fails on main with the current Xcode. Measured/accessibility XCTests can fail after an Xcode upgrade on every runtime. A re-record can't fix those, so the criterion should name the known failures, or a fix Ticket should come first."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-14T23:30:31Z
```

Cue: stack: swift; role: analyst
Lesson: Before a Ticket says 'make snapshot passes with 0 failures', check if any test already fails on main with the current Xcode. Measured/accessibility XCTests can fail after an Xcode upgrade on every runtime. A re-record can't fix those, so the criterion should name the known failures, or a fix Ticket should come first.
Evidence: snapios27#01: 11 measured tests fail on iOS 26.2 and 27.2 with Xcode 27.2. Earlier, newchatfocus#01 had already reported accessibility-tree layout assertion failures on main, yet the Spec still required 0 failures.

