```toml
key = "logic-swiftpm-resolved-drops-snapshot-pin"
kind = "logic"
state = "active"
version = "v-e4ea12a3a028e9ba"
seq = 3
base = "v-b910b1f104ab7e04"
author = "worker:work"
human = false
adr = false
title = "swift build/test in HermesKit drops the swift-snapshot-testing pin from Package.resolved"
short = "Restore the pin in HermesKit/Package.resolved after the last swift test; Project.swift fixes the version exactly"
at = 2026-12-24T18:50:58Z
```

Running swift build or swift test --package-path HermesKit rewrites HermesKit/Package.resolved: new originHash, swift-snapshot-testing pin removed (that package is used only by the Tuist app test target). After the last run, check git diff main -- HermesKit/Package.resolved and restore it before committing. If HEAD itself has lost the pin, a plain git checkout -- is not enough: take the file from a commit that has it (0fb16f8b). Project.swift requires swift-snapshot-testing .exact("1.19.4"), so a lost pin no longer changes the version used by the snapshot tests; an upgrade must change Project.swift and the pin together.
