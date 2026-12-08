# Testing

How the test suite is organised, which tests need something beyond a plain
`flutter test`, and the hooks in `lib/` that let a test replace the network,
the auth headers and the time zone.

## Scope

Covers the files under `test/`, `dart_test.yaml`, `tool/test-isar.sh` and the
test hooks listed below. Not about the release pipeline or the checks it runs
besides the tests; that is `docs/releases-and-versioning.md`.

Goldens are compared pixel by pixel and are only generated and checked on
Linux x64. A golden produced on another operating system renders text
differently and will not match; that case has not been set up.

## Running

| What | Command |
|---|---|
| Everything that runs on this host | `fvm flutter test` |
| Goldens only | `fvm flutter test --tags golden` |
| Regenerate goldens | `fvm flutter test --update-goldens --tags golden` |
| Isar-backed tests | `tool/test-isar.sh` |

CI runs `flutter test --run-skipped`, which includes the `isar` tag.

### Tags

- **`golden`** — screenshot tests, one file per screen family
  (`test/golden_*_test.dart`), images under `test/goldens/`. Never skipped.
  The sign-in and account screens are `golden_login_test.dart` (password form,
  platform choice, sign-in with a code: `login_*`) and `golden_accounts_test.dart`
  (account section, the section at the account limit, the add-account page for
  an account that signed out: `account_section*`, `add_account_*`). The account
  section is built from `accountRows` with accounts given in the test, so no
  `Auth` session is needed.
- **`isar`** — tests that open a real Isar database. `dart_test.yaml` skips
  them by default, because the Isar core binary needs glibc 2.38 and hosts with
  an older one cannot load it. `--run-skipped` in CI works only as long as this
  tag is the only thing that skips: a test marked `skip:` for another reason
  would run there too. Skip through a tag, not per test.

`tool/test-isar.sh` runs the `isar` tests in an Ubuntu 24.04 container. It
mounts the Flutter SDK from `.fvm/flutter_sdk`, the pub cache and the
repository at their host paths and runs as the host user, so `.dart_tool`
stays valid for the host afterwards. The first run needs network access for the
image and the binary; the binary is kept under `.dart_tool/isar/`, and CI caches
that directory.

Golden diffs of a failed run land in `test/failures/`, which is ignored.

## Harness

`test/test_helper.dart`:

- `setUpTestEnvironment()` — test binding plus a fake `path_provider` pointing
  at a temp directory, so Hive and Isar write real files.
- `openTestIsar(schemas)` — opens a fresh Isar instance and makes it the app's
  active database on the legacy slot (`AccountDb.useForTest`). Only for tests
  tagged `isar`. `initTestIsarCore()` loads the core binary alone, for a test
  that opens its databases through `AccountDb`.

`test/golden_helper.dart`:

- `setUpGoldenEnvironment()` — once per file: dotenv from the keys of
  `.env.example` (`.env` is not in the repository), Settings in a temp Hive
  with the account `test-account` (sensor tabs, dashboards and favorites are
  per account), mocked secure storage and toast channel, silenced
  `ErrorReporter`, Roboto and MaterialIcons loaded from the Flutter SDK, UTC
  as display time zone, and `OfflineLiveConnection` as `LiveConnection.factory`:
  a connection that never connects, so a screen that watches live values opens
  no MQTT connection whose timers outlive the test. `LiveValues.cloudBrokerUrl`
  answers null, so no cloud broker is routed to unless a test sets it.
  `pinTestServers()` points the API and auth server of every platform at
  `https://localhost`, which the tests treat as the platform; a test that
  clears the settings calls it again.
- `findShownText(text)` — finds a `Text` by what it says. A relative time set
  by `relativeTimeText` carries transparent reserved room in its plain text,
  which `find.text` would have to match as well.
- `pumpGolden(tester, widget, dark: ...)` — mounts the widget under the app's
  providers and themes on a 412×915 surface at device pixel ratio 1. It mounts
  each variant **fresh**: pumping light and then dark into the same tree would
  capture the theme cross-fade half done.
