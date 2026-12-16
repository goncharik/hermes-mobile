```toml
key = "logic-tuist-worktree-root"
kind = "logic"
state = "active"
version = "v-90a7ec0cdecb2a15"
seq = 1
author = "worker:work"
human = false
adr = false
title = "tuist generate in a CM slot worktree needs a temporary Tuist/ dir"
short = "Slot worktrees have a .git FILE, so tuist cannot find its root; mkdir Tuist (empty, untracked) before make generate, rmdir after."
at = 2026-12-14T21:12:55Z
```

In a git worktree .git is a file, and tuist 4.x only accepts a directory containing a Tuist dir or a .git DIRECTORY as root, so 'make generate' / 'make build' fail with 'Couldn't locate the root directory'. An empty Tuist/ at the repo root fixes it; git does not track empty dirs. Also: on this machine (Xcode 27.2, iPhone 17 Pro iOS 26.2 sim) 'make snapshot' on clean main fails 214 test cases (248 issues) with 'Snapshot does not match reference' — environment drift, not a regression; compare the failing set against main before blaming a change.
