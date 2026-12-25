```toml
key = "logic-swiftpm-resolved-drops-snapshot-pin"
kind = "logic"
state = "active"
version = "v-2eb368913b9bcefa"
seq = 5
base = "v-e4ea12a3a028e9ba"
author = "worker:work"
human = false
adr = false
title = "HermesKit/Package.swift declares swift-snapshot-testing only to keep its entry in Package.resolved"
short = "Keep the unused-looking dependency line in HermesKit/Package.swift: without it every swift build/test drops the entry from Package.resolved"
refs = ["HermesKit/Package.swift", "HermesKit/Package.resolved", "Project.swift"]
at = 2026-12-25T03:41:37Z
```

swift build / swift test in HermesKit removed the swift-snapshot-testing entry from HermesKit/Package.resolved, because only the Tuist app test target used the package, and automatic commits after the tests landed that loss three times (6819885b, f3ac2369, b38577eb). Since servers#15 HermesKit/Package.swift declares the package at the same exact version as Project.swift. No target there uses it, so SwiftPM warns "not used by any target": expected, do not remove the line. swift test and tuist generate then both leave the file unchanged, and no restore after a test run is needed. AcknowledgementTests (make test) fails when the entry is missing. An upgrade changes Project.swift, Package.swift and the entry together. originHash follows the text of the manifests and is rewritten only when the entries change, so a different originHash alone means nothing.