- `serveGoldenBackend(backend)` / `resetGoldenBackend()` — route all HTTP
  through a `FakeBackend` and fix the auth headers; reset in `tearDown`. The
  reset also clears a platform outage that a failing route recorded: a
  `connectionError` on a platform path marks the platform unreachable, after
  which its requests are refused until a probe succeeds.
- `warmUpMgwStorage(tester)` — opens the gateway storage once outside the fake
  test zone, before a screen that reaches it is pumped.
- `resetAppStateForGolden()` — clears what a test filled into `AppState`.

`test/fake_backend.dart` holds `FakeBackend`, a Dio `HttpClientAdapter`.
`serveJson(method, path, status, body)` registers a route; any route not
registered answers 404 and is recorded in `requests`, which also documents what
a screen fetches.

- `serveJson(..., headers:, notModifiedFor:)` adds answer headers such as an
  `ETag`; a request whose `If-None-Match` equals `notModifiedFor` gets `304`
  with an empty body. `typesHeaders[path]` does the same for a `types` route.
- `stopServing(method, path)` removes a route again, for a test that lets a
  second load fail after a first one succeeded.
- `holds["METHOD path"] = Completer()` delays the answer of a `serveJson` route
  until the completer finishes; `holdDevices` does the same for
  `serveDevicesPaged`. Both let a test act while a request is in flight, for
  example a second search or an upgrade tap during a reload.
- `failures["METHOD path"] = DioExceptionType.receiveTimeout` makes the route
  throw a `DioException` of that type instead of answering, for the code that
  decides on the type of a failure rather than on a status.
- `serveDevicesPaged(devices)` slices by offset/limit and honours `ids`,
  `device-type-ids` and `search` (substring of the name) like the real
  endpoint, with `X-Total-Count` set to the count before client-side hiding.

Light and dark captures of one screen stay in one `testWidgets`: Dio instances
are memoized for the process, and a memoized future created in an earlier test
may not resolve in a later one.

A second `testWidgets` in the same file whose screen makes requests may never
get its answers, for the same reason; the tests for the device filter, the
sensor picker, group and location editing and the sensor grid therefore sit in
files of their own, or run several cases inside one `testWidgets`.

Real I/O started from a gesture hangs as well: `tester.longPress` on a row that
writes a favourite to Hive starts the write inside the fake zone, and no later
`pump` or `runAsync` sees it complete. Take the resolved callback from the
widget and call it inside `runAsync` instead
(`test/device_list_item_interactions_test.dart`).

Chart tooltips show only while the pointer is down, so a tooltip golden holds
the gesture: `startGesture` on a data point, capture, then `up()`
(`golden_smart_service_charts_test.dart`, `golden_detail_chart_test.dart`).

Goldens run without a system inset and at text scale 1.0. Layout under a bottom
inset and at larger text sizes is covered by plain widget tests that set
`tester.view.viewPadding` or a `TextScaler` and assert no overflow
(`detail_page_scroll_test.dart`, `device_list_item_layout_test.dart`,
`detail_page_header_layout_test.dart`, `sensor_values_overflow_test.dart`).

The switch tile tests share `test/sensor_switch_fixture.dart` (`PlugBackend`,
which answers command batches like real plugs): `switch_tile_test.dart`,
`sensor_switch_tile_{device,group,connection,layout,readback}_test.dart`,
`sensor_picker_on_off_test.dart`, `detail_page_unknown_switch_test.dart` and
`golden_sensor_switch_tiles_test.dart`. A test whose last step toasts must pump
3 s at the end: the fluttertoast plugin leaves a 2 s timer pending.

## Test hooks in `lib/`

All are `@visibleForTesting` and never set by production code.

