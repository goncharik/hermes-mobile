```toml
key = "lesson-3"
kind = "lesson"
number = 3
state = "replaced"
version = "l-lesson-3-18f140751dc1b178"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "An xcodebuild check line for HermesMobileTests must pin the runtime: '-destination platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2' (or the id from scripts/snapshot.sh's lookup). With no OS, xcodebuild picks the newest runtime, and this Mac has no iPhone 17 Pro on it."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-14T22:49:58Z
```

Cue: stack: swift; role: analyst
Lesson: An xcodebuild check line for HermesMobileTests must pin the runtime: '-destination platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2' (or the id from scripts/snapshot.sh's lookup). With no OS, xcodebuild picks the newest runtime, and this Mac has no iPhone 17 Pro on it.
Evidence: newchatfocus#01 fix round 3: the check line went red only because no iPhone 17 Pro exists on iOS 27.2; with OS=26.2 it passed 38/0.

