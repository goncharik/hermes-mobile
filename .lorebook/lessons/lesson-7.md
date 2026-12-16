```toml
key = "lesson-7"
kind = "lesson"
number = 7
state = "active"
version = "l-lesson-7-18f17a1992e50058"
seq = 2
base = "l-lesson-7-18f144ae2b415618"
author = "foreman"
human = false
adr = false
title = "role: work; failure: ticket.red"
short = "When a toolchain or simulator bump Ticket hits failing tests it may not touch, run them on main with the same Xcode first. If they fail there too, report them by name as a base failure so a separate fix Ticket is made; do not ask to widen the Ticket."
cue_failure = "ticket.red"
cue_role = "work"
at = 2026-12-15T16:26:16Z
```

Cue: role: work; failure: ticket.red
Lesson: When a toolchain or simulator bump Ticket hits failing tests it may not touch, run them on main with the same Xcode first. If they fail there too, report them by name as a base failure so a separate fix Ticket is made; do not ask to widen the Ticket.
Evidence: snapios27#01 (ticket 10), Runs 11 and 12, question #6. The 11 measured tests also failed on main under Xcode 27.2 / iOS 26.2.

