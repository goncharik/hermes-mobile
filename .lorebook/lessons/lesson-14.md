```toml
key = "lesson-14"
kind = "lesson"
number = 14
state = "active"
version = "v-f0b110db0cf9441c"
seq = 2
base = "v-d55806678d16ff3b"
author = "foreman"
human = false
adr = false
title = "role: foreman; failure: ticket.stuck"
short = "When 'spruce cannot merge <branch> onto main' repeats although the branch contains main, compare `parent` in `git show refs/spruce/branches/<branch>:branch.toml` with `blockers` in `cm ticket show`. If the parent is the branch of a landed blocker, do not retry or ask only for `spruce pull` (CM stacks the branch on it again after each 'ready'): the person first runs `cm ticket unblock <ticket> --from <blocker>`, then one Run does `spruce pull`."
cue_failure = "ticket.stuck"
cue_role = "foreman"
at = 2026-12-25T18:04:52Z
```

Cue: role: foreman; failure: ticket.stuck
Lesson: When 'spruce cannot merge <branch> onto main' repeats although the branch contains main, compare `parent` in `git show refs/spruce/branches/<branch>:branch.toml` with `blockers` in `cm ticket show`. If the parent is the branch of a landed blocker, do not retry or ask only for `spruce pull` (CM stacks the branch on it again after each 'ready'): the person first runs `cm ticket unblock <ticket> --from <blocker>`, then one Run does `spruce pull`.
Evidence: servers#04 (Ticket 249, blocker 248): Runs 395 and 404 ended with the same conflict; Run 404's pull was undone by CM's 'stack on' 8 seconds after 'ready'. The same loop on nfv1#04 (Ticket 144), fix Runs 246, 251 and 255.

