```toml
key = "lesson-12"
kind = "lesson"
version = "l-lesson-12-18f1adb1520cd198"
state = "active"
seq = 1
author = "foreman"
human = false
adr = false
title = "role: analyst"
cue_role = "analyst"
short = "In a Ticket check line that diffs against the base (for example 'no file under X changes'), compare with the local base branch (`git merge-base HEAD main`), never with `origin/main`: the remote-tracking ref in CM slots can lag behind main, and the check then counts files from already landed Tickets."
at = 1797408703
```

Cue: role: analyst
Lesson: In a Ticket check line that diffs against the base (for example 'no file under X changes'), compare with the local base branch (`git merge-base HEAD main`), never with `origin/main`: the remote-tracking ref in CM slots can lag behind main, and the check then counts files from already landed Tickets.
Evidence: Ticket 29 (collapseid#02), Runs 37 and 38: the origin/main-first diff check went red in the train on a correct branch.

