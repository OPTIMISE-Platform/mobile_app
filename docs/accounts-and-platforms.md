# Accounts and platforms

How the app signs in to one of several platforms, keeps several accounts
signed in at once, and which parts of the app follow the account in use. Start
here, the other documents hold the details.

## Scope

Covers `lib/config/platforms.dart`, `lib/services/account_registry.dart`,
`Auth` (`lib/services/auth.dart`) as far as it manages accounts,
`lib/shared/token_guard.dart`, the account section of the settings and the
sign-in form (`lib/widgets/settings/sections/account_section.dart`,
`lib/widgets/login/`). Not about one sign-in in detail (bounds, refresh, code
login, secure storage): that is `docs/platform-outage.md`. Per-account data and
the switch itself are in `docs/favorites-and-account-switch.md`.

## Platforms

The platforms are a fixed list in `PlatformConfig.all`: OPTIMISE and
smartador. Each entry holds its id, name, API URL, auth server (Keycloak URL,
realm, client id), the live broker (`liveMqttUrl`, null when it has none) and
its logo assets. Nothing of this comes from `.env`. A server address changed
in the diagnostics is an override per platform in the settings and applies to
that platform only (`Settings.getApiUrl(platform)`).

The ids of the functions and characteristics the app treats specially
(`FUNCTION_*`, `CHARACTERISTIC_*`) still come from `.env`, and so does
`KEYCLOAK_REDIRECT` unless the settings override it. They are the same on
every platform.

The platform of a signed-in account is the one its registry entry names. While
nobody is signed in it is the one chosen on the login screen
(`Auth.selectPlatform`, stored as `login_platform`). The choice can only change
while signed out. `Auth.sessionPlatform` gives the platform of the session in
use, or of the login choice while there is none. The outage mark, the online
check and the live broker follow it (`docs/platform-outage.md`,
`docs/live-values.md`).

## A platform that moved host names

A platform entry lists the addresses it had before in `formerApiUrls` and
`formerKeycloakUrls` (OPTIMISE since December 2026). New logins, API calls and
the live broker use the current ones. The former ones serve what dates from
before the move:

- **Refresh and revocation at the issuing host.** Keycloak refreshes and
  revokes a token only at the address that issued it. `Auth` therefore sends
  both to the auth server the credentials came from (`_issuedAt`: their token
  endpoint, else the `iss` of the token, which migrated credentials alone
  carry). Such a session keeps using the old auth server until it ends, the
  next login lands on the new one.
- **Platform of stored credentials.** The issuing host is matched against all
  known auth servers of each platform (`TokenGuard.authServerOf`), so a
  session from before the move still finds its platform.
- **Stored overrides.** Saving the server settings stores the defaults of that
  moment. An override that names a former default (`PlatformConfig.sameServer`:
  scheme, host, port and path alike, trailing slashes aside) counts as none,
  so the device follows the move.
- **TokenGuard.** Without an override a token may go to the current and the
  former addresses (`apiServers`, `authServers`), because URLs the platform
  made before the move still point to the old API host. Under a real override
  only the overridden server gets it.
- **HTTP cache.** Its entries are keyed by URL, so responses cached under the
  old API host miss once after the update.

## Accounts

- **Key.** An account is identified by `PlatformConfig.accountKey(sub)`: the
  plain `sub` on OPTIMISE, so installations from before the platform choice keep
  their per-account settings, and `<platform id>:<sub>` elsewhere.
  `PlatformConfig.ofAccountKey` reads the platform back.
- **Registry.** `AccountRegistry` (Hive setting `account_slots`) maps each
  account key to its slot, platform, user name and last use. The slot names
  everything that belongs to the account's data, see
  `docs/favorites-and-account-switch.md`.
- **Limit.** At most `Auth.maxSignedInAccounts` (5) accounts are signed in at
  once. A sixth login is refused with `Auth.tooManyAccounts` and its tokens are
  revoked. An account Keycloak signed out stays known and does not count.
- **One in use.** Only the session in use is refreshed and read. The others stay
  stored until a switch makes them the one in use.

## Push messages

Only the account in use receives push messages.

- On a switch the FCM token is deregistered at the platform of the account left,
  with the access token of that old session, as long as it has not expired and
  the platform can be called (`Auth._fcmDeregistrationOf`). A logout
  deregisters it with the session being ended. The reset of the app state after
  either deletes the local token as well (`fcm_token_deletion_pending`), and the
  next `initMessaging` registers a new one for the account now in use.
- A message is dropped unless its `userId`, made into an account key with the
  platform of the account in use, is the key of that account
  (`NotificationMixin`). The platform of the login choice does not matter.
- A delete request for notifications is not sent once the account changed
  since the ids were chosen.

## TokenGuard

`TokenGuard` records which session (slot and platform) handed out each bearer
token. A request is cancelled when its token

- belongs to a session that has ended (logout, refused renewal),
- goes to a host that is neither the API nor the auth server of its platform,
- or goes into the HTTP cache of another slot than its own.

It runs in `AppHttpClientAdapter`, so every Dio request passes it, and before
the cache in the clients of `DioFactory`. `Auth` applies the same check to its
own refresh and revocation requests. A token the guard does not know, such as a
test's fixed header, passes.

## Lock order in Auth

Every path in `Auth` takes its locks in this order: the lock of
`ClientCertificates`, the end of `init` (`_initDone`, which `getHeaders` waits
for while presumed), `_m`, `_accountMutex`, `_loadMutex`, `_storeMutex`. A
holder never waits for an earlier one, nor for a cleanup or wipe step that
takes one. The refresh paths therefore start the cleanup and the record of the
account unawaited. The comment above the lock fields in `auth.dart` is
authoritative.

## Screens

- The account section of the settings lists the accounts with their platform
  and marks the one in use. A tap switches. A signed-out account offers
  "Sign in" and opens the sign-in form preset to its platform and user name.
  "Add account" is disabled at the limit. "Logout" ends the account in use.
- The sign-in form (`LoginForm`) is the login screen and, as
  `AddAccountPage`, the page that adds an account. It asks for the platform
  first. When adding, the platform lives in the form only, and the login
  choice in the settings stays.
- A session Keycloak ended is announced by a toast from `Home`
  (`Auth.sessionEnds`), also with another account taking over. While one takes
  over from a session Keycloak ended, `Auth.fallingBack` makes `Home` show the
  start spinner, for at most `Auth.loginTimeout`, and then the login screen.

Switch, logout and the fall back after a refused renewal:
`docs/favorites-and-account-switch.md`. Outage handling across platforms:
`docs/platform-outage.md`. The engine of the Android device controls:
`docs/device-commands.md`.
