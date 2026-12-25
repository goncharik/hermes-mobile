```toml
key = "lesson-14"
kind = "lesson"
number = 14
state = "active"
version = "v-d55806678d16ff3b"
seq = 1
author = "foreman"
human = false
adr = false
title = "role: foreman; failure: ticket.stuck"
short = "When a Ticket repeats 'spruce cannot merge <branch> onto main' although the branch contains main, read `git show refs/spruce/branches/<branch>:branch.toml` and `cm ticket show`. If `parent` is the branch of a landed Ticket that is still in `blockers`, do not retry and do not ask only for `spruce pull`: CM stacks the branch on that parent again after each 'ready'. The person must first run `cm ticket unblock <ticket> --from <blocker>`; then one Run restacks the branch with `spruce pull`."
cue_failure = "ticket.stuck"
cue_role = "foreman"
at = 2026-12-25T04:38:27Z
```

Cue: role: foreman; failure: ticket.stuck
Lesson: When a Ticket repeats 'spruce cannot merge <branch> onto main' although the branch contains main, read `git show refs/spruce/branches/<branch>:branch.toml` and `cm ticket show`. If `parent` is the branch of a landed Ticket that is still in `blockers`, do not retry and do not ask only for `spruce pull`: CM stacks the branch on that parent again after each 'ready'. The person must first run `cm ticket unblock <ticket> --from <blocker>`; then one Run restacks the branch with `spruce pull`.
Evidence: servers#04 (Ticket 249, blocker 248): Runs 395 and 404 ended with the same conflict; Run 404's pull was undone by CM's 'stack on' 8 seconds after 'ready'. The same loop on nfv1#04 (Ticket 144), fix Runs 246, 251 and 255.

