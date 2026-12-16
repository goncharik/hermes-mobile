```toml
key = "logic-swiftpm-resolved-drops-snapshot-pin"
kind = "logic"
state = "active"
version = "v-b910b1f104ab7e04"
seq = 1
author = "worker:work"
human = false
adr = false
title = "swift build/test in HermesKit drops the swift-snapshot-testing pin from Package.resolved"
short = "Restore HermesKit/Package.resolved with git checkout before committing"
at = 2026-12-14T21:19:25Z
```

Running swift build or swift test --package-path HermesKit rewrites HermesKit/Package.resolved: new originHash, swift-snapshot-testing pin removed (that package is used only by the Tuist app test target). Run git checkout -- HermesKit/Package.resolved before committing; commit 63c4d3f had to restore it once already.
