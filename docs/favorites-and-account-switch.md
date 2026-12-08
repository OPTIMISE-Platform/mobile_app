# Favorites and the account switch

## Scope

Applies to the current favorites implementation: per-account id lists in the
Hive settings box, `favorite` on the Isar rows as an index mirror only. Covers
how an account's data is separated on the device (slots), and the interaction
between `Settings`, `FavoritesMigration`, `Auth` and `CacheHelper` when the
account in use changes, from version 0.0.381 onwards. Which platforms and
accounts exist, the limit and the push rules are in
`docs/accounts-and-platforms.md`.

**Not this if** you are looking at the `app/favorite` device attribute or at a
`setFavorite` call: that was the server-side variant, implemented and removed
again before release. Nothing in the current code reads or writes it, and an
installation that still has such attributes on the backend ignores them.

`geltung: allgemein` for this repository, the ordering constraints below
follow from the code, not from a single observation.

## Account key and slot

An account is identified by its **account key**: the `sub` claim of the OIDC
id token on OPTIMISE, `<platform id>:<sub>` on any other platform
(`PlatformConfig.accountKey`). A username can change, the `sub` cannot.

The account's **slot** names everything that is stored per device database, so
that several accounts stay signed in side by side. `AccountRegistry` (the
setting `account_slots`) maps each known account key to its slot. A slot is 12
random characters of `a-z0-9`, or `default` (`AccountSlots.legacy`). Per slot:

| What | Name for a slot `s` |
|---|---|
| Isar database | `acct_<s>` |
| Credentials in the secure storage | `auth_credentials@<s>` |
| HTTP cache (Hive box and directory) | `dio_cache_<s>`, `cache@<s>.box` |
| Settings keys that describe the database or the session | `<base>@<s>`: `cacheUpdated_*`, `account_wipe_pending`, `favorites_moved_off_cache`, the aspect list flag of the device groups, `auth_signed_out` |
| Marks in the secure storage marks box | `auth_credentials_stored@<s>` |

The slot `default` keeps the names every installation used before slots
existed: no suffix, Isar's default database name. At the first start with the
registry, the account stored in `account` is entered on `default`, and nothing
is moved or renamed. A new login of an unknown account gets a new slot; the
legacy slot is only handed out while no registry was ever written, and the
name of a slot whose deletion is pending is never handed out again.

Favorites, sensor tabs and dashboards are not per slot but per account key,
see below, so they are independent of the slot.

## Where favorites live

Two id sets in the settings box, keyed by the account key:

```
favorite_devices_<account key>   Set<String> of device ids
favorite_groups_<account key>    Set<String> of device group ids
account                          the account key of the account in use
```

The `favorite` column on the cached device and group rows is written from these
sets when rows are stored. It exists so Isar can sort and filter on it; it is
never the source of truth. That distinction is the point of the design: with
favorites living on the cached rows, the entity cache could not be dropped
without losing user data.

Two consequences worth knowing before changing this:

- **No account, no favorites.** The getters return an empty set and the setters
  are a no-op while `account` is unset. Toggling a star before the identity is
  known must not silently write to an unkeyed list, because that list would
  then be inherited by whoever signs in next.
- **Read-modify-write is not safe on its own.** Two toggles in the same frame
  read the same set and the second write loses the first. The setters serialise
  through the settings box write, and a caller that keeps a local mirror has to
  re-read after writing rather than trusting its copy.

A logout deletes the slot, not these keys: the account returns with its
favorites, sensor tabs and dashboards when it signs in again, also on a new
slot.

## Sensor tabs and dashboards

The sensor tabs and the smart-service dashboards are per account key the same
way, under `sensor_tabs_<account key>` and
`smart_service_dashboards_<account key>`, with the same rule: empty and
unwritable without an account. Their getters and setters keep their
signatures.

An earlier version stored them unkeyed (`sensor_tabs`,
`smart_service_dashboards`, and before the tabs `pinned_sensors`), while
already recording `account`. They belong to that account: without a switch the
signed-in account takes them over when it first reads or writes one. A slot
that changes hands (see the last section) moves them to the outgoing account's
keys first (`Settings.moveLegacyAccountSettings`). The unkeyed keys are deleted
once the account's copy is written, also when the account already has one. A
read without an account leaves them in place.

