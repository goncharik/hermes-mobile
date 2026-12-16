```toml
key = "map-snapshot-drift-xcode-27-2"
kind = "map"
state = "active"
version = "v-0896cc44c555ded7"
seq = 1
author = "worker:work"
human = false
adr = false
title = "Snapshot baselines and the empty accessibility tree under Xcode 27.2: main's fixes win"
short = "Main re-recorded every baseline on iPhone 18 Pro / iOS 27.2 and fixed the empty accessibility tree with HermesMobileTests/AccessibilityTree.swift (c26186e). The branch-only AccessibilityRuntime helper (ee257c6) and the branch's own re-record (bcb9dfc) were dropped in the merge c9190a1 on cm/newchatfocus-01."
at = 2026-12-15T10:40:51Z
```

Under Xcode 27.2, hosted SwiftUI views gave an empty accessibility tree in plain XCTest runs, and baselines recorded before 2026-11-22 drifted. On cm/newchatfocus-01 a Run first fixed this locally (AccessibilityRuntime.enable() in SnapshotTestSupport.swift, ee257c6; re-record bcb9dfc). Main then landed its own fix: AccessibilityTree (HermesMobileTests/AccessibilityTree.swift) switches accessibility automation on with the first tree walk, and every measured test walks the tree through it. Main also re-recorded every baseline on iPhone 18 Pro / iOS 27.2. In merge c9190a1, every snapshot conflict took main's image and AccessibilityRuntime was removed; make snapshot then passed 435/435. A new test that finds a SwiftUI control by label uses AccessibilityTree.element(labeled:in:). After a merge that adds test files, run tuist generate before make snapshot, or the build fails with 'cannot find AccessibilityTree in scope'.
