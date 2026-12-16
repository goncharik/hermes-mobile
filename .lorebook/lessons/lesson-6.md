```toml
key = "lesson-6"
kind = "lesson"
number = 6
state = "replaced"
version = "l-lesson-6-18f143dd776c9df8"
seq = 1
author = "analyst"
human = false
adr = false
title = "role: analyst"
short = "When a Ticket moves tests to a new Xcode or simulator runtime and forbids fixing tests, do not plan a check that needs the whole suite to pass with 0 failures. Check '0 image mismatches' instead, or list the known measured-test failures and exclude them, and plan their fix as a separate Ticket."
cue_role = "analyst"
at = 2026-12-14T23:52:24Z
```

Cue: role: analyst
Lesson: When a Ticket moves tests to a new Xcode or simulator runtime and forbids fixing tests, do not plan a check that needs the whole suite to pass with 0 failures. Check '0 image mismatches' instead, or list the known measured-test failures and exclude them, and plan their fix as a separate Ticket.
Evidence: snapios27#01: after the re-record, all 324 images matched, but 12 measured layout tests failed (11 also failed on iOS 26.2 under Xcode 27.2). The 'make snapshot passes with 0 failures' check could not go green under the no-Swift bound (asks 5 and 6).

