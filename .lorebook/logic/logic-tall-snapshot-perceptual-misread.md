```toml
key = "logic-tall-snapshot-perceptual-misread"
kind = "logic"
state = "active"
version = "v-f6da92e46e61ed53"
seq = 1
author = "worker:fix"
human = false
adr = false
title = "Why the 8100-px setup guide snapshot fails on a one-pixel drift"
short = "A tiny drift in testAgentSetupGuide_advancedExpanded reads as ~1.4% mismatch; re-record that one baseline"
at = 2026-12-15T16:22:31Z
```

AuthSnapshotTests.testAgentSetupGuide_advancedExpanded renders 1170x8100 px, just under the Metal texture limit. When the render matches the baseline byte for byte, SnapshotTesting passes on its memcmp. One 16-bit step of gradient noise in a single pixel (the Tailscale icon, x184 y4175) fails both memcmp checks. SnapshotTesting then runs its CoreImage perceptual compare, which misreports this tall image as 98.6% matching with a lowest precision of 0.889. The written failure PNG differs from the baseline by that one pixel only. Fix: delete only that baseline and run the test twice (it records, then asserts). Never use make snapshot-record for this. Seen on 2026-12-15: make snapshot failed this way on main and on quote#01.