| Hook | Effect |
|---|---|
| `AppHttpClientAdapter.testOverride` (`lib/shared/http_client_adapter.dart`) | Answers every request of every Dio that carries an `AppHttpClientAdapter` (all built by `DioFactory` and the hand-built ones under Known gaps), including instances created before it was set, because it is checked on each fetch |
| `Auth.headersOverride` (`lib/services/auth.dart`) | Returned by `getHeaders()` instead of reading and refreshing the credentials |
| `useUtcForDisplayTime` (`lib/shared/display_time.dart`) | Makes `toDisplayTime()` return UTC instead of local time, so rendered times are the same on every host |
| `DeviceTypesService.listDio` / `listHeaders` (`lib/services/device_types.dart`) | The Dio and headers of the device-type list requests only |
| `DeviceMixin.fetchDeviceTypes` (`lib/mixins/device_mixin.dart`) | Replaces the device-type loader, for tests of the reload logic without HTTP; its `serveStale` argument is the stale-serving report of `docs/cache-freshness.md` |
| `DeviceMixin.fetchDeviceClasses` (`lib/mixins/device_mixin.dart`) | Replaces the device-class loader, with the same arguments as `fetchDeviceTypes` |
| `CacheHelper.afterDeviceChunkForTest` (`lib/services/cache_helper.dart`) | Called after each chunk the device refresh writes, so a test can change the account between two chunks; awaited, so it can run a whole wipe there |
| `CacheHelper.afterDevicePruneForTest` (`lib/services/cache_helper.dart`) | Called right after the device refresh prunes, before it marks the collection refreshed; awaited like the chunk hook |
| `Auth.cleanupForTest()` (`lib/services/auth.dart`) | Runs the logout cleanup without a signed-in session; no channel mock needed, a missing openidconnect plugin counts as nothing stored there |
| `Auth.serverAvailableOverride` / `onLogoutForTest()` (`lib/services/auth.dart`) | Replace the server check of the refresh, and run the logout without the revocation, as offline |
| `Auth.rememberAccountForTest(sub)` (`lib/services/auth.dart`) | Records a sign-in as every sign-in path does, giving the slot to the account and wiping it when the credentials name another account than the slot's entry, and waits for the retry of a pending account wipe that it starts |
| `Auth.beforeSwitchCommitForTest` (`lib/services/auth.dart`) | Awaited by a switch right before its last check and commit, so a test can hold a fall back there until its bound has passed and check that nothing commits after it (`auth_accounts_test.dart`) |
| `AccountPermissions.ask` / `parseAllowed` / `resetForTest()` (`lib/services/account_permissions.dart`) | Replace the `ladon/allowed` request with answers given in the test, parse an answer, and forget every answer, the running check and a replaced `ask`. A widget test sets a refusal with `noteRefused(GatedAction.deviceCommand, AccountEpoch.current)` (`account_permissions_test.dart`, `control_permission_test.dart`) |
| `Auth.deletionsForTest` / `fcmDeregistrationsForTest` (`lib/services/auth.dart`) | Complete once the slot deletions of logouts, and the FCM token deregistrations of switches, begun so far have ended; a `tearDown` or the assertion awaits them (`auth_accounts_test.dart`) |
| `Auth.fallingBackForTest` / `fallbacksForTest` (`lib/services/auth.dart`) | Make `Auth.fallingBack` read true for a widget test of `Home`'s start spinner, and complete once the fall backs after refused renewals begun so far have ended |
| `Auth.sessionEnds` (`lib/services/auth.dart`) | The stream of sessions Keycloak ended; a test listens to it to see the `SessionEnd` that follows a refused renewal (`auth_accounts_test.dart`), and `Home` shows each as a toast (`home_session_end_toast_test.dart`) |
| `AccountDb.useForTest(db, slot:)` / `closeAllForTest()` / `skipDatabasesForTest` / `quiesce` / `quiesceBound` (`lib/shared/isar.dart`) | Make an opened Isar the active database of a slot without opening or signalling anything (what `openTestIsar` does), close every database the class opened, let a switch run without the Isar core (`prepare` opens nothing, `activate` leaves no database active and only signals), and replace the wait for running refreshes and its bound before a database is closed |
| `AccountSlots.random` (`lib/services/account_registry.dart`) | The generator of new slot names, to make a test's slots predictable |
| `Auth.httpClient` / `storageKeys` (`lib/services/auth.dart`) | Makes the client of each request to the auth server, and names the secure-storage entries. `test/fake_auth_server.dart` answers discovery, token and revocation requests through a `MockClient` and holds or fails them on demand; `SecureStore` and `LegacyIdentityStore` stand in for the secure storage and the openidconnect package's storage channel, with failing reads and writes; `SecureStore.readsNil` answers every read with nothing, as iOS before the first unlock |
| `Auth.deviceSecond` (`lib/services/auth.dart`) | What one second of a device authorization lasts: the code's lifetime, the poll interval and the `slow_down` step. `FakeAuthServer` answers the device authorization (`onDevice`, `offersDeviceLogin`) and the polls in turn from `codePolls`, and records when each request arrived (`polls`, `arrivals`) |
| `Auth.clientSetupTimeout` / `tokenRefreshTimeout` / `loginTimeout` / `logoutTimeout` / `monotonicNow` / `resetForTest()` (`lib/services/auth.dart`) | Shorten the bounds of discovery, refresh, login and logout, step the clock of the 30 s discovery retry, and forget the session in memory and a failed discovery without a logout, as a new start; `Settings.getSignedOut()` stays, as across a real start, so a file whose tests log out resets it between tests |
| `ApiAvailableService.probeOverride` / `recheckInterval` / `setUnreachableForTest` / `resetForTest()` / `rechecking` (`lib/services/api_available.dart`) | Replace the reachability probe, shorten its interval, set the outage state without the recheck timer, clear it, and tell whether the timer runs |
| `CacheHelper.beforeAccountWipeForTest` / `afterAccountKeyForTest` (`lib/services/cache_helper.dart`) | Called before the cache clear of an account wipe, where throwing fails that part, and right after a switch wrote the new key |
| `AppInitializer.openCache(open)` (`lib/app_initializer.dart`) | Opens Isar through `open` and retries a pending account wipe, as the start does |
| `AppInitializer.checkSecureStorage()` / `secureStorageFile` / `secureStorageTimeout` (`lib/app_initializer.dart`) | Runs the start's check of the Android secure storage, which deletes the file `secureStorageFile` names when the plugin cannot reset it, and shortens how long the start waits for it and the bound of its reset (`secure_storage_check_test.dart`, `secure_storage_timeout_test.dart`) |
| `Auth.storageReadTimeout` (`lib/services/auth.dart`) | Shortens the bound of each read of the stored credentials |
| `SecureStorageHealth.unreadable` / `unknown` / `resetForTest()` (`lib/shared/secure_storage.dart`) | Marks the secure storage file unreadable, or its state unknown, for the stores, as the check does, and forgets the state and the running check (`secure_storage_unreadable_test.dart`) |
| `NotificationMixin.releaseTopicsSupported` (`lib/mixins/notification_mixin.dart`) | Whether the release topics are synced; Android only by default, so a test sets it to drive them |
| `NotificationMixin.fcmTokenDeletionTimeout` / `fcmTokenDeletionsForTest` (`lib/mixins/notification_mixin.dart`) | How long a token request waits for the token deletions, and the chain of those deletions, which a `tearDown` awaits so none runs into the next test |
| `NotificationMixin.messagingOverride` (`lib/mixins/notification_mixin.dart`) | Replaces `FirebaseMessaging.instance`, which throws without a Firebase app; a `Fake implements FirebaseMessaging` answers `requestPermission` through `noSuchMethod` (`account_change_memory_test.dart`) |
| `DeviceMixin.readCachedDeviceIndex` (`lib/mixins/device_mixin.dart`) | Replaces the Isar read that seeds the device index (type and inactive flag per device, and whether a full refresh filled the cache), so the counters can be tested without the Isar container |
| `DeviceMixin.deviceTypesAreAll` (`lib/mixins/device_mixin.dart`) | Replaces the read of `DeviceTypesService.userListIsAllTypes`, so the fallback to the platform's type list can be tested without its backend |
| `MgwReachability.probeOverride` (`lib/services/mgw/reachability.dart`) | Replaces the network probe behind `check`/`statusOf`, given the stored entry; the cache, the `forget()` epochs, the sequence guard and the `revision` signal still run |
| `MgwStorage.restartForTest()` (`lib/services/mgw/storage.dart`) | Forgets that the shared gateway secrets were moved to the pairings, so the next credential read runs that migration again, as a new start would |
| `MgwStorage.beforeListWriteForTest` (`lib/services/mgw/storage.dart`) | Called before each write of the gateway list; throwing from it fails the write, for the cleanup after a pairing that could not be stored |
| `MgwDiscoveryService.discoverOverride` (`lib/services/mgw/discovery.dart`) | Replaces the mDNS scan; receives the `onUpdate` callback, so a test can report gateways while the scan runs |
| `LoginForm.afterLogin` (`lib/widgets/login/login_form.dart`) | What follows every sign-in the form started (favorites migration, background cache refresh); replaced by a counter in `login_form_test.dart`, which answers `Auth` with a fake that records `login`, `loginWithCode` and `selectPlatform` |
| `AccountController(...)` arguments (`lib/widgets/settings/sections/account_section.dart`) | The account list, `canAdd`, `switchTo` and `logoutActive` the account rows call, so `account_section_test.dart` answers each `AccountSwitch` outcome and a failing logout without an `Auth` session |
| `ErrorReporter.present` / `clock` / `resetForTest()` (`lib/shared/error_reporter.dart`) | Silence or capture toasts; move time past the window in which a repeated toast is suppressed |
| `loadPinnedDevices` (`lib/widgets/tabs/sensors/sensor_values.dart`) | Replaces the sensors page's fetch of pinned devices, so a test can mark them `fromCache` |
| `SwitchCommands.resetForTest()` (`lib/widgets/tabs/sensors/switch_commands.dart`) | Clears the static in-flight guard and the stored read-backs of the switch tiles |
| `stateTimeClock` (`lib/widgets/tabs/shared/state_time.dart`) | Fixes the "now" of the last-message captions and of the detail page's "Last message" line |
| `sparklineClock` (`lib/widgets/tabs/sensors/sensor_sparkline.dart`) | Fixes `loadSparklineValues`' "now", so a fixture's history points land inside its 2h window on every run |
| `LiveConnection.factory` (`lib/live/mqtt_connection.dart`) | Makes the MQTT connections; `test/live_values_test.dart` has a fake that records subscriptions, delivers messages and emits connection states |
| `LiveValues(...)` constructor arguments / `outagesForTest` (`lib/live/live_values.dart`) | A separate instance with its own clock, certificate, TLS context, gateway login, client id, cloud endpoint, protocol and device loaders; and the outage list set directly, for the banner |
| `ClientCertificates.clock` / `dio` / `headers` / `apiUrl` / `device` / `replacedForHostname` (`lib/live/client_certificate.dart`) | Move the time past half of a validity, answer the CA through a `FakeBackend`, fix manufacturer and model, and forget the once-per-run hostname replacement |

