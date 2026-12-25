```toml
key = "logic-teststore-receive-order-race"
kind = "logic"
state = "active"
version = "v-a11f807ddaa0866d"
seq = 2
author = "worker:fix"
human = false
adr = false
title = "A TestStore with exhaustivity off drops everything that arrived before the received action"
short = "Two receives in a row for answers of independent effects fail at random. Let the effects finish, then check the state."
refs = ["HermesKit/Tests/HermesKitTests/ServerPageFeatureTests.swift"]
at = 2026-12-25T01:17:36Z
```

With `exhaustivity = .off`, `receive(\.b)` also consumes every action that arrived before it. When `.a` and `.b` come from effects that run side by side (a server page load starts the server check, the profiles, the plugin info and the agent update read at once), `receive(\.b)` then `receive(\.a)` passes only if `.b` came first; otherwise it fails with "Expected to receive an action matching case path, but didn't get one." `reconnectAfterALostAnswerDoesNotOfferUpdate` (servers#07) failed at random this way, rarely in the whole suite and more often in small runs. Use `await store.finish(timeout: .seconds(60))` and `await store.skipReceivedActions()`, then check the state. Keep receives in a row for steps that follow each other inside one effect. To prove an order race, slow one stub with a short sleep and see the old test fail every time.
