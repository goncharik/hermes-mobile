```toml
key = "lesson-10"
kind = "lesson"
number = 10
state = "active"
version = "v-8e5cb1fc97541cfc"
seq = 3
base = "l-lesson-10-18f1bb98a1be58c0"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "An xcodebuild test check on HermesMobileTests must pin both device and OS in -destination, using the SIM_NAME / SIM_OS defaults in scripts/snapshot.sh, or just run make snapshot. A device named with no OS makes xcodebuild use the newest runtime, and the check fails there if that device does not exist."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-18T04:27:13Z
```

Cue: stack: swift; role: analyst
Lesson: An xcodebuild test check on HermesMobileTests must pin both device and OS in -destination, using the SIM_NAME / SIM_OS defaults in scripts/snapshot.sh, or just run make snapshot. A device named with no OS makes xcodebuild use the newest runtime, and the check fails there if that device does not exist.
Evidence: newchatfocus#01: the ComposerTextViewTests check failed on iOS 27.2 with no 'iPhone 17 Pro'. The same command with ',OS=26.2' passed (38 tests, 0 failures).; newchatfocus#01 fix round 3: the check line went red only because no iPhone 17 Pro exists on iOS 27.2; with OS=26.2 it passed 38/0.; newchatfocus#01 fix round 3 went red on iOS 27.2 because no iPhone 17 Pro exists there (lessons 2 and 3 hard-code that device). r8 moves the snapshot default to iPhone 18 Pro / iOS 27.

