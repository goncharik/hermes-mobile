```toml
key = "lesson-13"
kind = "lesson"
number = 13
state = "active"
version = "v-2f74f450636be676"
seq = 2
base = "v-a64fb55110389810"
author = "foreman"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "In a Ticket that asks for snapshot tests, name every test (state, light and dark, text size) and count the names in a check, because a grep for one word passes with a single test. For a removed button or API add a negated grep that also covers short forms (.shared) and implicit uses; for a changed identifier type name one search that finds every collection keyed by it."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-24T22:03:42Z
```

Cue: stack: swift; role: analyst
Lesson: In a Ticket that asks for snapshot tests, name every test (state, light and dark, text size) and count the names in a check, because a grep for one word passes with a single test. For a removed button or API add a negated grep that also covers short forms (.shared) and implicit uses; for a changed identifier type name one search that finds every collection keyed by it.
Evidence: The plan check of tickets servers#01, servers#02, servers#03, servers#04 and servers#05, before they were made: in servers#02 to servers#05 one snapshot test per grep word was enough to pass; in servers#01 nothing failed if HTTPCookieStorage.shared stayed in use, and restoringIDs and pushFinishedSessionIDs were missing from the list of bare session ids; in servers#05 nothing failed if the Sign out row stayed.