The sensor page and the dashboard read their configuration only when they
mount; `refreshPressed` reloads their values, not their configuration.
`Home` keys `DeviceTabs` by `AccountEpoch.current`. A switch writes the new
key right after it advances the epoch, with no await between, so tabs mounted
again on the new epoch read the new account's.

## Migration off the rows

`FavoritesMigration.run()` copies favorites that only exist on the cached rows
into the keyed sets, once. It is guarded by `favorites_moved_off_cache` of the
slot in the settings box, and it only runs for the slot `default`: only a
database from before slots can hold favorites on its rows.

It has to run **before** anything drops those rows. Two paths can drop them:
the entity fetch paths, which replace rows wholesale, and the removal of the
account on that slot (logout) or a slot that changes hands. Each calls the
migration first. An installation upgrading from a version before 0.0.381 that
fetches before migrating loses every favorite it had, which is the common
upgrade path and not an edge case. The migration reads the rows, lists and
mark of the account in use at its start and stops when the account changed
meanwhile; the next run under that account moves the rows.

## The account switch

`Auth.switchTo(key)` makes another signed-in account the one in use. It waits
for the cleanup of a session that just ended (at most `Auth.loginTimeout`), then
runs under `_accountMutex`. Its result is an `AccountSwitch`:

| Result | Meaning | Account in use afterwards |
|---|---|---|
| `switched` | The account is in use now | the target |
| `signedOut` | Keycloak ended its session or no credentials are stored; it can sign in again | unchanged |
| `unreadable` | The credentials could not be read yet, as on an iPhone before the first unlock | unchanged |
| `unreachable` | Its token expired and the refresh failed or ran past its bound; it stays signed in | unchanged |
| `unknown` | No such account in the registry | unchanged |

The steps of `_switchLocked`, in order:

1. The target's credentials are read (background sessions are not read before).
   An expired token is refreshed first when the auth server answers. A refresh
   Keycloak refuses ends that session as below, one that fails otherwise or
   runs past its bound gives `unreachable`. An account is never put in use
   with a token the server is known to refuse. Without an answer from the
   auth server the switch goes on with the stored token.
2. `fcm_token_deletion_pending` is persisted, and the target's database is
   opened (`AccountDb.prepare`) before anything changes.
3. The commit point, with no await in between: `AccountEpoch.advance()`, the
   account key and the registry entry (stamped as most recently used) in one
   Hive write, the database in use (`AccountDb.activate`) and the signal for
   the device controls (`ActiveSlotSignal`, `docs/device-commands.md`). From
   here favorites, sensor tabs, dashboards and the message filter follow the new
   account.
4. The FCM token of the account left is deregistered at its platform in the
   background (`docs/accounts-and-platforms.md`).
5. When the platform differs from the one marked unreachable, the mark is
   dropped (`docs/platform-outage.md`).
6. The live connections are closed, the certificates stay
   (`docs/live-values.md`), and the state in memory is reset as a logout does
   (`AppState.onLogout`), so the next `init` loads the new account's data.

Nothing is wiped: every slot keeps its own database and HTTP cache, which is
why a switch back finds the cache as it was. The database left is closed once
the entity refreshes running on it have ended, at most `AccountDb.quiesceBound`
(30 s) later, and stays open past that until the next swap.

A sign-in while another account is in use ends in the same switch
(`_startSession` calls `_switchLocked` without a refresh). The sign-in records the account and stores
its credentials on its slot first, so no credentials are stored that no
registry entry names.

## Logout

`Auth.logoutActive()` logs the account in use out and returns the key of the
account that took over, or null when none is left and the login screen shows.

1. The session is revoked and the FCM token deregistered, unless the platform
   is marked unreachable. The revocation is bounded by `Auth.logoutTimeout`.
2. `FavoritesMigration.run()` runs under the outgoing account, then the session
   ends in memory (`TokenGuard` ends its tokens).
3. In one Hive write the account leaves the registry, its slot is marked signed
   out and listed in `account_slots_deleting` (`Settings.recordLogout`). The
   favorites, sensor tabs and dashboards stay.
4. The most recently used other signed-in account takes over by the switch
   above, without a refresh. One that cannot be switched to (signed out,
   unreadable) is skipped; one whose refresh failed is taken, without a
   refresh, only when no other can be. With none left, the epoch advances, the
   signal says that no account is in use, and the app state is reset.
