```toml
key = "lesson-4"
kind = "lesson"
number = 4
state = "replaced"
version = "l-lesson-4-18f141d6bd9899c0"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "For a Ticket check that runs xcodebuild test on HermesMobileTests, don't hard-code a device or OS. Use the device and runtime scripts/snapshot.sh defaults to (SIM_NAME / SIM_OS), or call scripts/snapshot.sh itself. The default moves when the Mac's simulator moves (iPhone 17 Pro/iOS 26 → iPhone 18 Pro/iOS 27 in r8), and checks with a hard-coded device go red before they build. This replaces the device named in lesson-2 and lesson-3."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-14T23:15:16Z
```

Cue: stack: swift; role: analyst
Lesson: For a Ticket check that runs xcodebuild test on HermesMobileTests, don't hard-code a device or OS. Use the device and runtime scripts/snapshot.sh defaults to (SIM_NAME / SIM_OS), or call scripts/snapshot.sh itself. The default moves when the Mac's simulator moves (iPhone 17 Pro/iOS 26 → iPhone 18 Pro/iOS 27 in r8), and checks with a hard-coded device go red before they build. This replaces the device named in lesson-2 and lesson-3.
Evidence: newchatfocus#01 fix round 3 went red on iOS 27.2 because no iPhone 17 Pro exists there (lessons 2 and 3 hard-code that device). r8 moves the snapshot default to iPhone 18 Pro / iOS 27.

