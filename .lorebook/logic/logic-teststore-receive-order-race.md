```toml
key = "logic-teststore-receive-order-race"
kind = "logic"
state = "active"
version = "v-8662810b88bf2302"
seq = 4
base = "v-a11f807ddaa0866d"
author = "worker:fix"
human = false
adr = false
title = "A TestStore with exhaustivity off hides two things: actions that arrived earlier, and a finish that ran out of time"
short = "Two receives in a row for answers of independent effects fail at random, and store.finish(timeout:) runs out without a word on a busy Mac. Wait with store.send(...).finish(timeout:), skip the received actions, then check the state."
refs = ["HermesKit/Tests/HermesKitTests/ServerPageFeatureTests.swift", "HermesKit/Tests/HermesKitTests/AgentUpdateTests.swift"]
at = 2026-12-25T09:15:04Z
```

With `exhaustivity = .off`, `receive(\.b)` also consumes every action that arrived before it. When `.a` and `.b` come from effects that run side by side (a server page load starts the server check, the profiles, the plugin info and the agent update read at once), `receive(\.b)` then `receive(\.a)` passes only if `.b` came first; otherwise it fails with "Expected to receive an action matching case path, but didn't get one." `reconnectAfterALostAnswerDoesNotOfferUpdate` (servers#07) failed at random this way, rarely in the whole suite and more often in small runs. Let the effects finish, call `await store.skipReceivedActions()`, then check the state. Keep receives in a row for steps that follow each other inside one effect. To prove an order race, slow one stub with a short sleep and see the old test fail every time.

To let the effects finish, prefer `await store.send(.x).finish(timeout:)` to `await store.finish(timeout:)`. With `.off(showSkippedAssertions: false)` the store's own `finish` says nothing when its time runs out: the test goes on, and the next state check fails as if the reducer were wrong. The `finish` of the sent action's task always reports it ("Expected task to finish, but it is still in-flight").

That time is real time, also with an ImmediateClock: each of its sleeps runs 20 background-priority tasks one after the other, so a long poll is slow on a busy Mac. `receiptThatNeverArrivesEndsUnknownNotSuccess` (360 polls) takes 0.6 s alone, but its limit of 60 s ran out in `make test` on 2026-12-25 with a load average of about 300 (servers#05, Run 407). It has 600 s now. To prove this cause, set the limit to 1 ms: the same lines must fail.

`cm run checks-now` on an unchanged tree gives back the stored result, a red one too: the answer comes at once, with the same seconds in the text. Only a changed tree is checked again.

