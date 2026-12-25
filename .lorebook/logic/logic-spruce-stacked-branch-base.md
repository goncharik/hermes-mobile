```toml
key = "logic-spruce-stacked-branch-base"
kind = "logic"
state = "active"
version = "v-b66fa0a5a2ad71e8"
seq = 4
base = "v-8f50e238fe7de597"
author = "worker:fix"
human = false
adr = false
title = "A stacked Ticket branch conflicts again at its landing: spruce keeps the parent's old tip as its base"
short = "After the parent lands as a squash the child conflicts twice: 'does not merge with main' lists mostly false files (merge with the parent's work as base), then 'spruce cannot merge' (stale recorded base). For the second the person runs cm ticket unblock, then ask for one spruce pull, restore the merged files, spruce resolve"
at = 2026-12-25T09:13:53Z
```

A Ticket that starts on the branch of another Ticket is stacked: spruce records the parent's tip as its base (`base`, `parent`, `parent_head` in `refs/spruce/branches/<branch>:branch.toml`). When the parent lands as a squash, that commit is not on main, and spruce still lands the child from it. Every file that was merged by hand then conflicts again.

The child meets this twice, one after the other.

First: "does not merge with main: ... and N more". CM merges the new main into the child with git's own merge base, which is older than the parent's work, so most conflicts are false: on servers#05 23 files, 3 of them real. To find the real ones take `B`, the last commit of the branch before its own work (the parent's work plus the main of that time). `git diff --stat B main` must show only what the parent added after it. Then `git merge-tree --write-tree --name-only --merge-base=B HEAD main` lists the real conflicts, and every other file is the branch's own version (`git checkout HEAD -- <file>`). Resolve the real ones by hand and commit the merge.

Second: "spruce cannot merge <branch> onto main: it conflicts in ...", although `git merge main` is clean or up to date now, and `spruce status` says "stacked on <parent> (merged)". `git merge-tree --write-tree --name-only --merge-base=<parent_head> main HEAD` lists the same files, so it can be foreseen before the landing. Seen on servers#04 after Runs 395 and 404, the same 15 files both times.

Look at `blockers` in `cm ticket show <id>` BEFORE any fix of the second one. While the landed parent Ticket is still listed there, CM stacks the branch on it again after each `ready`, and the fix is lost: on servers#04 the pull of Run 404 was undone 8 seconds after `ready` ("stack on" in `git log refs/spruce/branches/<branch>`). Only the person can clear it, with `cm ticket unblock <ticket> --from <blocker>`; only then one pull makes sense (lesson-14). A Worker gets "a Worker does not change the Board" (`ticket.unblock.run`), also with the person's yes, so ask the person to run the command, not for leave to run it.

What does not help: `git merge main` (never changes the record), `spruce branch adopt` (refuses a tracked branch), `spruce pull` without a reachable remote or with pushing off (the record is rolled back).

The fix, with a clean working copy and no check running in the slot (the pull writes conflict markers into the files): `H=$(git rev-parse HEAD)`; note the tree that `git merge-tree --write-tree main HEAD` prints; `git ls-remote origin refs/heads/main` must be the local main; `spruce pull --json` (commits the conflicting files with markers); `git checkout $H -- <the files listed under conflicts>`; `git write-tree` must print the noted tree; `spruce resolve`. Then the record has main as base and no parent, and both merge-tree commands are clean. Run 405 did this on servers#04 and Run 407 on servers#05, both with `blockers` empty.

`spruce pull` and `spruce resolve` also send the branch's record to GitHub (an anonymous copy: commit hashes and times), and a Worker's rules say never push. So ask with `cm ask` each time: the person's yes is for one pull on one branch (questions 45 to 48).