Rendered times go through `toDisplayTime()`. A new widget that shows a local
time and calls `.toLocal()` directly produces goldens that differ between a
developer machine and CI.

## Known gaps

- Five places build their own `Dio` instead of using `DioFactory`:
  `lib/services/app_update.dart` and, under `lib/services/mgw/`,
  `advertisements.dart`, `auth.dart`, `reachability.dart` and `restricted.dart`.
  They carry `AppHttpClientAdapter.plain()`, so `testOverride` reaches them,
  but they get neither DioFactory's interceptor set nor its memoization. The
  four MGW clients are driven through the seam (`http_client_adapter_seam_test`,
  `mgw_session_retry_test`, `mgw_session_storage_failure_test`,
  `mgw_pairings_test`); for
  `app_update.dart` nothing fails if the adapter line goes missing. The update
  check itself still cannot be driven on the test host, because it returns
  before its request on any platform but Android.
- Text painted directly on a canvas without a font family renders as boxes,
  because the test binding's default font is not Roboto. Affects the value
  labels in `smart_service_pv_flow`; the golden still checks layout and colours.
- The shell golden (`device_tabs_shell`) shows an empty-lists state, and the
  `stacked_bar_chart` and `pie_chart` fixtures are two points one hour apart;
  they check the frame, not the content.
