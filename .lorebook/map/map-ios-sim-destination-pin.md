```toml
key = "map-ios-sim-destination-pin"
kind = "map"
state = "active"
version = "v-2e0cb56ea5f374e5"
seq = 1
author = "worker:work"
human = false
adr = false
title = "Check lines naming 'iPhone 17 Pro' with no OS resolve on iOS 27.2: the Foreman added that simulator"
short = "xcodebuild fills a missing OS with the newest runtime, iOS 27.2 on this Mac. That runtime first had no 'iPhone 17 Pro', so such lines failed before building. On 2026-12-15 the Foreman created one on iOS 27.2 (B4D840E6-86F1-4D58-80E6-2AF566642688), and the line now passes. Workers create or delete no simulators. make snapshot uses the iPhone 18 Pro on iOS 27.2."
at = 2026-12-15T10:55:44Z
```

The Mac has iOS 26.2 and 27.2 runtimes, and -destination without an OS resolves on OS:latest (27.2). Until 2026-12-15, 'iPhone 17 Pro' existed only on 26.2, so the newchatfocus#01 ComposerTextViewTests check line failed with 'Unable to find a device matching the provided destination specifier', a red check across several fix rounds that a Worker could not fix (Workers can't edit check lines). The Foreman then created an 'iPhone 17 Pro' simulator on iOS 27.2 (id B4D840E6-86F1-4D58-80E6-2AF566642688); the line as written passes (38 tests, 0 failures). Workers do not create or delete simulators. iPhone 18 Pro on iOS 27.2 also works and was the person's earlier answer. make snapshot: scripts/snapshot.sh defaults to 'iPhone 18 Pro' under the iOS 27.2 header, and the baselines are recorded there.