5. `_deleteSlot` runs in the background and again at the next start while the
   slot is listed: the stored credentials, the live client certificate (unless
   the account signed in again on another slot), the HTTP cache and the Isar
   database. The slot is skipped while it is in use or still signalled to the
   device controls. Each part runs whatever the others do; only when all
   succeeded does `Settings.slotDeleted` drop the record and every settings
   key and mark of the slot.

An offline logout cannot revoke the tokens, but the deleted credentials mean
the next login signs in with the credentials it was given instead of resuming
the account. `Settings.getSignedOut()` of the slot is set before the deletion,
so a start does not read credentials that were not deleted.

## Refused renewal

When Keycloak refuses a refresh token (`invalid_grant`), the session is over
but the account stays in the registry, signed out, with its slot: the account
list shows "Sign in" for it, and signing in again as the same account reuses the
slot.

- **The account in use.** `_clearSessionData` runs in this order: the epoch
  advances and the live connections close, the account is marked signed out and
  its credentials deleted, the live certificate is deleted, the HTTP and
  metadata caches are cleared (the entity rows stay), and the state in memory
  is reset, but only without a fall back and while the epoch has not moved.
  With another account signed in, the fall back starts after that, outside
  `_cleaning`, so a login does not wait for it. The most recently used other
  signed-in account takes over as after a logout (`_fallBackAfterRefusal`).
  Meanwhile `Auth.fallingBack` is true: `Home` shows the start spinner instead
  of the tabs, so none of the ended account's screens load its data again, and
  its requests are cancelled. The fall back is bounded by `Auth.loginTimeout`.
  Past it the login screen shows as without another account, the account stays
  known and signed out, and a switch that comes late is dropped
  (`proceed`, `_Superseded`). Without another account the login screen shows at
  once. In every case `Auth.sessionEnds` then fires a `SessionEnd`, with
  `inUse` null when the login screen shows, and `Home` shows it as a toast.
- **A background account.** Only the credentials and the certificate go, the
  account is marked signed out, nothing is announced.

A transport error, a timeout or a 5xx never ends a session.

## A slot that changes hands

`Auth._rememberAccount` compares the credentials of the session in use with the
registry entry of its slot. When they name another account, as a kill during a
login in a version from before slots can leave them, the slot goes to the
account of the credentials and its data is wiped
(`CacheHelper.switchAccount`):

1. Under the outgoing account: `FavoritesMigration.run()` and
   `Settings.moveLegacyAccountSettings()`. A failure of either is logged and
   the rest goes on.
2. `account_wipe_pending` of the slot and `fcm_token_deletion_pending` are
   persisted, then `AccountEpoch.advance()` and `Settings.setAccount`.
3. The reset in memory, then the wipe in parts that each run whatever the
   others do: the HTTP and metadata cache, the entity rows and notifications,
   the `cacheUpdated_*` timestamps of the slot, the certificates of accounts
   that are not in the registry. The flag is cleared only when every part
   succeeded.

While the flag is set, every sign-in and the app start (`AppInitializer.openCache`)
retry the wipe and only it. It may drop rows of the account now signed in. An
entity refresh running across it notices the wipe (a counter bumped inside the
wipe's transaction, checked inside each write and before the refresh marks
itself) and stops without marking its collection, so the next refresh refills
it. `docs/cache-freshness.md` has the rules for loads across an account
change.

A transient `NotLoggedIn` never triggers any of this: it must not destroy the
offline database of the account that is still signed in.

## Verification

`account_registry_test.dart`, `account_db_test.dart`, `auth_accounts_test.dart`
and `auth_account_races_test.dart` drive slots, switch, logout and the fall
back with identities built in the test, `account_change_memory_test.dart` the
reset of the state, and `settings_test.dart` the keyed settings. The favorites
migration over real rows is not covered; re-run these by hand after changing
the storage, the migration or the switch:

- Star an entity, restart, star still set.
- Sign in as A, add B, switch to B, then back to A: B sees neither A's devices
  nor A's favorites, and A's list is unchanged on return.
- Log A out: B stays in use. Sign A in again: its favorites are back, its
  database is empty until the first refresh.
- The migration path only exists on an installation that has favorites on its
  cached rows, so it needs an upgrade over an existing install rather than a
  fresh one.
