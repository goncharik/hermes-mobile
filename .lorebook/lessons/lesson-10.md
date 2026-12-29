```toml
key = "lesson-10"
kind = "lesson"
number = 10
state = "active"
version = "v-9ab53c6fcc1494e4"
seq = 9
base = "v-4d21ff77f6f0dc47"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "For a check on HermesMobileTests use `make snapshot`, or pin the device and the full OS version in the xcodebuild -destination (for example 'name=iPhone 18 Pro,OS=27.2'): without an OS xcodebuild takes the newest runtime and fails if the device is not there. Take the device from SIM_NAME in scripts/snapshot.sh and the OS from the installed runtimes, because SIM_OS is only the major version."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-29T22:05:54Z
```

Cue: stack: swift; role: analyst
Lesson: For a check on HermesMobileTests use `make snapshot`, or pin the device and the full OS version in the xcodebuild -destination (for example 'name=iPhone 18 Pro,OS=27.2'): without an OS xcodebuild takes the newest runtime and fails if the device is not there. Take the device from SIM_NAME in scripts/snapshot.sh and the OS from the installed runtimes, because SIM_OS is only the major version.
Evidence: newchatfocus#01: the ComposerTextViewTests check failed on iOS 27.2 with no 'iPhone 17 Pro'. The same command with ',OS=26.2' passed (38 tests, 0 failures).; newchatfocus#01 fix round 3: the check line went red only because no iPhone 17 Pro exists on iOS 27.2; with OS=26.2 it passed 38/0.; newchatfocus#01 fix round 3 went red on iOS 27.2 because no iPhone 17 Pro exists there (lessons 2 and 3 hard-code that device). r8 moves the snapshot default to iPhone 18 Pro / iOS 27.

