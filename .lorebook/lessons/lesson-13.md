```toml
key = "lesson-13"
kind = "lesson"
number = 13
state = "active"
version = "v-a64fb55110389810"
seq = 1
author = "analyst"
human = false
adr = false
title = "stack: swift; role: analyst"
short = "In a Ticket that asks for snapshot tests, name every test (each state, light and dark, text size) and count the names in a check; a grep for one word passes with a single test. When a Ticket removes a button or retires an API, add a negated grep for it, with its short forms (.shared) and implicit uses. When it changes an identifier's type, name one search that finds every collection keyed by it."
cue_role = "analyst"
cue_stacks = ["swift"]
at = 2026-12-24T21:05:28Z
```

Cue: stack: swift; role: analyst
Lesson: In a Ticket that asks for snapshot tests, name every test (each state, light and dark, text size) and count the names in a check; a grep for one word passes with a single test. When a Ticket removes a button or retires an API, add a negated grep for it, with its short forms (.shared) and implicit uses. When it changes an identifier's type, name one search that finds every collection keyed by it.
Evidence: The plan check of tickets servers#01, servers#02, servers#03, servers#04 and servers#05, before they were made: in servers#02 to servers#05 one snapshot test per grep word was enough to pass; in servers#01 nothing failed if HTTPCookieStorage.shared stayed in use, and restoringIDs and pushFinishedSessionIDs were missing from the list of bare session ids; in servers#05 nothing failed if the Sign out row stayed.

