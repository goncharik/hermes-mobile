```toml
key = "logic-xcode27-measured-tests-fail"
kind = "logic"
state = "active"
version = "v-4481d9fbddfecbab"
seq = 1
author = "worker:work"
human = false
adr = false
title = "12 measured HermesMobileTests fail under Xcode 27.2"
short = "ApprovalCard/Clarify/BottomActionSheet/ConnectionFailedControls fail on iOS 26.2 and 27.2; MarkdownTable RTL fade fails on 27.2 only"
at = 2026-12-14T23:40:16Z
```

With Xcode 27.2, make snapshot on iPhone 18 Pro / iOS 27.2 runs 428 tests, all 324 images match, 12 tests fail every run: ApprovalCardLayoutTests (7, Deny/Approve not found in the accessibility tree), ClarifyCardLayoutTests (Skip not in the accessibility tree), BottomActionSheetInteractionTests (destructive button not an accessibility element), ConnectionFailedControlsTests (2, isEnabled nil), and MarkdownTableLayoutTests.testFadeMaskSitsAtTheLogicalTrailingEdge (RTL fade alpha 239 not < 40). The first 11 fail the same way on iOS 26.2 / iPhone 17 Pro, so they come from the toolchain or the accessibility lookup and not from iOS 27. Only the RTL fade test fails on iOS 27 alone. Baselines are recorded on iOS 27.2 (snapios27#01).
