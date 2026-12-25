```toml
key = "logic-swiftpm-resolved-drops-snapshot-pin"
kind = "logic"
state = "active"
version = "v-2457b556eca466dd"
seq = 7
base = "v-2eb368913b9bcefa"
author = "worker:fix"
human = false
adr = false
title = "HermesKit/Package.resolved: keep the swift-snapshot-testing entry, and originHash must match Package.swift"
short = "Keep the unused-looking dependency line in HermesKit/Package.swift, and originHash in Package.resolved equal to the sha256 of Package.swift: with an old hash SwiftPM can take newer versions and make test fails to build"
refs = ["HermesKit/Package.swift", "HermesKit/Package.resolved", "Project.swift"]
at = 2026-12-25T20:55:52Z
```

swift build / swift test in HermesKit removed the swift-snapshot-testing entry from HermesKit/Package.resolved, because only the Tuist app test target used the package, and automatic commits after the tests landed that loss three times (6819885b, f3ac2369, b38577eb). Since servers#15 HermesKit/Package.swift declares the package at the same exact version as Project.swift. No target there uses it, so SwiftPM warns "not used by any target": expected, do not remove the line. swift test and tuist generate then both leave the file unchanged, and no restore after a test run is needed. AcknowledgementTests (make test) fails when the entry is missing. An upgrade changes Project.swift, Package.swift and the entry together.

originHash must be the sha256 of HermesKit/Package.swift (corrected in servers#19: this record said that a different hash alone means nothing). SwiftPM holds to the pins only with the right hash. With an old one it only prefers them, and a .build left half resolved by an interrupted resolve makes it drop pins and take newer versions. In servers#19 it took swift-perception 2.0.12 instead of 2.0.10, and make test failed before any test ran: "multiple packages ('swift-issue-reporting', 'xctest-dynamic-overlay') declare targets with a conflicting name: 'IssueReporting'". SwiftPM writes a new hash only when a pin changes, so after an edit of the text of Package.swift alone put the new hash in by hand: AcknowledgementTests.lockFileBelongsToTheManifest fails and prints it.

