```toml
key = "lesson-2"
kind = "lesson"
number = 2
state = "replaced"
version = "l-lesson-2-18f13d58958004f0"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "When a Ticket check runs xcodebuild test on a named simulator, pin the OS in -destination (e.g. 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2'), the same runtime scripts/snapshot.sh pins (SIM_OS=26). Without OS, xcodebuild picks the newest runtime, where that device may not exist, and the check fails before it builds."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-14T21:52:56Z
```

Cue: stack: swift; role: analyst
Lesson: When a Ticket check runs xcodebuild test on a named simulator, pin the OS in -destination (e.g. 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2'), the same runtime scripts/snapshot.sh pins (SIM_OS=26). Without OS, xcodebuild picks the newest runtime, where that device may not exist, and the check fails before it builds.
Evidence: newchatfocus#01: the ComposerTextViewTests check failed on iOS 27.2 with no 'iPhone 17 Pro'. The same command with ',OS=26.2' passed (38 tests, 0 failures).

