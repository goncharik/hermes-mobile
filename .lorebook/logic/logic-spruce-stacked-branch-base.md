```toml
key = "logic-spruce-stacked-branch-base"
kind = "logic"
state = "active"
version = "v-8f50e238fe7de597"
seq = 2
base = ""
author = "worker:work"
human = false
adr = false
title = "A stacked Ticket branch conflicts again at its landing: spruce keeps the parent's old tip as its base"
short = "Red check 'spruce cannot merge' while git merge main is clean: the recorded base is stale. First look at blockers: while the landed parent is there, CM undoes the fix. Then ask the person, spruce pull, restore the merged files, spruce resolve"
at = 2026-12-25T08:36:32Z
```

A Ticket that starts on the branch of another Ticket is stacked: spruce records the parent's tip as its base (`base`, `parent`, `parent_head` in `refs/spruce/branches/<branch>:branch.toml`). When the parent lands as a squash, that commit is not on main, and spruce still lands the child from it. Every file that was merged by hand then conflicts again.

How to recognise it: the red check says "spruce cannot merge <branch> onto main: it conflicts in ...", but `git merge main` is clean or up to date, and `spruce status` says "stacked on <parent> (merged)". `git merge-tree --write-tree --name-only --merge-base=<parent_head> main HEAD` lists the same files. Seen on servers#04 after Runs 395 and 404, the same 15 files both times.

Look at `blockers` in `cm ticket show <id>` BEFORE any fix. While the landed parent Ticket is still listed there, CM stacks the branch on it again after each `ready`, and the fix is lost: on servers#04 the pull of Run 404 was undone 8 seconds after `ready` ("stack on" in `git log refs/spruce/branches/<branch>`). The person clears it with `cm ticket unblock <ticket> --from <blocker>`; only then one pull makes sense (lesson-14).

What does not help: `git merge main` (never changes the record), `spruce branch adopt` (refuses a tracked branch), `spruce pull` without a reachable remote or with pushing off (the record is rolled back).

The fix, with a clean working copy: `H=$(git rev-parse HEAD)`; note the tree that `git merge-tree --write-tree main HEAD` prints; `spruce pull --json` (commits the conflicting files with markers); `git checkout $H -- <the files listed under conflicts>`; `git write-tree` must print the noted tree; `spruce resolve`. Then the record has main as base and no parent, and both merge-tree commands are clean. Run 405 did this on servers#04 with `blockers` empty.

`spruce pull` and `spruce resolve` also send the branch's record to GitHub (an anonymous copy: commit hashes and times), and a Worker's rules say never push. So ask with `cm ask` each time: the person's yes is for one pull on one branch (questions 45 and 46).

