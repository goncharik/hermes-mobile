# Servers (#63)

Everything the app stores or sends belongs to one server of an ordered list. The session list shows
the chats of all of them (`docs/features/session-list.md`, "Every server and profile in one list").
Settings lists the servers, adds one, and has a page for each, which also removes it
(`docs/features/settings.md`, "A server's page"). A new chat can go to any of them ("Where a new chat
goes", below).
This doc covers what is under it: the list, the identity of a chat, what is per server, launch and
sign-in, adding and removing, finding the chat a push names, the migration of an install that had
one server, and clearing one server.

## The server list

`PreferencesClient.loadServers` / `saveServers` keep `[Server]` (`hermes.servers-v1`): a stable
`ServerID`, a name (may be empty) and the address. `ServerConnection` carries the `serverID`, so
every request says which server it is for.

- **The app runs the first entry.** An onboarding sign-in calls `putServerFirst(_:address:)`; a
  server added in Settings goes last (`appendServer`). "Runs" is what is left for one server: the
  launch check with one server. Everything else covers all of them or names its server.
- **One address, one entry.** `serverID(forAddress:)` returns the id of the entry with the same
  address (`Server.isSameAddress`: the case of scheme and host and a trailing slash don't count,
  the port does). A new address gets a new unique id.
- **Attempts to a new address share one id.** `newServerID(address)` keeps the id it gave until
  the server is listed. "The newest sign-in owns the credentials" (`BearerStoreClaim`) holds
  within one token store and one Keychain item, so two attempts under two ids could both land.
- **A name is edited on the server's page** (`renameServer`). Screens show `Server.displayName`: the
  name, or the address without one. Where that is too long (a new chat's server line),
  `Server.shortName`: the name, or the address host.
- **`ServerID.migrated`** is the fixed id of the server an install had before the list.

## Identity

| Type | Is |
| --- | --- |
| `ChatID` | server + profile + session id |
| `CronJobID` | server + profile + job id |

The same session id on another server or in another profile is another chat. Row ids, pins, unread
counts, in-flight guards, the live slot, approval badges, push marks, snapshots, anchors and drafts
are all keyed by `ChatID`; the bare `sessionID` is only for the wire and for Copy ID. The clients
that load rows (`HermesRESTClient`, `HermesProfileClient`) stamp the id from the request's
connection and profile. An omitted profile and `default` are the same key (`ProfileKey`).

**A profile can be unknown** (`ProfileKey.unknown`), in two cases:

- **Migrated data.** Snapshots, anchors, pins and unread counts were stored without a profile. Such
  an entry matches by server + session id (`ChatID.matches`) until a loaded row
  (`resolvingProfiles(from:)`) or a save (`ChatSnapshotStore.resolveProfile`) gives the profile;
  then the exact key replaces it. An exact entry that already exists wins.
- **A push** names only a session id. It matches the live slot or the loaded row with that id. An
  approval entry for neither keeps the unknown profile and, unless exactly one server is listed, the
  unknown server too (`ServerID.unknown`, which matches every server). A tap finds the real chat
  ("Finding the chat a push names", below).

So a set that can hold such an entry (`pendingApprovalSessionIDs`, `needsInputSessionIDs`) is read
with `containsMatch` and changed with `insertMatching` / `removeMatching`, never with `contains`.

## What is per server

| Per server | Where |
| --- | --- |
| Sign-in | `KeychainClient`: one item per server id |
| Cookies and `URLSession` | `ServerTransports` |
| Bearer tokens | `BearerTokenStores`: one `BearerTokenStore` each |
| Pins, pin migration, unread counts | `PreferencesClient`, `hermes.server.<id>.…` |
| Last used profile (`loadLastUsedProfile`): the last new chat sent there | same |
| Whether the server has profiles (`loadProfilesSupported`) | same |
| Owned agent update | same; its `scope` (server + account) check stays |
| Whether push is available | `ListServer.pushAvailable`, not stored |
| Snapshots, turn anchors, drafts | `ChatSnapshotStore`; `maxSessions` and `maxDrafts` apply per server |

A stored last used profile also says that the server has profiles (`knowsProfiles(of:)`); the 404 of
the profiles request drops both (`forgetProfiles(of:)`).

**Device-wide:** the last used server (`loadLastUsedServer`), the choice of the list's pills
(`loadSessionFilter`), the order of the pins across all servers (`loadPinOrder`), swipe action, read aloud, Live Activity
toggles, onboarding tips, app icon, model favorites and collapsed providers, push token, push card
snooze.

### Keychain

A read has three answers (`KeychainRead`): `.found`, `.notFound`, `.unreadable(status)`. Only
`.notFound` means signed out. `.unreadable` raises the connection-failed screen; its Retry sends
`signInReadRequested`, which reads the Keychain again. It never lands on Welcome and deletes
nothing. With several servers there is no such screen: the server's line says "Can't reach", and
every load reads it again.

With one server, launch reads its item. With several, the list reads all of them before its first
request (`ListServer.readSignIn`). Settings and a new chat read what they need too. All of them fill
the token store only while that is empty (`restore(…onlyIfEmpty:)`), because the store may already
hold a newer pair than the Keychain.

### Transport

Cookies are scoped by host, not by port, so two servers on one host would overwrite each other's
sign-in in one jar. `ServerTransports.session(for:)` gives each server an ephemeral `URLSession`
with its own in-memory jar, and all four clients (REST, profiles, file preview, gateway with its
ws-ticket mint) take their session from it. The Keychain item is the durable copy of a cookie
sign-in; `loadSession` and `activateCookieSession` fill that one server's jar.

Requests made before a server exists (status probe, provider list, OAuth token exchange) use
`ServerTransports.probe`, whose jar no server shares.

**The process-wide cookie jar is retired.** Only `ServerMigration.swift` may name it, to empty it
once. `URLSession.shared` and a `.default` configuration use that jar silently, so no client may
use them either.

## Launch and sign-in

- **One server**: launch checks it first. An unreachable server raises the retry screen, a rejected
  sign-in goes back to onboarding (#62). Nothing about that changed.
- **Several servers** (`StoredSignIn.several`): the list opens at once, without a check. Each server
  reports its own problem with a line above the list (`ServerNotice`).
- **Sign in on that line** opens `ReauthFeature` for that server only (`serverNeedsSignIn` →
  `raiseReauth`). Its way of signing in is asked first (`signInMethodLoaded`). A chat whose session
  died opens the same sheet for its own server.
- **"Not now"** stands in place of "Quit to start" while more than one server is listed
  (`ReauthFeature.State.canWait`). It closes the sheet and changes nothing.
- **The same user** goes on (`applySignIn`): the new sign-in replaces the dead one in the list and in
  a chat on that server. **Another user** starts clean: with several servers only that server's stored
  data, rows, badge entries and open chat go.

## Adding a server

"Add server" ends the Servers section in Settings. It presents `ConnectionFeature` in a sheet with
`State(adding: servers)`: the onboarding's Server step as the root (`addingServer`), then Sign in,
each with a Cancel button, no Welcome (`docs/features/onboarding.md`, "Adding a server").

- **Nothing is listed before the sign-in worked.** Then the Sign in step lists the server after the
  others (`appendServer`), and the list loads its chats and registers it for push
  (`SessionListFeature`, `serverAdded`). The app keeps running the first server.
- **Cancel leaves nothing.** A sign-in puts its cookies or tokens in place before the server proved
  them. So `AppFeature` watches `addServer?.signInURL` and clears that server's data once the step is
  gone and the server is not listed. One `.onChange` covers every way out: Cancel, Change, a swipe, a
  push tap that leaves Settings.
- **That clear can run on a cancelled task.** The Cancel button closes its own sheet, which cancels
  the effect that sent the action, and `BearerTokenStore.clear(claim:)` refuses a cancelled caller.
  `ServerDataCleaner` therefore uses `abandon()`, which does not look at the task.
- **A server that is listed already is refused**, by name, under the address field. Compared are
  scheme, host and port (`Server.isSameAgent`). The typed address is checked at once; an address whose
  `:9119` fallback answers is checked again with the address that answered.

## Removing a server

Remove server on the server's page, confirmed. It replaced Sign out. `AppFeature.removeServer`:

1. Clears that server's stored data (`ServerDataCleaner.clear(_:keepsTokens: true)`) and its list
   entry. The other servers' sign-ins, pins, drafts, snapshots and last profiles are not touched.
2. Drops its rows, badge entries, notices and requests from the list. Pills that chose it are cleared.
   The last used server falls back to the first in the list. Badge entries without a known server go
   too: they most likely wait on a server that did not answer.
3. Closes its chat if that is the open one, without saving it again. On iPad a new chat takes the seat.
4. Takes its rows out of the widgets and the Live Activity. If no server has answered yet, the widgets
   are written empty, because they still show an earlier run.
5. Unregisters push there, signs out there, and only then drops the tokens (`signOutOnServer`).

Requests to the server are best effort: it can be gone, which can be why it is removed.

**Removing the last server is the full sign-out** (`AppFeature.signOut`): everything goes, back to
Welcome. Log Out on the retry screen and, with one server, Quit on the re-login sheet are the same
function.

A write of what belongs to a server must run in the reducer, not in an effect. An effect still under way
at the removal would bring the data back (unread counts did).

## Finding the chat a push names

A push carries only a session id, and an old link or widget file no server. `AppFeature` looks in this
order (`reduceOpenSessionRouting`):

1. the live slot, unless its session was never found;
2. the loaded rows of every server; of several with that id, the one updated last;
3. the servers (`SessionLookup`): `GET /api/sessions/{id}` on each, in each of its profiles
   (`HermesRESTClient.session`; without `?profile=` where the profiles API is missing). A 404 means
   "not here". Of several, the one updated last.

A server copied to another machine has the same chats with the same dates. Equal dates go by the fixed
order of `SessionScope` (`docs/features/session-list.md`, "Loading") in 2 and in 3 (`newest(of:)`), so
the same chat opens, loaded or not, and also while a search shows only the hits of one server.

A link that names a server is matched and asked for only there; the profile it names is taken first, but
a chat renamed to another profile is still found. An old link names no server, and two servers can have
the chat in a profile of that name: the date and the fixed order decide there too, not the first answer.

- **Time.** The lookup waits 10 seconds at most, and 2 more for the others once one server has the
  chat. The list shows "Looking for the chat…" fixed above the rows, wherever it is scrolled to
  (`State.chatLookup`), and what is on screen stays until the answer. Another tap or opening a chat
  ends the lookup.
- **Found**: the chat opens under the server and profile that have it. An unsent draft kept under a
  profile name the server no longer has, the stored one or the one the link names, comes along
  (`adoptDraft`).
- **Not found**: the app goes to the list, which says so, and names each server that did not answer. A
  server without a readable sign-in counts as one. A link to a removed server says that its server is
  no longer in the app. **No chat is created.**
- **The approval badge** stays while the lookup runs. Found: the chat opens with the recovery hint, then
  the entry goes. Everyone said 404: the entry goes. A server was silent: the entry stays, now with
  unknown server and profile (`settleApprovals`), so opening the chat from any server later clears it
  and arms the hint.
- **A cold launch** stashes the tap and replays it once the list exists. It needs no check of the
  address it was stashed under: the lookup finds the chat, or says that there is none.
- **A push delivered in the background** marks a session as finished from the slot and the loaded rows
  only. It asks no server.

## Where a new chat goes

Every new chat starts on the server and profile of the last new chat that was SENT: New session,
the Home Screen quick actions, Shortcuts, the widgets' "New chat" links and the empty chat beside
the list on iPad. `AppFeature.newChatTarget` is the one place that resolves it.

- **What is remembered.** The last server and, for each server, the last profile
  (`PreferencesClient.rememberNewChat`). Written once per chat, when its first message lands
  (`awaitsFirstPersist` goes off). Never by a menu choice, a first send that failed, or the list.
- **Fallbacks.** A deleted profile → the server's default one. A server that is gone, or whose
  sign-in can't be read → the first in the list. A server without profiles → no profile.
- **The menus** are in the empty hero (`docs/features/ipad-layout.md`). A choice is kept on the chat
  (`ChatFeature.State.newChatChoice`); a chat without one follows the last used pair. Another server
  brings the profile last used there. "Ask my agent" is given its server the same way
  (`Delegate.createSession(initialComposerText:server:)`).
- **A switch replaces the slot** through `teardownSlot`, then `.switchLiveChat`: the chat is built
  again on the new pair and dialled. Nothing is left on the old server, because a new chat has no
  session there before its first send. The text and attachments come along; a picked model or effort
  does not. The screen, its marker and the composer view stay, so the keyboard does too.
- **When it can switch** (`canSwitchNewChat`): not while a recording, a paste or a picked attachment
  is still loading, not while the first send runs or the model picker is open, and never after the
  first message. A first send that failed leaves the menus on.
- **Profiles** come from the list for its own server; for another one, or while the list has none, they
  are read once the chat is connected (`newChatProfilesRead`). News in them (the capability verdict, a
  deleted profile) moves an unsent chat the same way (`updateNewChat`). It waits for composer input
  that is still loading. So the first chat on a server nothing is known about connects twice: without
  a profile, then in the default one.

**The list's pills have their own choice** (`loadSessionFilter`). It never writes the last used pair
and never moves a new chat.

An open chat can be on any server, also on one the pills hide. So whatever acts on the slot uses the
CHAT's connection and profile, and what a server says (the delete verdict, a sign-in) reaches the slot
only when it is on that server. A token saved on a server's page reaches the open chat of that server
like a sign-in by the same user: a chat that is not connected dials again with it, a connected one
keeps its socket and uses it for the next dial.

## Migration

`ServerMigration.run()` runs before the first Keychain read of a launch and does nothing once the
old address is gone. In order:

1. Copy the Keychain item (`session-token`, the raw-token form included) to the item of
   `.migrated`.
2. Copy pins, unread counts, pin migration, last profile and owned update to its keys.
3. List the server.
4. Read all of it back. Anything missing or different throws, and nothing old is removed.
5. Empty the retired cookie jar, delete the old Keychain item, the old prefs, and last
   `hermes.server-url`.

The old address goes last, so a run stopped at any step is found again, and data that is no longer
in the old place is not written, so a repeated run can't replace moved data with nothing. An
unreadable Keychain throws before anything is written.

The chat database moves its own rows in one transaction: `v3: server and profile keys`, appended
after v1 and v2. Snapshots and anchors get the unknown profile, stored as `''`. Drafts keep their
profile, text and date.

## Clearing

`ServerDataCleaner` is the one place that knows what a server owns.

- **`clear(server, replacement:keepsTokens:)`** clears one server: tokens, Keychain item, cookies,
  prefs, chats and drafts. Its list entry stays; `removeServer` drops it. With `replacement` (another
  user just signed in on this server) the new credentials, already stored, stay. `keepsTokens` leaves
  the tokens in memory for a caller that still signs out with them. Used by Remove server, by adding a
  server that was given up, by a re-login as another user and by the sign-in after rejected
  credentials (`docs/architecture.md`, `ChatSnapshotClient`).
- **`clearAll(signingOutOf:)`** is a full sign-out: every server, the list and the prefs a logout
  resets. The Keychain part is `deleteAllSessions`, which goes by the app's Keychain service, not by
  known ids: iOS keeps Keychain items when the app is deleted but not the server list, so after a
  reinstall an old sign-in sits under an id nothing knows. Used by removing the last server, Log Out
  on the retry screen and Quit on the re-login sheet.

`rest.unregisterPush` and `rest.logout` authenticate with the server's tokens, so they run before
its tokens go (`docs/features/oauth-sign-in.md`, "Ordering contract"). `clearAll` leaves the tokens
of the signed-out connection to `signOutOnServer`, and so does `clear` with `keepsTokens`.
`detachPersistence()` comes before every Keychain delete in both. A cookie sign-in is the server's
jar, empty by then, so the unregister goes out through a jar of its own.

A snapshot write that was in flight during a wipe is dropped: `unlessWiped(server, since:)`
compares `wipeCount(server)`, which a wipe of that server and `wipeAll` both raise.

## Tests

- `ServerMigrationTests`: the three sign-in kinds, a repeated and an interrupted run, an unreadable
  Keychain, the read back.
- `ServerStorageTests`: two servers side by side (cookies, token refresh, keys, guards, limits,
  clearing, unknown profiles).
- `NewChatTargetTests`: where a new chat goes, the menus, the switch, the fallbacks.
  `AppLayoutTests.testSwitchingANewChatKeepsItsComposer`: the screen stays.
- `MergedSessionListTests`: the whole app over two servers with two profiles each (the merge, the
  pills, a failing and a silent server, row actions, launch, the Live Activity).
- `ServerPageFeatureTests`: a page of one server while the app runs another.
- `ServerRoutingTests`: push registration with every server, and which chat a tap or a link opens.
- `ServerManagementTests`: adding, giving an add up, a known address, removing, the last server.
  Both run the whole app over `TwoServerPhone` (`ServerTestSupport.swift`).
- `ServerTestSupport.swift` (both test targets): one-server shorthands. There a bare string is a
  chat on the server `.test` in the `default` profile; spell the server or profile out when a test
  is about them.
