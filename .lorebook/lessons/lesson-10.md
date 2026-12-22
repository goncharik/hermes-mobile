```toml
key = "lesson-10"
kind = "lesson"
number = 10
state = "active"
version = "v-9f06048d34134d79"
seq = 4
base = "v-8e5cb1fc97541cfc"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "For a check on HermesMobileTests, use make snapshot, or pin both device and full OS version in the xcodebuild -destination (for example 'name=iPhone 18 Pro,OS=27.2'). Take the device from SIM_NAME in scripts/snapshot.sh; SIM_OS there is only the major version, so look up the installed runtime. With no OS, xcodebuild uses the newest runtime and fails if the device does not exist there."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-22T10:01:38Z
```

Cue: stack: swift; role: analyst
Lesson: For a check on HermesMobileTests, use make snapshot, or pin both device and full OS version in the xcodebuild -destination (for example 'name=iPhone 18 Pro,OS=27.2'). Take the device from SIM_NAME in scripts/snapshot.sh; SIM_OS there is only the major version, so look up the installed runtime. With no OS, xcodebuild uses the newest runtime and fails if the device does not exist there.
Evidence: newchatfocus#01: the ComposerTextViewTests check failed on iOS 27.2 with no 'iPhone 17 Pro'. The same command with ',OS=26.2' passed (38 tests, 0 failures).; newchatfocus#01 fix round 3: the check line went red only because no iPhone 17 Pro exists on iOS 27.2; with OS=26.2 it passed 38/0.; newchatfocus#01 fix round 3 went red on iOS 27.2 because no iPhone 17 Pro exists there (lessons 2 and 3 hard-code that device). r8 moves the snapshot default to iPhone 18 Pro / iOS 27.

