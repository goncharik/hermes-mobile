```toml
key = "lesson-7"
kind = "lesson"
version = "l-lesson-7-18f144ae2b415618"
state = "active"
seq = 1
author = "foreman"
human = false
adr = false
title = "role: work; failure: ticket.red"
cue_role = "work"
cue_failure = "ticket.red"
short = "When an Xcode, simulator or toolchain bump Ticket finds tests failing that its bounds forbid touching, run those tests on main with the same Xcode (on main's own default simulator) before asking the person. If they are red on main too, say so in the Report as a base failure with the test names, so a separate fix Ticket is made, instead of offering to widen the Ticket."
at = 1797293241
```

Cue: role: work; failure: ticket.red
Lesson: When an Xcode, simulator or toolchain bump Ticket finds tests failing that its bounds forbid touching, run those tests on main with the same Xcode (on main's own default simulator) before asking the person. If they are red on main too, say so in the Report as a base failure with the test names, so a separate fix Ticket is made, instead of offering to widen the Ticket.
Evidence: snapios27#01 (ticket 10), Runs 11 and 12, question #6. The 11 measured tests also failed on main under Xcode 27.2 / iOS 26.2.

