```toml
key = "lesson-3"
kind = "lesson"
version = "l-lesson-3-18f140751dc1b178"
state = "replaced"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
cue_stacks = ["swift"]
cue_role = "analyst"
short = "An xcodebuild check line for HermesMobileTests must pin the runtime: '-destination platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2' (or the id from scripts/snapshot.sh's lookup). With no OS, xcodebuild picks the newest runtime, and this Mac has no iPhone 17 Pro on it."
at = 1797288598
```

Cue: stack: swift; role: analyst
Lesson: An xcodebuild check line for HermesMobileTests must pin the runtime: '-destination platform=iOS Simulator,name=iPhone 17 Pro,OS=26.2' (or the id from scripts/snapshot.sh's lookup). With no OS, xcodebuild picks the newest runtime, and this Mac has no iPhone 17 Pro on it.
Evidence: newchatfocus#01 fix round 3: the check line went red only because no iPhone 17 Pro exists on iOS 27.2; with OS=26.2 it passed 38/0.

