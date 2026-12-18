/*
 * Copyright 2022 InfAI (CC SES)
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 *  Unless required by applicable law or agreed to in writing, software
 *  distributed under the License is distributed on an "AS IS" BASIS,
 *  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 *  See the License for the specific language governing permissions and
 *  limitations under the License.
 */

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:isar_community/isar.dart';
import 'package:logger/logger.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/shared/secure_storage.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/exceptions/auth_exception.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/favorites_migration.dart';
import 'package:mobile_app/services/fcm_token.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mutex/mutex.dart';
import 'package:oauth2/oauth2.dart' as oauth2;
import 'package:mobile_app/services/cache_helper.dart';
import 'package:mobile_app/live/client_certificate.dart';
import 'package:mobile_app/live/live_values.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/shared/token_guard.dart';

/// Signs in with the password grant and keeps the sessions of up to
/// [maxSignedInAccounts] accounts, each on the slot of its account, until
/// Keycloak refuses its refresh token with `invalid_grant`. One of them is in
/// use at a time; the others are neither read nor refreshed until a switch
/// makes them the one in use.
class Auth extends ChangeNotifier with WidgetsBindingObserver {
  static final _instance = Auth._internal();

  /// Set only by golden/unit tests, to skip the auth server entirely.
  @visibleForTesting
  static Future<Map<String, String>> Function()? headersOverride;

  bool isInitialized = false;

  /// Set by [presumeSession] until [init] has read the credentials: the
  /// marks in [Settings] say a session is stored, so the tabs mount before
  /// the slow read of the secure storage. [getHeaders] waits for that read.
  bool presumed = false;

  /// Completes when [init] has read the credentials, also when it failed.
  Completer<void> _initDone = Completer<void>();

  factory Auth() => _instance;

  Auth._internal() {
    ApiAvailableService.platformUnreachable.addListener(_onReachabilityChanged);
  }

  /// Bounds the discovery a background refresh needs for credentials stored
  /// without their token endpoint.
  @visibleForTesting
  static Duration clientSetupTimeout = const Duration(seconds: 5);

  /// Bounds a token refresh.
  @visibleForTesting
  static Duration tokenRefreshTimeout = const Duration(seconds: 5);

  /// Bounds the discovery, the refresh and the password grant of a login the
  /// user started, in place of [clientSetupTimeout] and [tokenRefreshTimeout].
  @visibleForTesting
  static Duration loginTimeout = const Duration(seconds: 30);

  /// Bounds the discovery and token revocation of a logout.
  @visibleForTesting
  static Duration logoutTimeout = const Duration(seconds: 5);

  /// Bounds each read of the stored credentials: the Android plugin never
  /// answers a call that ran into a FileNotFoundException. Past it the read
  /// counts as failed, and a late answer is dropped.
  @visibleForTesting
  static Duration storageReadTimeout = const Duration(seconds: 5);

  /// After a failed discovery, the next one waits this long unless the user
  /// starts it.
  static const setupRetryInterval = Duration(seconds: 30);

  static final _stopwatch = Stopwatch()..start();
  static Duration _elapsed() => _stopwatch.elapsed;

  /// Monotonic time for [setupRetryInterval].
  @visibleForTesting
  static Duration Function() monotonicNow = _elapsed;

  /// Makes the client of each request to the auth server.
  @visibleForTesting
  static http.Client Function() httpClient = http.Client.new;

  /// How many accounts can be signed in at once.
  static const maxSignedInAccounts = 5;

  /// The toast text of a login Keycloak refused for its credentials.
  static const invalidCredentials = "Invalid user credentials";

  /// The message of a login past [maxSignedInAccounts].
  static const tooManyAccounts =
      "At most $maxSignedInAccounts accounts can be signed in at once";

  /// The messages a sign-in with a code ends with.
  static const codeLoginDeclined = "Sign-in was declined";
  static const codeExpired = "The code has expired";
  static const codeLoginDisabled =
      "Sign-in with a code is not enabled on the server";
  static const codeLoginUnavailable =
      "Sign-in with a code is not offered by the server";

  static const _offline = "Can't login, are you online?";
  static const _unexpectedAnswer = "Unexpected answer from the auth server";

  /// What one second of a device authorization lasts: its lifetime, its
  /// poll interval and the slow_down step.
  @visibleForTesting
  static Duration deviceSecond = const Duration(seconds: 1);

  /// Caps the lifetime and the poll interval a server gives, so that the
  /// conversion to a [Duration] cannot overflow.
  static const _maxDeviceSeconds = 86400;

  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
    aOptions: secureStorageAndroidOptions,
  );

  /// Set once the identity of the openidconnect package is moved or known to
  /// be absent; it is never read again after.
  static const _legacyMigratedKey = 'auth_legacy_migrated';

  /// No longer written, and deleted with the previous identity.
  static const encKeyName = 'openid_encryption_key';

  /// The storage keys of the credentials of the legacy slot and of the
  /// migration mark.
  @visibleForTesting
  static final storageKeys = (
    credentials: AccountSlots.credentialsKey(AccountSlots.legacy),
    legacyMigrated: _legacyMigratedKey
  );

  /// The secure-storage entry of the credentials of [slot].
  static String credentialsKeyOf(String slot) =>
      AccountSlots.credentialsKey(slot);

  /// The openidconnect package's storage, read directly: its own
  /// OpenIdIdentity.load clears the identity on any read error.
  static const _legacyStorage =
      MethodChannel('plugins.concerti.io/openidconnect_secure_storage');
  static const _legacyKeys = [
    'ACCESS_TOKEN',
    'ID_TOKEN',
    'REFRESH_TOKEN',
    'EXPIRES_ON',
    'TOKEN_TYPE',
    'STATE',
  ];

  static const _scopes = ['offline_access', 'openid', 'profile', 'email'];

  /// The platform chosen on the login screen, which a login takes unless it
  /// names another. Without a choice that of the account in use, as for
  /// credentials stored before the platform choice existed.
  static PlatformConfig get platform {
    try {
      return Settings.getLoginPlatform() ?? PlatformConfig.optimise;
    } catch (_) {
      return PlatformConfig.optimise;
    }
  }

  /// The platform of the session in use, or of the next login while none is
  /// signed in: the one the app's requests, the outage marks and the online
  /// check are about.
  static PlatformConfig get sessionPlatform {
    final auth = _instance;
    final session = auth._active;
    if (session != null && (auth.loggedIn || auth.presumed)) {
      return auth._platformOf(session);
    }
    return platform;
  }

  static final _logger = Logger(
    printer: SimplePrinter(),
  );

  // Lock order for every path here: the lock of ClientCertificates, then the
  // end of init (_initDone, which getHeaders waits for while presumed), _m,
  // _accountMutex, _loadMutex, _storeMutex. A holder never waits for an
  // earlier one, nor for a cleanup or wipe step that takes one, so init waits
  // for the rows of a wipe but not for its certificates.

  /// Serializes the refreshes of the session in use.
  final _m = Mutex();

  /// Serializes the reads of the stored credentials, and the migration.
  final _loadMutex = Mutex();

  /// Orders the writes of the credentials against their deletion.
  final _storeMutex = Mutex();

  /// Serializes the changes of the account in use: switches, the sign-ins
  /// that record or add an account, and logouts.
  final _accountMutex = Mutex();

  static DateTime? _lastOnlineCheck;
  static String? _checkedPlatform;
  static const Duration _checkCacheDuration = Duration(seconds: 30);
  static bool _checkCache = false;

  /// The sessions by slot, created when first asked for.
  final _sessions = <String, _Session>{};

  /// Set in the engine of the Android device controls: the account the app
  /// signalled, which its stale copy of the settings may not name. That
  /// engine writes no settings or marks, and of the secure storage only the
  /// refreshed credentials of this account.
  SlotSignal? _followed;

  /// Sign-ins running, which [loggingIn] reports besides [_m].
  int _logins = 0;

  /// Sign-ins with a code that start their session; see [codeSessionStarting].
  int _codeStarts = 0;

  final _sessionEnds = StreamController<SessionEnd>.broadcast();

  /// The fallback after a refused refresh while it is open.
  _Fallback? _fallback;

  /// The fallbacks begun so far, chained.
  Future<void> _fallbacks = Future.value();

  /// Shows [fallingBack] as set, for widget tests.
  @visibleForTesting
  bool fallingBackForTest = false;

  /// Whether Keycloak ended the session in use and another signed-in account
  /// is about to take over: nothing of the ended one is to be shown or
  /// loaded. At most [loginTimeout]; listeners are told when it ends.
  bool get fallingBack => fallingBackForTest || _fallbackOpen(_fallback);

  /// Fires when Keycloak ended the session in use, once another signed-in
  /// account is in use or the login screen shows. Not in the controls engine.
  Stream<SessionEnd> get sessionEnds => _sessionEnds.stream;

  /// Whether the session in use is signed in.
  bool loggedIn = false;

  /// Discovery results by discovery URL.
  final _discoveries = <String, _Discovery>{};
  final _runningDiscoveries = <String, _RunningDiscovery>{};
  final _discoveryFailedAt = <String, Duration>{};

  /// The cleanup of the last logout while it runs; a login waits for it.
  Future<void>? _cleaning;

  /// The retry of a pending account wipe while it runs, and its part up to
  /// the rows, which is all a start waits for.
  Future<void>? _wipeRetry;
  Future<void>? _wipeRows;

  /// The deletions of the data of accounts that logged out, chained.
  Future<void> _deletions = Future.value();

  /// The FCM token deregistrations of the sessions left by a switch.
  Future<void> _fcmDeregistrations = Future.value();

  /// The sign-in with a code while it runs; one at a time.
  _CodeLogin? _codeLogin;

  bool _observingLifecycle = false;

  /// The session of the account in use: of the slot [Settings] names, so it
  /// changes with the account key in the same write. Null without one.
  _Session? get _active {
    final slot = _followed?.slot ?? _slotInUse();
    return slot == null ? null : _sessionOf(slot);
  }

  static String? _slotInUse() {
    try {
      return Settings.activeSlot();
    } catch (_) {
      return AccountSlots.legacy;
    }
  }

  _Session _sessionOf(String slot) =>
      _sessions.putIfAbsent(slot, () => _Session(slot));

  /// The account key whose registry entry holds [session]'s slot; in the
  /// controls engine the one signalled for it.
  String? _keyOf(_Session session) {
    final followed = _followed;
    if (followed != null && followed.slot == session.slot) {
      return followed.account;
    }
    return AccountRegistry.keyOfSlot(session.slot);
  }

  /// From the registry entry of [session]'s slot, in the controls engine from
  /// the signal; without one from the host its credentials were issued by,
  /// else the login platform.
  PlatformConfig _platformOf(_Session session) {
    final followed = _followed;
    if (followed != null && followed.slot == session.slot) {
      final signalled = followed.platform;
      if (signalled != null) return signalled;
    }
    final key = _keyOf(session);
    if (key != null) {
      return AccountRegistry.entries[key]?.platform ??
          PlatformConfig.ofAccountKey(key);
    }
    return _platformOfCredentials(session.credentials) ?? platform;
  }

  static PlatformConfig? _platformOfCredentials(oauth2.Credentials? credentials) {
    final issuedAt = _issuedAt(credentials);
    final host = issuedAt?.host.toLowerCase();
    if (host == null) return null;
    for (final candidate in PlatformConfig.all) {
      String? url;
      try {
        url = Settings.getKeycloakUrl(candidate);
      } catch (_) {
        url = candidate.keycloakUrl;
      }
      if (Uri.tryParse(url ?? '')?.host.toLowerCase() == host) return candidate;
    }
    // Issued before the platform's auth server moved.
    for (final candidate in PlatformConfig.all) {
      if (TokenGuard.authServerOf(candidate, issuedAt) != null) return candidate;
    }
    return null;
  }

  /// Where [credentials] were issued: their token endpoint, else the issuer
  /// their tokens name, which credentials moved from before have alone.
  static Uri? _issuedAt(oauth2.Credentials? credentials) {
    if (credentials == null) return null;
    final endpoint = credentials.tokenEndpoint;
    if (endpoint != null) return endpoint;
    final issuer = _claimsOf(credentials)['iss'];
    return issuer is String ? Uri.tryParse(issuer) : null;
  }

  /// The auth server of [platform] that issued [credentials], else the
  /// configured one. Keycloak refreshes and revokes a token only at the
  /// address it was issued at.
  static String? _authServerOf(
      PlatformConfig platform, oauth2.Credentials? credentials) {
    final issuer = TokenGuard.authServerOf(platform, _issuedAt(credentials));
    return issuer ?? Settings.getKeycloakUrl(platform);
  }

  static bool _isSessionPlatform(PlatformConfig platform) =>
      platform.id == sessionPlatform.id;

  /// The discovery URL of the platform in use, from the current settings: the
  /// auth server can be changed at runtime.
  String get discoveryUrl => _discoveryUrlOf(sessionPlatform);

  /// At [authServer], by default the configured one.
  static String _discoveryUrlOf(PlatformConfig platform, [String? authServer]) =>
      "${authServer ?? Settings.getKeycloakUrl(platform) ?? 'https://localhost'}/auth/realms/${platform.realm}/.well-known/openid-configuration";

  /// Stores [platform] for the next login and forgets what was discovered of
  /// the previous auth server. Only while signed out: a session stays with the
  /// platform that issued it. The settings read the new values at once.
  Future<void> selectPlatform(PlatformConfig platform) {
    if (loggedIn) {
      throw StateError("The platform can only be changed while signed out");
    }
    final before = sessionPlatform;
    final stored = Settings.setLoginPlatform(platform);
    if (before.id != platform.id) ApiAvailableService().platformChanged();
    _discoveries.clear();
    _runningDiscoveries.clear();
    _discoveryFailedAt.clear();
    _lastOnlineCheck = null;
    _checkCache = false;
    notifyListeners();
    return stored;
  }

  void _onReachabilityChanged() {
    if (!ApiAvailableService.isPlatformUnreachable) {
      // Discover and check again right away rather than sending a stored
      // token that may have expired meanwhile.
      _discoveryFailedAt.clear();
      _lastOnlineCheck = null;
    }
    notifyListeners();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A start in the background on a locked iPhone may not have read the
    // credentials yet.
    if (state == AppLifecycleState.resumed && (_active?.readFailed ?? false)) {
      unawaited(_loadActive());
    }
  }

  /// Completes once a [presumed] session is confirmed or refused; at once
  /// when none is presumed.
  Future<void> get presumptionSettled =>
      presumed ? _initDone.future : Future<void>.value();

  /// Sets [presumed] when [Settings] records stored credentials of a known
  /// account and no logout since. Only before [init] is done: from then on
  /// [loggedIn] holds what the storage answered. Never throws.
  void presumeSession() {
    if (isInitialized || loggedIn) return;
    try {
      if (!Settings.getCredentialsStored() ||
          Settings.getSignedOut() ||
          Settings.getAccount() == null) {
        return;
      }
    } catch (_) {
      return;
    }
    presumed = true;
    notifyListeners();
  }

  /// Reads the stored credentials of the account in use; no request to the
  /// auth server. An account in use that logged out or was signed out while
  /// others are signed in gives way to the most recently used of those
  /// first. Ends [presumed] also when the read throws, as [getHeaders] waits
  /// for it. Then deletes the data of accounts whose logout could not finish
  /// it.
  Future<void> init() async {
    if (!_observingLifecycle) {
      _observingLifecycle = true;
      WidgetsBinding.instance.addObserver(this);
    }
    try {
      // Not in the controls engine, whose settings may be stale.
      if (_followed == null) await _leaveSignedOutAccount();
      await _loadActive();
    } finally {
      presumed = false;
      isInitialized = true;
      if (!_initDone.isCompleted) _initDone.complete();
      notifyListeners();
    }
    if (_followed == null) unawaited(_deletePendingSlots());
  }

  /// For the engine of the Android device controls: makes the account of
  /// [signal], the one the app uses, the one in use here, whatever that
  /// engine's stale copy of the settings names, with the platform and servers
  /// the signal names, and reads its credentials. A signal is taken as signed
  /// in; nothing is written but the credentials a refresh returns.
  Future<void> follow(SlotSignal signal) async {
    final previous = _followed;
    _followed = signal;
    Settings.followSignal(signal);
    final session = _sessionOf(signal.slot);
    if (previous?.slot != signal.slot || previous?.account != signal.account) {
      loggedIn = false;
    }
    if (signal.account == null || signal.platform == null) {
      loggedIn = false;
      return;
    }
    // Read again when this engine ended it or found nothing: the app may have
    // stored new credentials since.
    if (session.credentials == null) {
      session.loaded = false;
      session.signedOut = false;
    }
    await _ensureLoaded(session);
    if (identical(session, _active)) loggedIn = session.credentials != null;
  }

  /// Reads the stored credentials of [of], by default of the session in use.
  /// Records nothing and signs nothing in; see [_loadActive].
  Future<void> _ensureLoaded([_Session? of]) async {
    final session = of ?? _active;
    if (session == null || _settled(session)) return;
    await _loadMutex.protect(() async {
      if (_settled(session)) return;
      final changes = session.changes;
      final credentials = await _readCredentials(session, changes);
      session.readFailed = !session.loaded;
      if (credentials == null || session.changes != changes) return;
      session.credentials = credentials;
    });
  }

  /// Reads the credentials of the session in use and, once read, records its
  /// account and signs it in. The record takes [_accountMutex] only after
  /// [_loadMutex] is released. [awaitWipe] false does not wait for the rows
  /// of a slot that changes hands to be wiped, for a caller the wipe may
  /// wait on.
  Future<void> _loadActive({bool awaitWipe = true}) async {
    final session = _active;
    if (session == null) return;
    await _ensureLoaded(session);
    final credentials = session.credentials;
    if (credentials == null || loggedIn) return;
    final changes = session.changes;
    final rekeyed = await _rememberAccount(session, _subjectOf(credentials),
        username: _usernameOf(credentials));
    if (rekeyed && awaitWipe) await _wipeRows;
    if (session.changes != changes ||
        !identical(session, _active) ||
        session.credentials == null ||
        loggedIn) {
      return;
    }
    loggedIn = true;
    // The session is there; a sign-in with a code would only be dropped.
    cancelCodeLogin();
    notifyListeners();
  }

  /// At the start: when the account in use is marked signed out, as after a
  /// logout or a refused refresh that the app did not outlive, the most
  /// recently used signed-in account takes over; none left completes the
  /// logout. The account of an unfinished logout is forgotten.
  Future<void> _leaveSignedOutAccount() async {
    final String key;
    final bool loggingOut;
    try {
      final account = Settings.getAccount();
      if (account == null) return;
      final entry = AccountRegistry.entryOf(account);
      if (entry == null) {
        // A logout drops the entry before its fallback; the key stays in use
        // until that commits.
        if (!Settings.getSlotsToDelete().containsValue(account)) return;
        loggingOut = true;
      } else {
        if (!_signedOutMarked(entry.slot)) return;
        loggingOut = Settings.getSlotsToDelete().containsKey(entry.slot);
      }
      key = account;
    } catch (_) {
      return;
    }
    await _accountMutex.protect(() async {
      if (Settings.getAccount() != key) return;
      // Without a refresh: the start does not wait for the auth server.
      if (await _fallBackLocked(key, refreshFirst: false) != null) {
        if (loggingOut) {
          await _loggedAsync(
              "Could not forget the account", () => Settings.forgetAccount(key));
        }
        return;
      }
      if (!loggingOut) return;
      // The logout of the last account, cut short: none is in use.
      AccountEpoch.advance();
      final forgotten = Settings.forgetAccount(key);
      final signalled = AccountDb.deactivate();
      loggedIn = false;
      await _loggedAsync("Could not forget the account", () => forgotten);
      await signalled;
    });
  }

  static bool _settled(_Session session) =>
      session.loaded || session.signedOut || session.credentials != null;

  /// The stored credentials of [session]'s slot, or for the legacy slot the
  /// openidconnect package's identity moved over when there are none. Sets
  /// [_Session.loaded] once the storage answered.
  Future<oauth2.Credentials?> _readCredentials(_Session session, int changes) async {
    final slot = session.slot;
    // The controls engine takes the signal as signed in: its marks are stale.
    final following = _followed != null;
    if (!following && _signedOutMarked(slot)) {
      // Neither stored nor previous credentials sign in after a logout whose
      // deletion failed or did not take; it is tried again instead.
      session.loaded = true;
      unawaited(_deleteStored(session, changes));
      return null;
    }
    final legacy = slot == AccountSlots.legacy;
    String? stored;
    String? migrated;
    try {
      stored = await _storage
          .read(key: credentialsKeyOf(slot))
          .timeout(storageReadTimeout);
      if (stored == null && !following && _credentialsMarked(slot)) {
        // The iOS Keychain answers nothing instead of failing before the
        // first unlock; read as a failed read.
        _logger.w("Stored credentials not readable yet");
        return null;
      }
      if (stored == null && legacy && !following) {
        migrated = await _storage
            .read(key: _legacyMigratedKey)
            .timeout(storageReadTimeout);
      }
    } catch (e) {
      _logger.w("Could not read the stored credentials: ${e.runtimeType}");
      return null;
    }
    session.loaded = stored != null || migrated != null || !legacy;
    if (stored != null) {
      if (!following && !_credentialsMarked(slot)) {
        unawaited(_storeMutex.protect(() async {
          if (session.changes == changes) await _markStored(slot, true);
        }));
      }
      return _parse(stored);
    }
    // Only the legacy slot can have an identity from before, and only the
    // app moves it.
    if (following || migrated != null || !legacy) return null;
    return _migrateLegacy(session, changes);
  }

  static oauth2.Credentials? _parse(String json) {
    try {
      return oauth2.Credentials.fromJson(json);
    } on FormatException {
      // Its message holds the tokens.
      _logger.w("Stored credentials are not readable");
      return null;
    }
  }

  Future<oauth2.Credentials?> _migrateLegacy(_Session session, int changes) async {
    final values = <String, String?>{};
    try {
      await _legacyStorage.invokeMethod<void>('initialize');
      for (final key in const ['ACCESS_TOKEN', 'ID_TOKEN', 'REFRESH_TOKEN', 'EXPIRES_ON']) {
        values[key] = await _legacyStorage.invokeMethod<String>('read', {'key': key});
      }
    } on MissingPluginException {
      // No plugin, so nothing it stored.
    } catch (e) {
      _logger.w("Could not read the previous identity: ${e.runtimeType}");
      return null;
    }
    session.loaded = true;
    final accessToken = values['ACCESS_TOKEN'];
    final idToken = values['ID_TOKEN'];
    if (accessToken == null || idToken == null) {
      unawaited(_retireLegacy());
      return null;
    }
    // Without its token endpoint unless a discovery of its issuer has run:
    // the first refresh discovers it, and the migration does not wait for the
    // network.
    oauth2.Credentials moved({Uri? tokenEndpoint}) => oauth2.Credentials(
          accessToken,
          refreshToken: values['REFRESH_TOKEN'],
          idToken: idToken,
          tokenEndpoint: tokenEndpoint,
          expiration: DateTime.fromMillisecondsSinceEpoch(
              int.tryParse(values['EXPIRES_ON'] ?? '') ?? 0),
        );
    final platform = _platformOf(session);
    final credentials = moved(
        tokenEndpoint: _discoveries[
                _discoveryUrlOf(platform, _authServerOf(platform, moved()))]
            ?.tokenEndpoint);
    // The previous values go only once the new ones are stored; until then
    // the next start moves them again.
    if (await _store(session, credentials, changes)) {
      unawaited(_retireLegacy());
    }
    return credentials;
  }

  /// Marks the previous identity as moved, then deletes it. Best effort:
  /// once marked it is never read again.
  Future<void> _retireLegacy() async {
    try {
      await _storage.write(key: _legacyMigratedKey, value: '1');
    } catch (e) {
      _logger.w("Could not mark the previous identity as moved: ${e.runtimeType}");
    }
    try {
      await _legacyStorage.invokeMethod<void>('initialize');
      for (final key in _legacyKeys) {
        await _legacyStorage.invokeMethod<void>('delete', {'key': key});
      }
    } on MissingPluginException {
      // Nothing stored there.
    } catch (e) {
      _logger.w("Could not delete the previous identity: ${e.runtimeType}");
    }
    try {
      await _storage.delete(key: encKeyName);
    } catch (e) {
      _logger.w("Could not delete the previous encryption key: ${e.runtimeType}");
    }
  }

  /// Stores [credentials] in [session]'s slot unless the session changed
  /// since [changes]. In the controls engine only while the app still
  /// signals that slot and account, and without the marks, which are the
  /// app's.
  Future<bool> _store(
          _Session session, oauth2.Credentials credentials, int changes) =>
      _storeMutex.protect(() async {
        if (session.changes != changes) return false;
        final followed = _followed;
        if (followed != null && !await _stillSignalled(session, followed)) {
          return false;
        }
        try {
          await _storage.write(
              key: credentialsKeyOf(session.slot), value: credentials.toJson());
        } catch (e) {
          _logger.w("Could not store the credentials: ${e.runtimeType}");
          return false;
        }
        await _markStored(session.slot, true);
        return true;
      });

  /// Whether the app still signals [followed] for [session]: after a switch
  /// or logout it may have deleted that slot's credentials, which a write
  /// here would bring back.
  static Future<bool> _stillSignalled(
      _Session session, SlotSignal followed) async {
    try {
      final now = await ActiveSlotSignal.readSignal();
      return now != null &&
          now.slot == session.slot &&
          now.slot == followed.slot &&
          now.account == followed.account;
    } catch (_) {
      return false;
    }
  }

  /// Deletes the stored credentials of [session]'s slot, and for the legacy
  /// slot the previous ones, unless the session changed since [changes] when
  /// given. Returns whether the stored ones were deleted.
  Future<bool> _deleteStored(_Session session, [int? changes]) async {
    // The controls engine never deletes what the app stored.
    if (_followed != null) return false;
    var deleting = true;
    var deleted = false;
    await _storeMutex.protect(() async {
      if (changes != null && session.changes != changes) {
        deleting = false;
        return;
      }
      try {
        await _storage.delete(key: credentialsKeyOf(session.slot));
      } catch (e) {
        _logger.w("Could not delete the stored credentials: ${e.runtimeType}");
        return;
      }
      deleted = true;
      await _markStored(session.slot, false);
    });
    if (deleting && session.slot == AccountSlots.legacy) await _retireLegacy();
    return deleted;
  }

  /// Whether credentials were stored in [slot] and not deleted since, as
  /// recorded in [Settings]; false when that cannot be read.
  static bool _credentialsMarked(String slot) {
    try {
      return Settings.getCredentialsStored(slot: slot);
    } catch (_) {
      return false;
    }
  }

  /// [Settings.getSignedOut] of [slot]; false when that cannot be read.
  static bool _signedOutMarked(String slot) {
    try {
      return Settings.getSignedOut(slot: slot);
    } catch (_) {
      return false;
    }
  }

  static Future<void> _markSignedOut(String slot, bool signedOut) async {
    if (_instance._followed != null) return;
    try {
      await Settings.setSignedOut(signedOut, slot: slot);
    } catch (e) {
      _logger.w("Could not record whether the account signed out: ${e.runtimeType}");
    }
  }

  static Future<void> _markStored(String slot, bool stored) async {
    if (_instance._followed != null) return;
    try {
      await Settings.setCredentialsStored(stored, slot: slot);
    } catch (e) {
      _logger.w("Could not record whether credentials are stored: ${e.runtimeType}");
    }
  }

  /// The discovery document of [platform], fetched at most once at a time
  /// per URL. [retryNow] false leaves it alone within [setupRetryInterval] of
  /// a failed one. [bound] limits the wait, not the request.
  Future<_Discovery?> _discover(PlatformConfig platform,
      {required bool retryNow,
      required Duration bound,
      String? authServer}) async {
    final url = _discoveryUrlOf(platform, authServer);
    final known = _discoveries[url];
    if (known != null) return known;
    final failedAt = _discoveryFailedAt[url];
    if (!retryNow &&
        failedAt != null &&
        monotonicNow() - failedAt < setupRetryInterval) {
      return null;
    }
    final epoch = ApiAvailableService.reachabilityEpoch;
    // A request can hang for good, so only a recent one is joined.
    final running = _runningDiscoveries[url];
    final discovery = running != null &&
            monotonicNow() - running.startedAt < loginTimeout
        ? running
        : _startDiscovery(url);
    try {
      final result = await discovery.result.timeout(bound);
      _discoveryFailedAt.remove(url);
      // The auth server answered, so an outage mark may be stale; checked
      // before the session's first requests would be refused for it.
      if (ApiAvailableService.isPlatformUnreachable &&
          _isSessionPlatform(platform)) {
        await ApiAvailableService().recheckPlatform();
      }
      return result;
    } catch (e) {
      _logger.d("Discovery failed: ${_describe(e)}");
      _discoveryFailedAt[url] = monotonicNow();
      _noteUnanswered(platform, e, epoch);
      return null;
    }
  }

  _RunningDiscovery _startDiscovery(String url) {
    final running = _RunningDiscovery(_fetchDiscovery(url), url, monotonicNow());
    _runningDiscoveries[url] = running;
    unawaited(running.result
        .then<void>((d) => _discoveries[url] = d, onError: (Object _) {})
        .whenComplete(() {
      if (identical(_runningDiscoveries[url], running)) {
        _runningDiscoveries.remove(url);
      }
    }));
    return running;
  }

  static Future<_Discovery> _fetchDiscovery(String url) async {
    final client = httpClient();
    try {
      final response = await client.get(Uri.parse(url));
      if (response.statusCode != 200) {
        throw FormatException("Discovery answered ${response.statusCode}");
      }
      final document = jsonDecode(response.body);
      final token = document is Map ? document['token_endpoint'] : null;
      if (token is! String) throw const FormatException("No token endpoint");
      final revocation = (document as Map)['revocation_endpoint'];
      final device = document['device_authorization_endpoint'];
      return _Discovery(
          Uri.parse(token),
          revocation is String ? Uri.parse(revocation) : null,
          device is String ? _httpUri(device) : null);
    } finally {
      client.close();
    }
  }

  /// A slow or failing auth server alone is no outage; a transport error is,
  /// and a timeout or a broken connection once a probe fails as well. Only
  /// for the platform in use, which the outage marks are about.
  static void _noteUnanswered(PlatformConfig platform, Object e, int epoch) {
    if (!_isSessionPlatform(platform)) return;
    if (e is TimeoutException || e is HttpException) {
      unawaited(ApiAvailableService().confirmUnreachable(observedAt: epoch));
    } else if (e is IOException) {
      ApiAvailableService().markPlatformUnreachable(observedAt: epoch);
    } else if (e is http.ClientException) {
      unawaited(ApiAvailableService().confirmUnreachable(observedAt: epoch));
    }
  }

  /// Never the message: oauth2 puts the response body into its exceptions,
  /// and that can hold tokens.
  static String _describe(Object e) => e is oauth2.AuthorizationException
      ? "${e.runtimeType}(${e.error})"
      : "${e.runtimeType}";

  /// Whether [session]'s token can be sent; for the one in use [tokenValid].
  bool _valid(_Session session) {
    if (identical(session, _active)) return tokenValid;
    final credentials = session.credentials;
    return credentials != null && !credentials.isExpired;
  }

  /// Refreshes [from] of [session], bounded by [bound] or
  /// [tokenRefreshTimeout]. A refresh that runs into the bound goes on;
  /// [_settleRefresh] takes its result.
  Future<bool> _refreshBounded(
      _Session session, oauth2.Credentials from, Duration? bound) async {
    final refresh = _joinableRefresh(session, from) ??
        await _startRefresh(session, from, bound);
    if (refresh == null) return _valid(session);
    final limit = bound ?? tokenRefreshTimeout;
    var timedOut = false;
    await refresh.request
        .then((_) {}, onError: (Object _) {})
        .timeout(limit, onTimeout: () {
      timedOut = true;
    });
    if (timedOut) {
      if (_isSessionPlatform(_platformOf(session))) {
        unawaited(ApiAvailableService()
            .confirmUnreachable(observedAt: refresh.epoch));
      }
      return false;
    }
    await refresh.settled;
    return _valid(session);
  }

  Future<_Refresh?> _startRefresh(
      _Session session, oauth2.Credentials from, Duration? bound) async {
    final platform = _platformOf(session);
    var request = from;
    if (from.tokenEndpoint == null) {
      final discovery = await _discover(platform,
          retryNow: bound != null,
          bound: bound ?? clientSetupTimeout,
          authServer: _authServerOf(platform, from));
      if (discovery == null || !identical(session.credentials, from)) {
        return null;
      }
      final running = _joinableRefresh(session, from);
      if (running != null) return running;
      request = oauth2.Credentials(from.accessToken,
          refreshToken: from.refreshToken,
          idToken: from.idToken,
          tokenEndpoint: discovery.tokenEndpoint,
          scopes: from.scopes,
          expiration: from.expiration);
    }
    final refresh = _Refresh(session, from, session.changes,
        ApiAvailableService.reachabilityEpoch, monotonicNow(),
        _requestRefresh(platform, request));
    session.refreshing = refresh;
    refresh.settled = _settleRefresh(refresh);
    return refresh;
  }

  /// The running refresh of [from], unless it is older than [loginTimeout]:
  /// a request can hang for good, and then a new one goes out.
  _Refresh? _joinableRefresh(_Session session, oauth2.Credentials from) {
    final running = session.refreshing;
    return running != null &&
            identical(running.from, from) &&
            monotonicNow() - running.startedAt < loginTimeout
        ? running
        : null;
  }

  static Future<oauth2.Credentials> _requestRefresh(
      PlatformConfig platform, oauth2.Credentials credentials) async {
    final endpoint = credentials.tokenEndpoint;
    if (endpoint == null || !TokenGuard.allowsAuthCall(platform, endpoint)) {
      throw const _ForeignEndpoint();
    }
    final client = httpClient();
    try {
      return await credentials.refresh(
          identifier: platform.clientId,
          newScopes: _scopes,
          basicAuth: false,
          httpClient: client);
    } finally {
      client.close();
    }
  }

  /// Applies the outcome of [refresh] to its session once it ends, also late
  /// and also after a switch made another session the one in use: a rotated
  /// refresh token must not get lost. Dropped when a login or logout of that
  /// session came between or another refresh replaced its credentials. Only
  /// `invalid_grant` ends the session, and only that one; any other failure
  /// keeps it. A refresh replaced by a newer one of the same credentials
  /// neither overrides a result of that one nor logs out while it runs.
  Future<void> _settleRefresh(_Refresh refresh) async {
    final session = refresh.session;
    oauth2.Credentials? refreshed;
    Object? error;
    try {
      refreshed = await refresh.request;
    } catch (e) {
      error = e;
    }
    if (identical(session.refreshing, refresh)) session.refreshing = null;
    if (session.changes != refresh.sessions ||
        !identical(session.credentials, refresh.from)) {
      _logger.d("Dropped a refresh that ended after its session");
      return;
    }
    if (refreshed != null) {
      // Kept also when its caller gave up: the server may have rotated the
      // refresh token, which leaves the previous one invalid.
      session.credentials = refreshed;
      await _store(session, refreshed, refresh.sessions);
      if (session.changes != refresh.sessions) return;
      notifyListeners();
      // Not awaited, nor is the cleanup below: both take the lock of
      // ClientCertificates, and the cleanup's fallback [_accountMutex], whose
      // holders may be waiting on this refresh.
      if (identical(session, _active)) {
        unawaited(_rememberAccountOf(session, refreshed, refresh.sessions));
      }
      return;
    }
    _logger.w("Token refresh failed: ${_describe(error!)}");
    if (error is oauth2.AuthorizationException && error.error == 'invalid_grant') {
      // A newer request sent the same refresh token; its outcome decides.
      final newer = session.refreshing;
      if (newer != null && identical(newer.from, refresh.from)) return;
      if (identical(session, _active)) {
        unawaited(_cleanup());
      } else {
        unawaited(_signOutInBackground(session));
      }
    } else {
      _noteUnanswered(_platformOf(session), error, refresh.epoch);
    }
  }

  /// Ends [session], which is not the one in use, after Keycloak refused its
  /// refresh: it stays known as signed out with its data, so it can sign in
  /// again; the others go on.
  Future<void> _signOutInBackground(_Session session) async {
    _endSessionOf(session);
    notifyListeners();
    if (_followed != null) {
      _forgetInEngine(session);
      return;
    }
    await _markSignedOut(session.slot, true);
    await _deleteStored(session);
    final key = _keyOf(session);
    if (key != null) {
      await _loggedAsync("Could not delete the live client certificate",
          () => ClientCertificates.forget(key));
    }
  }

  /// The password grant on [platform], bounded by [loginTimeout]. A grant that
  /// answers after it starts no session.
  Future<oauth2.Credentials> _grantBounded(PlatformConfig platform,
      Uri tokenEndpoint, String user, String pw) async {
    final pending = _requestGrant(platform, tokenEndpoint, user, pw);
    try {
      return await pending.timeout(loginTimeout);
    } on TimeoutException {
      unawaited(pending.then((_) {},
          onError: (Object e) => _logger.d("Late login failed: ${_describe(e)}")));
      throw AuthException("Can't login, are you online?");
    } on oauth2.AuthorizationException catch (e) {
      _logger.w("Login refused: ${_describe(e)}");
      if (e.error == 'invalid_grant' &&
          (e.description?.contains(invalidCredentials) ?? false)) {
        throw AuthException(invalidCredentials);
      }
      throw AuthException(e.description ?? e.error);
    } on IOException {
      throw AuthException("Can't login, are you online?");
    } on http.ClientException {
      throw AuthException("Can't login, are you online?");
    } on FormatException {
      // Its message holds the response body.
      throw AuthException("Unexpected answer from the auth server");
    }
  }

  static Future<oauth2.Credentials> _requestGrant(PlatformConfig platform,
      Uri tokenEndpoint, String user, String pw) async {
    final client = httpClient();
    try {
      final granted = await oauth2.resourceOwnerPasswordGrant(
          tokenEndpoint, user, pw,
          identifier: platform.clientId,
          scopes: _scopes,
          // A public client: client_id in the body, no secret. The default
          // basic auth would require one.
          basicAuth: false,
          httpClient: client);
      return granted.credentials;
    } finally {
      client.close();
    }
  }

  /// The claims of the ID token, or of the access token without one. Not
  /// verified: they only name the account.
  static Map<String, dynamic> _claimsOf(oauth2.Credentials credentials) {
    final claims = _decodeClaims(credentials.idToken);
    return claims.isNotEmpty ? claims : _decodeClaims(credentials.accessToken);
  }

  static Map<String, dynamic> _decodeClaims(String? jwt) {
    final parts = jwt?.split('.');
    if (parts == null || parts.length != 3) return const {};
    try {
      final payload =
          jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))));
      return payload is Map<String, dynamic> ? payload : const {};
    } catch (_) {
      return const {};
    }
  }

  static String? _subjectOf(oauth2.Credentials credentials) {
    final sub = _claimsOf(credentials)['sub']?.toString();
    return sub == null || sub.isEmpty ? null : sub;
  }

  // Records the account whose credentials [session], the one in use, holds,
  // before loggedIn flips: the tabs mount on that flag and read the
  // per-account favorites right away. True when the slot changed hands; its
  // wipe is then [_wipeRetry].
  //
  // Credentials on a slot that name another account than its entry are what
  // a kill left behind in a version from before slots; the slot goes to that
  // account and its data is wiped. A switch between signed-in accounts
  // never comes here.
  Future<bool> _rememberAccount(_Session session, String? sub,
      {String? username}) async {
    // The controls engine leaves the record to the app.
    if (sub == null || _followed != null) return false;
    var wipe = false;
    var rekeyed = false;
    try {
      await _accountMutex.protect(() async {
        if (!identical(session, _active)) return;
        final account = _platformOf(session).accountKey(sub);
        final holder = _keyOf(session);
        final previous = Settings.getAccount();
        if (holder == account ||
            (holder == null && (previous == null || previous == account))) {
          await Settings.setAccount(account,
              username: username, slot: session.slot);
          // The device controls take the account and platform from it.
          if (previous != account) await ActiveSlotSignal.write(session.slot);
          wipe = true;
          return;
        }
        // Under the outgoing account, which owns what these move; neither
        // failing may keep the next account in the previous one's state.
        try {
          await FavoritesMigration.run();
        } catch (e, s) {
          ErrorReporter.log("Could not move the favorites off the cache", e, s);
        }
        try {
          await Settings.moveLegacyAccountSettings();
        } catch (e, s) {
          ErrorReporter.log("Could not move the unkeyed settings", e, s);
        }
        await CacheHelper.switchAccount(account,
            username: username, slot: session.slot, wipe: false);
        await ActiveSlotSignal.write(session.slot);
        wipe = true;
        rekeyed = true;
        _logger.d("Account changed, the previous account's cache is wiped");
      });
    } catch (e) {
      // Never let this escape: init() runs it on the path that decides whether
      // the app gets past the login spinner at all.
      _logger.w("Could not switch account cleanly: $e");
    }
    // Also a wipe a switch did not complete; the rows of this account it
    // drops too are refilled by the next refresh. Outside the lock and not
    // awaited here: the wipe takes the lock of ClientCertificates, whose
    // holder may be waiting on this sign-in.
    if (wipe) _startWipeRetry();
    return rekeyed;
  }

  void _startWipeRetry() {
    final rows = Completer<void>();
    _wipeRows = rows.future;
    _wipeRetry = _retryPendingWipe(rows);
  }

  static Future<void> _retryPendingWipe(Completer<void> rows) async {
    void rowsWiped() {
      if (!rows.isCompleted) rows.complete();
    }

    try {
      await CacheHelper.retryPendingAccountWipe(rowsWiped: rowsWiped);
    } catch (e, s) {
      ErrorReporter.log("Could not retry the account wipe", e, s);
    } finally {
      rowsWiped();
    }
  }

  /// [_rememberAccount] for refreshed credentials, unless the session
  /// changed since [changes].
  Future<void> _rememberAccountOf(
      _Session session, oauth2.Credentials credentials, int changes) async {
    if (session.changes != changes) return;
    await _rememberAccount(session, _subjectOf(credentials),
        username: _usernameOf(credentials));
  }

  /// Signs in on [platform], by default the one chosen on the login screen.
  /// While an account is signed in this adds one: that session stays in use
  /// until the new tokens arrive, then the new account becomes the one in use
  /// (an account already signed in gets the new credentials). Throws an
  /// [AuthException] with [tooManyAccounts] past [maxSignedInAccounts].
  ///
  /// Signed out, the stored session of the account in use ends the login
  /// when it is valid or can be refreshed, unless a switch came first: then
  /// the user entered here is signed in. Discovery and grant hold no lock.
  Future<void> login(String user, String pw, {PlatformConfig? platform}) async {
    cancelCodeLogin();
    final target = platform ?? Auth.platform;
    final adding = loggedIn;
    final epoch = AccountEpoch.current;
    _logins++;
    // loggingIn just became true; without this notify the login form stays
    // frozen with no feedback until the grant completes.
    notifyListeners();
    try {
      if (!adding) {
        await _loadActive(awaitWipe: false);
        if (epoch == AccountEpoch.current && tokenValid) {
          _logger.d("Old token still valid");
          return;
        }
      }
      // Before the refresh, which then finds the token endpoint of
      // credentials moved without it: the login waits for it only once.
      final discovery =
          await _discover(target, retryNow: true, bound: loginTimeout);
      if (discovery == null) {
        throw AuthException("Can't login, are you online?");
      }
      if (!adding &&
          epoch == AccountEpoch.current &&
          await _m.protect(() => __refresh(bound: loginTimeout)) &&
          epoch == AccountEpoch.current) {
        _logger.d("refreshed token");
        return;
      }
      final credentials =
          await _grantBounded(target, discovery.tokenEndpoint, user, pw);
      final sub = _subjectOf(credentials);
      if (sub == null) {
        _logger.w("Granted tokens name no account");
        throw AuthException("token null");
      }
      await _startSession(target, credentials, sub);
    } finally {
      _logins--;
      notifyListeners();
    }
  }

  /// Starts the session of [credentials] granted on [platform] to [sub], for
  /// every kind of login: records the account on its slot, or a new one, and
  /// stores the credentials there before it becomes the one in use.
  Future<void> _startSession(
      PlatformConfig platform, oauth2.Credentials credentials, String sub) async {
    // A cleanup still running, also of a refresh refused before, would clear
    // this session's state.
    await _awaitCleanup();
    final account = platform.accountKey(sub);
    final username = _usernameOf(credentials);
    await _accountMutex.protect(() async {
      final signedIn = signedInAccounts();
      if (!signedIn.contains(account) &&
          signedIn.length >= maxSignedInAccounts) {
        _logger.w("Login refused: $maxSignedInAccounts accounts signed in");
        unawaited(_revoke(platform, credentials).then((_) {},
            onError: (Object e) =>
                _logger.d("Revocation failed: ${_describe(e)}")));
        throw AuthException(tooManyAccounts);
      }
      _logger.i('Logged in');
      // Before the record, which can leave no slot in use while the account
      // key is not written yet, as at the first login.
      final inUse = _active;
      // Recorded before the credentials are stored, so none are stored that
      // no entry names.
      final slot = await Settings.registerAccount(account, username: username);
      final session = _sessionOf(slot);
      session.signedOut = false;
      session.loaded = true;
      session.readFailed = false;
      session.refreshing = null;
      final changes = ++session.changes;
      session.credentials = credentials;
      // Only once stored: until then the next start takes no credentials.
      if (await _store(session, credentials, changes) &&
          session.changes == changes) {
        await _markSignedOut(slot, false);
      }
      unawaited(_retireLegacy());
      if (identical(session, inUse)) {
        final previous = Settings.getAccount();
        await Settings.setAccount(account, username: username, slot: slot);
        // The device controls take the account and platform from it.
        if (previous != account) await ActiveSlotSignal.write(slot);
        _startWipeRetry();
        loggedIn = true;
        notifyListeners();
        return;
      }
      await _switchLocked(session, refreshFirst: false);
    });
  }

  /// Signs in on [platform] with a code the user enters on another device
  /// (RFC 8628), and adds the account as [login] does while one is signed in.
  /// [onCode] gets the code once the server issued it. True once signed in;
  /// false when cancelled, replaced by another sign-in, or, when it started
  /// signed out, when a session came first. Throws an [AuthException] with
  /// the message to show.
  ///
  /// Nothing of it holds [_m]: [getHeaders] stays free.
  Future<bool> loginWithCode(void Function(DeviceCode code) onCode,
      {PlatformConfig? platform}) async {
    _codeLogin?.cancel();
    final run = _CodeLogin();
    _codeLogin = run;
    final target = platform ?? Auth.platform;
    final adding = loggedIn;
    final epoch = AccountEpoch.current;
    try {
      final discovery =
          await _discover(target, retryNow: true, bound: loginTimeout);
      if (run.cancelled) return false;
      if (discovery == null) throw AuthException(_offline);
      final endpoint = discovery.deviceAuthorizationEndpoint;
      if (endpoint == null) throw AuthException(codeLoginUnavailable);
      final grant = await _requestDeviceCode(run, endpoint, target);
      onCode(grant.code);
      final credentials =
          await _pollDeviceCode(run, discovery.tokenEndpoint, grant, target);
      if (run.cancelled) return false;
      _logins++;
      _codeStarts++;
      // loggingIn is true: the spinner replaces Cancel, which could no longer
      // stop this session.
      notifyListeners();
      try {
        // A switch since the start is no session that came first.
        if (!adding) {
          await _loadActive(awaitWipe: false);
          if (epoch == AccountEpoch.current && tokenValid) {
            _logger.d("Dropped the tokens of a code: a session came first");
            return false;
          }
        }
        final sub = _subjectOf(credentials);
        if (sub == null) {
          _logger.w("Granted tokens name no account");
          throw AuthException("token null");
        }
        await _startSession(target, credentials, sub);
        return true;
      } finally {
        _logins--;
        _codeStarts--;
        // loggingIn is false again.
        notifyListeners();
      }
    } on _CodeLoginCancelled {
      return false;
    } finally {
      run.cancel();
      if (identical(_codeLogin, run)) _codeLogin = null;
    }
  }

  /// Ends a running [loginWithCode]; a result it gets later starts no session.
  void cancelCodeLogin() {
    _codeLogin?.cancel();
    _codeLogin = null;
  }

  Future<_DeviceGrant> _requestDeviceCode(
      _CodeLogin run, Uri endpoint, PlatformConfig platform) async {
    final sentAt = monotonicNow();
    final response = await _postBounded(run, endpoint,
        {'client_id': platform.clientId, 'scope': _scopes.join(' ')},
        loginTimeout);
    if (response == null) throw AuthException(_offline);
    if (response.statusCode != 200) {
      final error = _oauthErrorOf(response);
      if (error == null) {
        _logger.w("Device authorization answered ${response.statusCode}");
        throw AuthException(_unexpectedAnswer);
      }
      _logger.w("Device authorization refused: ${error.error}");
      if (error.error == 'unauthorized_client') {
        throw AuthException(codeLoginDisabled);
      }
      throw AuthException(error.description ?? error.error);
    }
    final grant = _parseDeviceGrant(response.body, sentAt);
    if (grant == null) {
      _logger.w("Device authorization answered an unreadable code");
      throw AuthException(_unexpectedAnswer);
    }
    return grant;
  }

  /// The parts of a device authorization answer, or null when one is missing
  /// or malformed. The lifetime counts from [sentAt], before the server's.
  static _DeviceGrant? _parseDeviceGrant(String body, Duration sentAt) {
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (json is! Map) return null;
    final deviceCode = json['device_code'];
    final userCode = json['user_code'];
    final uri = json['verification_uri'];
    final complete = json['verification_uri_complete'];
    final expiresIn = _seconds(json['expires_in']);
    final interval = json['interval'] == null ? 5 : _seconds(json['interval']);
    if (deviceCode is! String ||
        deviceCode.isEmpty ||
        userCode is! String ||
        userCode.trim().isEmpty ||
        uri is! String ||
        expiresIn == null ||
        expiresIn <= 0 ||
        interval == null) {
      return null;
    }
    final verificationUri = _httpUri(uri);
    if (verificationUri == null) return null;
    final lifetime = deviceSecond * _capSeconds(expiresIn);
    return _DeviceGrant(
        deviceCode,
        DeviceCode._(userCode.trim(), verificationUri,
            complete is String ? _httpUri(complete) : null, sentAt + lifetime),
        // At least a second, so that a server sending 0 is not polled in a
        // loop.
        deviceSecond * _capSeconds(interval < 1 ? 1 : interval));
  }

  /// A whole number of seconds as JSON may carry it, or null.
  static int? _seconds(Object? value) {
    if (value is int) return value;
    if (value is double && value.isFinite && value == value.truncateToDouble()) {
      return value.clamp(-_maxDeviceSeconds, _maxDeviceSeconds).toInt();
    }
    if (value is String) return int.tryParse(value.trim());
    return null;
  }

  static int _capSeconds(int seconds) =>
      seconds > _maxDeviceSeconds ? _maxDeviceSeconds : seconds;

  /// [value] as an absolute http(s) address, or null.
  static Uri? _httpUri(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) return null;
    return uri.scheme == 'https' || uri.scheme == 'http' ? uri : null;
  }

  /// Polls the token endpoint until the user confirmed or declined on the
  /// other device, or the code expired. Transport errors, timeouts and
  /// answers that are no OAuth error are retried at the interval.
  Future<oauth2.Credentials> _pollDeviceCode(_CodeLogin run,
      Uri tokenEndpoint, _DeviceGrant grant, PlatformConfig platform) async {
    var interval = grant.interval;
    final expiresAt = grant.code._expiresAt;
    while (true) {
      final left = expiresAt - monotonicNow();
      if (left <= Duration.zero) throw AuthException(codeExpired);
      await run.sleep(interval < left ? interval : left);
      final remaining = expiresAt - monotonicNow();
      if (remaining <= Duration.zero) throw AuthException(codeExpired);
      // The wall clock, as oauth2 takes it for the expiration it compares.
      final startTime = DateTime.now();
      final response = await _postBounded(
          run,
          tokenEndpoint,
          {
            'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
            'device_code': grant.deviceCode,
            'client_id': platform.clientId,
          },
          remaining < loginTimeout ? remaining : loginTimeout);
      if (response == null) continue;
      if (response.statusCode == 200) {
        final credentials =
            _parseTokens(response.body, tokenEndpoint, startTime);
        if (credentials == null) {
          _logger.w("Code login answered unreadable tokens");
          throw AuthException(_unexpectedAnswer);
        }
        return credentials;
      }
      final error = _oauthErrorOf(response);
      switch (error?.error) {
        case null:
          _logger.d("Code poll answered ${response.statusCode}");
        case 'authorization_pending':
          break;
        case 'slow_down':
          interval += deviceSecond * 5;
        case 'access_denied':
          throw AuthException(codeLoginDeclined);
        case 'expired_token':
          throw AuthException(codeExpired);
        case 'unauthorized_client':
          throw AuthException(codeLoginDisabled);
        default:
          _logger.w("Code login refused: ${error!.error}");
          throw AuthException(error.description ?? error.error);
      }
    }
  }

  /// Posts [form] as a public client. Null on a transport error or past
  /// [bound]; a late answer is dropped, and a cancellation is thrown.
  Future<http.Response?> _postBounded(_CodeLogin run, Uri endpoint,
      Map<String, String> form, Duration bound) async {
    final client = httpClient();
    try {
      return await run.bounded(client.post(endpoint, body: form), bound);
    } on TimeoutException {
      _logger.d("Code login request ran into its bound");
      return null;
    } on IOException catch (e) {
      _logger.d("Code login request failed: ${e.runtimeType}");
      return null;
    } on http.ClientException catch (e) {
      _logger.d("Code login request failed: ${e.runtimeType}");
      return null;
    } finally {
      // Aborts a request still running.
      client.close();
    }
  }

  /// The OAuth error of a 4xx answer, or null for any other answer.
  static ({String error, String? description})? _oauthErrorOf(
      http.Response response) {
    if (response.statusCode < 400 || response.statusCode >= 500) return null;
    try {
      final json = jsonDecode(response.body);
      if (json is! Map) return null;
      final error = json['error'];
      final description = json['error_description'];
      if (error is! String || error.isEmpty) return null;
      return (
        error: error,
        description: description is String ? description : null
      );
    } on FormatException {
      return null;
    }
  }

  /// A token answer as oauth2's own grants read it, which it does not
  /// export; null when malformed. Never logs the body, which holds tokens.
  static oauth2.Credentials? _parseTokens(
      String body, Uri tokenEndpoint, DateTime startTime) {
    final Object? json;
    try {
      json = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (json is! Map) return null;
    final accessToken = json['access_token'];
    final tokenType = json['token_type'];
    if (accessToken is! String || accessToken.isEmpty) return null;
    if (tokenType is! String || tokenType.toLowerCase() != 'bearer') return null;
    for (final name in const ['refresh_token', 'id_token', 'scope']) {
      if (json[name] != null && json[name] is! String) return null;
    }
    DateTime? expiration;
    if (json['expires_in'] != null) {
      final expiresIn = _seconds(json['expires_in']);
      if (expiresIn == null) return null;
      // The grace oauth2 takes, so the token counts as expired a little
      // before the server's view.
      expiration = startTime.add(
          Duration(seconds: _capSeconds(expiresIn)) - const Duration(seconds: 10));
    }
    final scope = json['scope'] as String?;
    return oauth2.Credentials(accessToken,
        refreshToken: json['refresh_token'] as String?,
        idToken: json['id_token'] as String?,
        tokenEndpoint: tokenEndpoint,
        scopes: scope?.split(' ') ?? _scopes,
        expiration: expiration);
  }


  /// The accounts this installation knows, most recently used first: the
  /// signed-in ones and those whose session Keycloak ended, which can sign in
  /// again with the platform and username shown.
  List<AccountInfo> get accounts {
    final inUse = Settings.getAccount();
    final list = [
      for (final MapEntry(:key, :value) in AccountRegistry.entries.entries)
        AccountInfo(
          key: key,
          platform: value.platform ?? PlatformConfig.ofAccountKey(key),
          username: value.username,
          active: key == inUse,
          signedIn: _signedIn(key, value.slot),
          lastUsed: value.lastUsed,
        ),
    ];
    list.sort((a, b) => b.lastUsed.compareTo(a.lastUsed));
    return list;
  }

  /// The keys of the accounts signed in on this installation.
  Set<String> signedInAccounts() => {
        for (final MapEntry(:key, :value) in AccountRegistry.entries.entries)
          if (_signedIn(key, value.slot)) key,
      };

  /// Whether another account can be added; see [maxSignedInAccounts].
  bool get canAddAccount => signedInAccounts().length < maxSignedInAccounts;

  /// From the marks, which say so without reading the secure storage.
  bool _signedIn(String key, String slot) {
    final session = _sessions[slot];
    if (session != null && session.signedOut) return false;
    if (session?.credentials != null) return true;
    return _credentialsMarked(slot) && !_signedOutMarked(slot);
  }

  /// Makes the signed-in account [key] the one in use, without credentials
  /// and, while its token is valid or the auth server cannot be reached,
  /// without a request. An expired token is refreshed first: when Keycloak
  /// refuses it the account stays known as signed out, and when the refresh
  /// fails otherwise or runs past its bound the account is
  /// [AccountSwitch.unreachable]; the account in use stays in both cases.
  ///
  /// Waits for the cleanup of a session that ended, at most [loginTimeout].
  /// Its database is open before the account changes; the epoch, the key,
  /// the database in use and the signal for the device controls change
  /// together, and only then is anything told. No database is wiped.
  Future<AccountSwitch> switchTo(String key) async {
    while (true) {
      // Outside the lock: the cleanup takes the lock of ClientCertificates.
      final drained = await _drainCleanup(loginTimeout);
      final outcome = await _accountMutex.protect(() async {
        // A cleanup that began meanwhile ends first.
        if (drained && _cleaning != null) return null;
        final entry = AccountRegistry.entryOf(key);
        if (entry == null) return AccountSwitch.unknown;
        final target = _sessionOf(entry.slot);
        if (identical(target, _active) && loggedIn) return AccountSwitch.switched;
        return _switchLocked(target);
      });
      if (outcome != null) return outcome;
    }
  }

  /// The caller holds [_accountMutex]. [leaving] is the platform of the
  /// session in use before, for a caller that already ended it. For
  /// [fallback], a wait ends and [_Superseded] is thrown once it is no longer
  /// wanted, at the latest right before the commit.
  Future<AccountSwitch> _switchLocked(_Session target,
      {bool refreshFirst = true,
      PlatformConfig? leaving,
      _Fallback? fallback}) async {
    final key = _keyOf(target);
    if (key == null) return AccountSwitch.unknown;
    _checkWanted(fallback);
    // Background sessions are read only now.
    await _unlessAbandoned(_ensureLoaded(target), fallback);
    final credentials = target.credentials;
    if (credentials == null) {
      return target.readFailed ? AccountSwitch.unreadable : AccountSwitch.signedOut;
    }
    if (refreshFirst &&
        credentials.isExpired &&
        credentials.refreshToken != null &&
        await _unlessAbandoned(_serverAvailable(_platformOf(target)), fallback)) {
      // A refresh given up on here goes on and is applied when it ends.
      await _unlessAbandoned(
          _refreshBounded(target, credentials, null), fallback);
      final refreshed = target.credentials;
      if (refreshed == null) return AccountSwitch.signedOut;
      // Never in use with a token the server is known to refuse.
      if (refreshed.isExpired) return AccountSwitch.unreachable;
    }
    final previous = _active;
    final platformChanged = previous == null ||
        _platformOf(previous).id != _platformOf(target).id;
    // The platform an outage mark is about until the commit.
    final markedOn = leaving ?? sessionPlatform;
    // A kill after the account changed must not lose the token deletion
    // that the reset below queues.
    await _loggedAsync("Could not record the FCM token deletion",
        () => Settings.setFcmTokenDeletionPending(true));
    // Before the account changes: whatever reads after it finds this one.
    await AccountDb.prepare(target.slot);
    await beforeSwitchCommitForTest?.call();
    // The pending token deletion stays recorded: a logout since may need it.
    _checkWanted(fallback);
    // Taken right before the commit, while the previous session is in use.
    final deregistration = _fcmDeregistrationOf(previous, target);
    // The commit point, with no await in between since the check above: the
    // epoch, the key in the same write as the registry, the database in use
    // and the signal.
    AccountEpoch.advance();
    final saved = Settings.setAccount(key);
    final signalled = AccountDb.activate(target.slot);
    loggedIn = true;
    if (deregistration != null) _startFcmDeregistration(deregistration);
    await _loggedAsync("Could not record the account in use", () => saved);
    await signalled;
    if (platformChanged) {
      // Checked again for the auth server of the account now in use.
      _lastOnlineCheck = null;
    }
    if (markedOn.id != _platformOf(target).id) {
      ApiAvailableService().platformChanged();
    }
    LiveValues.instance.accountChanged();
    await _loggedAsync("Could not reset the app state", AppState().onLogout);
    AppState().notifyListeners();
    notifyListeners();
    return AccountSwitch.switched;
  }

  /// Logs the account in use out and leaves the login screen on top of
  /// [context]'s navigator; see [logoutActive].
  Future<void> logout(BuildContext context) async {
    await logoutActive();
    if (!context.mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
  }

  /// Logs the account in use out: revokes its session where the auth server
  /// can be reached, forgets the account and deletes its credentials, live
  /// certificate, caches and database. Its favorites, sensor tabs and
  /// dashboards stay. Then the most recently used other signed-in account is
  /// in use; the key of that one is returned, or null when none is left and
  /// the login screen shows. The deletion runs on in the background, and at
  /// the next start when the app ends before it.
  Future<String?> logoutActive() async {
    await _loadActive(awaitWipe: false);
    final session = _active;
    if (!loggedIn || session == null) return null;
    final credentials = session.credentials;
    final changes = session.changes;
    if (credentials != null && !ApiAvailableService.isPlatformUnreachable) {
      // Not in local mode, which leaves the auth server reachable.
      await _revokeSession(session, credentials);
    }
    // A login while the revocation ran keeps its session.
    if (session.changes != changes) return null;
    return _accountMutex.protect(() => _removeAccount(session, changes));
  }

  /// The platform and headers to deregister the FCM token from [previous],
  /// in use until the switch to [target], with its access token while valid;
  /// nothing is refreshed for it. Null for a session a logout already ended.
  ({String fcmToken, PlatformConfig platform, Map<String, String> headers})?
      _fcmDeregistrationOf(_Session? previous, _Session target) {
    try {
      if (previous == null || identical(previous, target)) return null;
      if (!loggedIn || previous.signedOut || _followed != null) return null;
      if (ApiAvailableService.platformCallsOff) return null;
      // Still the previous account's answer: this runs before the commit.
      if (!AccountPermissions.instance.allows(GatedAction.fcmDeregistration)) {
        return null;
      }
      final fcmToken = AppState().fcmToken;
      final credentials = previous.credentials;
      if (fcmToken == null || fcmToken.isEmpty || credentials == null) {
        return null;
      }
      final token = credentials.accessToken;
      if (token.isEmpty) return null;
      if (credentials.isExpired) {
        _logger.d("FCM token not deregistered: the previous token expired");
        return null;
      }
      _issue(previous, token);
      return (
        fcmToken: fcmToken,
        platform: _platformOf(previous),
        headers: _bearer(token),
      );
    } catch (e, s) {
      ErrorReporter.log("Could not prepare the FCM token deregistration", e, s);
      return null;
    }
  }

  /// Runs on its own, bounded by [logoutTimeout]; a failure is only logged,
  /// as the local deletion of the token makes it worthless anyway.
  void _startFcmDeregistration(
      ({String fcmToken, PlatformConfig platform, Map<String, String> headers})
          deregistration) {
    Future<void> run() async {
      final cancel = CancelToken();
      try {
        await FcmTokenService.deregisterFcmTokenOn(deregistration.fcmToken,
                platform: deregistration.platform,
                headers: deregistration.headers,
                cancelToken: cancel)
            .timeout(logoutTimeout);
      } on TimeoutException {
        cancel.cancel();
        _logger.w("FCM token of the previous account not deregistered: "
            "no answer in time");
      } catch (e) {
        _logger.w("FCM token of the previous account not deregistered: "
            "${FcmTokenService.describe(e)}");
      }
    }

    final previous = _fcmDeregistrations;
    _fcmDeregistrations = Future.wait([previous, run()]).then((_) {});
  }

  Future<void> _revokeSession(
      _Session session, oauth2.Credentials credentials) async {
    if (AppState().fcmToken != null) {
      // Never block the logout on this: an unreachable backend used to abort
      // logout here, leaving the user signed in with no way out. A token that
      // could not be deregistered stops receiving pushes anyway, because the
      // next login registers a fresh one.
      try {
        await FcmTokenService.deregisterFcmToken(AppState().fcmToken!);
      } catch (e) {
        _logger.w("Could not deregister FCM token: $e");
      }
    }
    try {
      final reached = await _revoke(_platformOf(session), credentials)
          .timeout(logoutTimeout, onTimeout: () => false);
      if (!reached) _logger.w("Token not revoked: the auth server did not answer");
    } catch (e) {
      _logger.w("Token revocation failed: ${_describe(e)}");
    }
    _logger.d("logout");
  }

  /// The caller holds [_accountMutex].
  Future<String?> _removeAccount(_Session session, int changes) async {
    if (session.changes != changes) return null;
    final key = _keyOf(session);
    final wasActive = identical(session, _active);
    // Taken while its registry entry names it.
    final platform = _platformOf(session);
    if (wasActive) {
      // Its rows go with the database; favorites on them are moved first.
      try {
        await FavoritesMigration.run();
      } catch (e, s) {
        ErrorReporter.log("Could not move the favorites off the cache", e, s);
      }
    }
    _endSessionOf(session);
    // In one write, which also drops its registry entry, before the deletion,
    // which may fail or report success without deleting, and before the
    // fallback: a kill during either leaves this account neither in use nor
    // listed at the next start, and its slot is never handed out again.
    await _loggedAsync("Could not record the logout",
        () => Settings.recordLogout(key, session.slot));
    String? switchedTo;
    if (wasActive) {
      switchedTo = await _fallBackLocked(key, leaving: platform);
      if (switchedTo == null) {
        // None left: the login screen. The epoch, the registry without this
        // account and the signal change together.
        AccountEpoch.advance();
        final forgotten = key == null ? null : Settings.forgetAccount(key);
        final signalled = AccountDb.deactivate();
        loggedIn = false;
        _platformLeft(platform);
        await _loggedAsync("Could not forget the account", () async {
          await forgotten;
        });
        await signalled;
        _logged("Could not reset the live values",
            LiveValues.instance.accountChanged);
        await _loggedAsync("Could not reset the app state", AppState().onLogout);
        AppState().notifyListeners();
        notifyListeners();
      }
    }
    // Only when recording the logout failed.
    if (key != null && AccountRegistry.entryOf(key)?.slot == session.slot) {
      await _loggedAsync(
          "Could not forget the account", () => Settings.forgetAccount(key));
    }
    notifyListeners();
    final slot = session.slot;
    _deletions = _deletions.then((_) => _deleteSlot(slot, key));
    return switchedTo;
  }

  /// Makes the most recently used signed-in account other than [leavingKey]
  /// the one in use and returns its key, null when none could be. One whose
  /// refresh failed is taken, without a refresh, only when no other could.
  /// The caller holds [_accountMutex]; [leaving] is as for [_switchLocked].
  Future<String?> _fallBackLocked(String? leavingKey,
      {bool refreshFirst = true,
      PlatformConfig? leaving,
      _Fallback? fallback}) async {
    String? unreachable;
    for (final candidate in accounts) {
      _checkWanted(fallback);
      if (candidate.key == leavingKey || !candidate.signedIn) continue;
      final entry = AccountRegistry.entryOf(candidate.key);
      if (entry == null) continue;
      final outcome = await _switchLocked(_sessionOf(entry.slot),
          refreshFirst: refreshFirst, leaving: leaving, fallback: fallback);
      if (outcome == AccountSwitch.switched) return candidate.key;
      if (outcome == AccountSwitch.unreachable) unreachable ??= candidate.key;
    }
    // Rather an account whose refresh failed than the login screen; its
    // requests refresh again.
    final last = AccountRegistry.entryOf(unreachable);
    if (last == null) return null;
    final outcome = await _switchLocked(_sessionOf(last.slot),
        refreshFirst: false, leaving: leaving, fallback: fallback);
    return outcome == AccountSwitch.switched ? unreachable : null;
  }

  /// After Keycloak refused the refresh of the session of [fallback], in use
  /// until then: as after a logout, the most recently used other signed-in
  /// account takes over, else the login screen shows. Nothing once a login,
  /// logout or switch decided, or the bound of [fallback] ended it.
  Future<void> _fallBackAfterRefusal(_Fallback fallback) =>
      _accountMutex.protect(() async {
        if (!identical(_fallback, fallback)) return;
        if (!_fallbackOpen(fallback)) {
          _closeFallback(fallback);
          return;
        }
        final key = _keyOf(fallback.session);
        try {
          await _fallBackLocked(key,
              leaving: fallback.markedOn, fallback: fallback);
        } on _Superseded {
          // The bound ended it, before any switch.
        } finally {
          // Also when a switch threw: never signed in on the ended session.
          if (identical(_fallback, fallback)) {
            _closeFallback(fallback);
            if (_stillOn(fallback)) await _signOutAfterFallback(fallback);
            _tellSessionEnded(key);
          }
        }
      });

  /// Ends [fallback] at its bound: the login screen shows, as without
  /// another account, and the account stays known, signed out.
  void _fallbackExpired(_Fallback fallback) {
    if (!identical(_fallback, fallback)) return;
    _closeFallback(fallback);
    if (!_stillOn(fallback) || !loggedIn) return;
    _logger.w("No other account took over in time");
    unawaited(_signOutAfterFallback(fallback));
    _tellSessionEnded(_keyOf(fallback.session));
  }

  /// Whether the ended session of [fallback] is still the one in use.
  bool _stillOn(_Fallback fallback) =>
      identical(fallback.session, _active) &&
      fallback.session.changes == fallback.changes;

  /// Throws [_Superseded] once [fallback] is no longer wanted.
  void _checkWanted(_Fallback? fallback) {
    if (fallback != null && !identical(_fallback, fallback)) {
      throw const _Superseded();
    }
  }

  /// [step]'s result, or [_Superseded] as soon as [fallback] is no longer
  /// wanted; [step] then runs on.
  Future<T> _unlessAbandoned<T>(Future<T> step, _Fallback? fallback) async {
    if (fallback == null) return step;
    _checkWanted(fallback);
    final abandoned = fallback.closed.future.then<T>((_) => throw const _Superseded());
    unawaited(step.then((_) {}, onError: (Object _) {}));
    final result = await Future.any([step, abandoned]);
    _checkWanted(fallback);
    return result;
  }

  bool _fallbackOpen(_Fallback? fallback) =>
      fallback != null && loggedIn && _stillOn(fallback);

  void _closeFallback(_Fallback fallback) {
    fallback.bound?.cancel();
    if (!fallback.closed.isCompleted) fallback.closed.complete();
    if (identical(_fallback, fallback)) _fallback = null;
    notifyListeners();
  }

  /// The login screen after a fallback that found no account: signed out at
  /// once, then the state in memory is reset.
  Future<void> _signOutAfterFallback(_Fallback fallback) async {
    loggedIn = false;
    // A connection set up in the window must not outlive it.
    _logged("Could not reset the live values",
        LiveValues.instance.accountChanged);
    _platformLeft(fallback.markedOn);
    notifyListeners();
    await _loggedAsync("Could not reset the app state", AppState().onLogout);
  }

  /// Whether an account other than [key] is signed in; false when that
  /// cannot be read.
  bool _othersSignedIn(String? key) {
    try {
      return accounts.any((a) => a.key != key && a.signedIn);
    } catch (_) {
      return false;
    }
  }

  /// Drops the outage mark when the session's platform is no longer
  /// [markedOn], the one the mark was about.
  static void _platformLeft(PlatformConfig? markedOn) {
    if (markedOn == null) return;
    _logged("Could not drop the outage mark", () {
      if (markedOn.id != sessionPlatform.id) {
        ApiAvailableService().platformChanged();
      }
    });
  }

  /// Fires [sessionEnds] for the account [key], with the account in use now.
  void _tellSessionEnded(String? key) {
    if (key == null) return;
    _logged("Could not tell that a session ended", () {
      final known = accounts;
      final ended = known.where((a) => a.key == key).firstOrNull;
      if (ended == null) return;
      final inUse =
          loggedIn ? known.where((a) => a.active && a.key != key).firstOrNull : null;
      _sessionEnds.add(SessionEnd(ended: ended, inUse: inUse));
    });
  }

  /// Deletes what [slot] holds of the account [key] that logged out, unless
  /// the slot is in use or signalled to the device controls; the record of
  /// the deletion ends only once every part succeeded. Never throws.
  Future<void> _deleteSlot(String slot, String? key) async {
    try {
      if (_slotInUse() == slot || AccountDb.activeSlot == slot) return;
      if (await ActiveSlotSignal.read() == slot) return;
    } catch (e, s) {
      ErrorReporter.log("Could not check the slot to delete", e, s);
      return;
    }
    final session = _sessions[slot] ?? _Session(slot);
    session.changes++;
    var complete = await _deleteStored(session);
    Future<void> part(String message, Future<void> Function() step) async {
      try {
        await step();
      } catch (e, s) {
        complete = false;
        ErrorReporter.log(message, e, s);
      }
    }

    // Not when the account signed in again on another slot, whose
    // certificate it would be.
    if (key != null) {
      await part(
          "Could not delete the live client certificate",
          () => ClientCertificates.forget(key,
              unless: () => (AccountRegistry.entryOf(key)?.slot ?? slot) != slot));
    }
    await part("Could not clear the HTTP cache",
        () async => (await CacheHelper.httpCacheStore(slot)).clean());
    await part("Could not delete the account database",
        () => AccountDb.delete(slot));
    if (!complete) return;
    if (identical(_sessions[slot], session)) _sessions.remove(slot);
    await _loggedAsync(
        "Could not record the deleted slot", () => Settings.slotDeleted(slot));
  }

  /// Retries the deletions that a logout could not finish before the app
  /// ended.
  Future<void> _deletePendingSlots() async {
    final Map<String, String> pending;
    try {
      pending = Settings.getSlotsToDelete();
    } catch (_) {
      return;
    }
    for (final MapEntry(key: slot, value: key) in pending.entries) {
      _deletions =
          _deletions.then((_) => _deleteSlot(slot, key.isEmpty ? null : key));
    }
    await _deletions;
  }

  /// Completes once the deletions begun so far have ended.
  @visibleForTesting
  Future<void> get deletionsForTest => _deletions;

  /// Awaited by a switch right before its last check and commit.
  @visibleForTesting
  static Future<void> Function()? beforeSwitchCommitForTest;

  /// Completes once the fallbacks begun so far have ended.
  @visibleForTesting
  Future<void> get fallbacksForTest => _fallbacks;

  /// Completes once the FCM token deregistrations begun so far have ended.
  @visibleForTesting
  Future<void> get fcmDeregistrationsForTest => _fcmDeregistrations;

  /// Revokes the refresh token at the auth server of [platform] that issued
  /// it; false when that could not be discovered, as when it does not answer.
  Future<bool> _revoke(
      PlatformConfig platform, oauth2.Credentials credentials) async {
    final token = credentials.refreshToken;
    if (token == null) return true;
    final discovery = await _discover(platform,
        retryNow: true,
        bound: logoutTimeout,
        authServer: _authServerOf(platform, credentials));
    if (discovery == null) return false;
    final endpoint = discovery.revocationEndpoint;
    if (endpoint == null) return true;
    if (!TokenGuard.allowsAuthCall(platform, endpoint)) {
      _logger.w("Not revoked: the revocation endpoint is not the auth server");
      return false;
    }
    final client = httpClient();
    try {
      final response = await client.post(endpoint, body: {
        'token': token,
        'token_type_hint': 'refresh_token',
        'client_id': platform.clientId,
      });
      if (response.statusCode != 200) {
        throw HttpException("Revocation answered ${response.statusCode}");
      }
      return true;
    } finally {
      client.close();
    }
  }

  /// Ends [session] in memory, so nothing uses it while the cleanup runs, and
  /// every token it handed out.
  static void _endSessionOf(_Session session) {
    session.changes++;
    session.signedOut = true;
    session.credentials = null;
    session.refreshing = null;
    TokenGuard.ended(session.slot);
  }

  /// In the controls engine, which writes nothing: [session] ended here is
  /// read again at the next call, as the app may have stored new credentials.
  void _forgetInEngine(_Session session) {
    session.signedOut = false;
    session.loaded = false;
  }

  /// Runs [steps] as the current cleanup, which [_cleaning] holds until it
  /// ends; a failure in them is logged.
  Future<void> _runCleanup(Future<void> Function() steps) {
    final done = Completer<void>();
    _cleaning = done.future;
    () async {
      try {
        await steps();
      } catch (e, s) {
        ErrorReporter.log("Logout cleanup failed", e, s);
      } finally {
        if (identical(_cleaning, done.future)) _cleaning = null;
        done.complete();
      }
    }();
    return done.future;
  }

  /// Whether the cleanups running, and those they lead to, ended within
  /// [bound].
  Future<bool> _drainCleanup(Duration bound) async {
    Future<void> drain() async {
      for (var running = _cleaning; running != null; running = _cleaning) {
        await running;
      }
    }

    try {
      await drain().timeout(bound);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  /// Waits at most [loginTimeout]; a cleanup that ran on past it could still
  /// clear the next session's state, so the login fails instead.
  Future<void> _awaitCleanup() async {
    if (!await _drainCleanup(loginTimeout)) {
      _logger.w("The cleanup of the last logout has not ended");
      throw AuthException("Can't login, are you online?");
    }
  }

  /// Runs the logout cleanup without a signed-in session.
  @visibleForTesting
  Future<void> cleanupForTest() => _cleanup();

  /// Replaces the server check of the refresh.
  @visibleForTesting
  static Future<bool> Function()? serverAvailableOverride;

  /// Runs the end of the session in use without the revocation, as after a
  /// refresh Keycloak refused: the account stays known, signed out, and
  /// another signed-in one takes over.
  @visibleForTesting
  Future<void> onLogoutForTest() => _cleanup();

  /// Records [sub] as the account whose credentials the slot in use holds,
  /// as the load of the stored credentials does before [loggedIn] flips, and
  /// waits for the wipe retry that follows. Another account than the slot's
  /// takes the slot over after its data is wiped, as for credentials a kill
  /// left behind in a version from before slots.
  @visibleForTesting
  Future<void> rememberAccountForTest(String sub) async {
    final session = _active;
    if (session == null) return;
    await _rememberAccount(session, sub);
    await _wipeRetry;
  }

  /// Forgets the sessions in memory, the discovery and a failed one, without
  /// logging out; what runs on from before is dropped when it ends.
  @visibleForTesting
  Future<void> resetForTest() async {
    cancelCodeLogin();
    for (final session in _sessions.values) {
      session.changes++;
    }
    _sessions.clear();
    _followed = null;
    Settings.followSignal(null);
    TokenGuard.clear();
    _logins = 0;
    _codeStarts = 0;
    final fallback = _fallback;
    if (fallback != null) {
      fallback.bound?.cancel();
      if (!fallback.closed.isCompleted) fallback.closed.complete();
      _fallback = null;
    }
    _fallbacks = Future.value();
    fallingBackForTest = false;
    _cleaning = null;
    _deletions = Future.value();
    _fcmDeregistrations = Future.value();
    _runningDiscoveries.clear();
    _discoveries.clear();
    _discoveryFailedAt.clear();
    _lastOnlineCheck = null;
    loggedIn = false;
    isInitialized = false;
    presumed = false;
    if (!_initDone.isCompleted) _initDone.complete();
    _initDone = Completer<void>();
  }

  /// The end of the session in use after Keycloak refused its refresh, and
  /// the test hooks' logout: no step needs the network, and the account
  /// stays known, signed out, with its database. With another account signed
  /// in, that one takes over once the cleanup ended, as after a logout; until
  /// then [fallingBack] is set and the requests are cancelled, for at most
  /// [loginTimeout]. Else the login screen shows at once.
  Future<void> _cleanup() {
    final session = _active;
    final wasSignedIn = loggedIn;
    // The platform the outage mark is about until the session in use changes.
    PlatformConfig? markedOn;
    try {
      markedOn = sessionPlatform;
    } catch (_) {
      markedOn = null;
    }
    if (session != null) _endSessionOf(session);
    if (_followed != null) {
      // The engine follows the app's signal instead of falling back.
      loggedIn = false;
      notifyListeners();
      if (session != null) _forgetInEngine(session);
      return Future.value();
    }
    // Taken now: the cleanup acts on this session's account, slot and
    // database, also once a switch has made another one the one in use.
    String? account;
    try {
      account = (session == null ? null : _keyOf(session)) ?? Settings.getAccount();
    } catch (_) {
      account = null;
    }
    _Fallback? fallback;
    if (session != null && wasSignedIn && _othersSignedIn(account)) {
      final previous = _fallback;
      if (previous != null) _closeFallback(previous);
      fallback = _Fallback(session, session.changes, markedOn);
      _fallback = fallback;
      final bounded = fallback;
      bounded.bound = Timer(loginTimeout, () => _fallbackExpired(bounded));
    } else {
      loggedIn = false;
      _platformLeft(markedOn);
    }
    notifyListeners();
    if (session != null && wasSignedIn && fallback == null) {
      _tellSessionEnded(account);
    }
    final db = session != null && AccountDb.activeSlot == session.slot
        ? AccountDb.active
        : null;
    final cleaned = _runCleanup(() => _clearSessionData(session, account, db,
        resetState: fallback == null));
    if (fallback == null) return cleaned;
    final fellBack = fallback;
    // Not part of the cleanup, which a login waits for.
    final done = cleaned.then((_) => _loggedAsync(
        "Could not fall back to another account",
        () => _fallBackAfterRefusal(fellBack)));
    _fallbacks = Future.wait([_fallbacks, done]).then((_) {});
    return done;
  }

  /// What a session leaves beyond the end in memory. The stored credentials
  /// go first, and each later step runs whatever the others do. [resetState]
  /// false leaves the reset of the app state to the fallback.
  Future<void> _clearSessionData(_Session? session, String? account, Isar? db,
      {bool resetState = true}) async {
    _logged("Could not reset the live values", () {
      AccountEpoch.advance();
      LiveValues.instance.accountChanged();
    });
    final epoch = AccountEpoch.current;
    if (session != null) {
      // Before the deletion, which may fail or report success without deleting.
      await _markSignedOut(session.slot, true);
      await _deleteStored(session);
    }
    // The live client certificate logs into the broker as this user until it
    // expires; it must not outlive the session, nor be read again meanwhile.
    await _loggedAsync("Could not delete the live client certificate", () async {
      if (account != null) await ClientCertificates.forget(account);
    });
    // Before a fallback, which retires this database.
    await _loggedAsync("Could not clear the cache", () async {
      if (session == null) return CacheHelper.clearCache();
      if (db != null) return CacheHelper.clearCache(slot: session.slot, db: db);
      // Its database is not open; only its HTTP cache is cleared.
      await (await CacheHelper.httpCacheStore(session.slot)).clean();
    });
    // A switch since reset the state for the account it put in use.
    if (!resetState || epoch != AccountEpoch.current) return;
    await _loggedAsync("Could not reset the app state", AppState().onLogout);
  }

  static void _logged(String message, void Function() step) {
    try {
      step();
    } catch (e, s) {
      ErrorReporter.log(message, e, s);
    }
  }

  static Future<void> _loggedAsync(
      String message, Future<void> Function() step) async {
    try {
      await step();
    } catch (e, s) {
      ErrorReporter.log(message, e, s);
    }
  }

  /// The headers of the session in use at the call. Throws a cancellation
  /// ([AccountChangedException]) when that session ended or a switch made
  /// another one the one in use before they are ready, and an
  /// [AuthException] when none is signed in.
  Future<Map<String, String>> getHeaders() async {
    if (headersOverride != null) return headersOverride!();
    // The tabs of a presumed session ask before the credentials are read.
    if (presumed) await _initDone.future;
    // Not waiting for a wipe, which may wait for this caller.
    if (!loggedIn && (_active?.readFailed ?? false)) {
      await _loadActive(awaitWipe: false);
    }
    final session = _active;
    if (!loggedIn) {
      notifyListeners();
      throw AuthException("Not logged in");
    }
    // Signed in without a live session: a logout ended it, and its fallback
    // has not switched yet.
    if (session == null) throw AccountChangedException.cancel(RequestOptions());
    _checkStillActive(session);
    if (ApiAvailableService.platformCallsOff) {
      // Nothing waits on the auth server here: the interceptor refuses the
      // platform requests.
      return _headersOf(session, await _tokenOf(session));
    }
    if (!(await _m.protect(() => __refresh(session: session)))) {
      // Still signed in, a session that ended or was replaced meanwhile is a
      // switch; empty headers are for a refresh that failed or was refused.
      if (loggedIn) _checkStillActive(session);
      return {};
    }
    return _headersOf(session, await _tokenOf(session));
  }

  /// The headers carrying [token] of [session], recorded with [TokenGuard];
  /// none once another session is in use.
  Map<String, String> _headersOf(_Session session, String token) {
    _checkStillActive(session);
    if (token.isEmpty) return {};
    _issue(session, token);
    return _bearer(token);
  }

  static Map<String, String> _bearer(String token) =>
      {"authorization": "Bearer $token", "content-type": Headers.jsonContentType};

  void _checkStillActive(_Session session) {
    if (!identical(session, _active) || !loggedIn || session.signedOut) {
      throw AccountChangedException.cancel(RequestOptions());
    }
  }

  void _issue(_Session session, String token) {
    final credentials = session.credentials;
    TokenGuard.issued(token,
        slot: session.slot,
        platform: _platformOf(session),
        expiration: credentials?.accessToken == token ? credentials?.expiration : null);
  }

  Future<bool> refreshToken({bool skipLock = false}) async {
    if (skipLock) {
      return await __refresh();
    }
    return await _m.protect(__refresh);
  }

  /// Refreshes [session], by default the one in use, while it is the one in
  /// use: a background session is refreshed only once a switch makes it the
  /// one in use. [bound] replaces [clientSetupTimeout] and
  /// [tokenRefreshTimeout].
  Future<bool> __refresh({Duration? bound, _Session? session}) async {
    final of = session ?? _active;
    if (of == null) return false;
    await _ensureLoaded(of);
    if (_valid(of)) return true;
    if (!identical(of, _active) || !loggedIn) return false;
    final credentials = of.credentials;
    if (credentials != null &&
        credentials.refreshToken != null &&
        (await _serverAvailable(_platformOf(of)))) {
      return _refreshBounded(of, credentials, bound);
    }
    return false;
  }

  /// False for a session that ended, also while it is still the one in use.
  bool get tokenValid {
    final session = _active;
    if (!loggedIn || session == null || session.signedOut) return false;
    final credentials = session.credentials;
    return credentials == null || !credentials.isExpired; //assumed logged in when offline
  }

  bool get loggingIn => _m.isLocked || _logins > 0;

  /// Whether a sign-in with a code got its tokens and starts their session:
  /// a cancel no longer stops it. Unlike [loggingIn], a refresh does not set
  /// it. Listeners are told when it changes.
  bool get codeSessionStarting => _codeStarts > 0;

  Future<String> getToken() async {
    final session = _active;
    if (session == null) return "";
    final token = await _tokenOf(session);
    if (token.isNotEmpty) _issue(session, token);
    return token;
  }

  /// The access token of [session]; none of a session that ended, whose
  /// stored credentials may outlive it until the deletion.
  Future<String> _tokenOf(_Session session) async {
    final credentials = session.credentials;
    if (credentials != null) return credentials.accessToken;
    if (_ended(session)) return "";
    final changes = session.changes;
    try {
      final stored = await _storage.read(key: credentialsKeyOf(session.slot));
      if (stored == null || session.changes != changes || _ended(session)) {
        return "";
      }
      return _parse(stored)?.accessToken ?? "";
    } catch (e) {
      _logger.w("Could not read the stored credentials: ${e.runtimeType}");
    }
    return "";
  }

  /// Whether [session] ended here or, in the app, was marked signed out.
  bool _ended(_Session session) =>
      session.signedOut || (_followed == null && _signedOutMarked(session.slot));

  String? getUsername() {
    final credentials = _active?.credentials;
    if (credentials == null) return null;
    return _usernameOf(credentials);
  }

  static String? _usernameOf(oauth2.Credentials credentials) {
    final claims = _claimsOf(credentials);
    return (claims["username"] ?? claims["preferred_username"] ?? claims["sub"])
        ?.toString();
  }

  Future<bool> _serverAvailable(PlatformConfig platform) async {
    if (serverAvailableOverride != null) return serverAvailableOverride!();
    if (_lastOnlineCheck != null &&
        _checkedPlatform == platform.id &&
        DateTime.now().difference(_lastOnlineCheck!) < _checkCacheDuration) {
      return _checkCache;
    }
    // checkConnectivity returns a List since connectivity_plus 6, so comparing
    // it to a single value was always false and this fast path never fired -
    // an offline logout waited out the 5s connect timeout below instead.
    final connectivity = await Connectivity().checkConnectivity();
    _checkedPlatform = platform.id;
    if (connectivity.isEmpty ||
        connectivity.contains(ConnectivityResult.none)) {
      _checkCache = false;
      _lastOnlineCheck = DateTime.now();
      return false;
    }
    try {
      final dio = await DioFactory.create(DioConfig.standard);
      final resp = await dio.get(_discoveryUrlOf(platform));
      _checkCache = resp.statusCode == 200;
    } catch (e) {
      _checkCache = false;
    } finally {
      _lastOnlineCheck = DateTime.now();
    }
    return _checkCache;
  }
}

/// What [Auth.switchTo] did.
enum AccountSwitch {
  /// The account is the one in use now.
  switched,

  /// Its session ended; it can sign in again. The account in use stayed.
  signedOut,

  /// Its credentials could not be read yet, as on an iPhone before the first
  /// unlock. The account in use stayed.
  unreadable,

  /// Its token expired and the refresh failed or ran past its bound; it stays
  /// signed in. The account in use stayed.
  unreachable,

  /// No such account is known.
  unknown,
}

/// An account as the account list shows it.
class AccountInfo {
  const AccountInfo({
    required this.key,
    required this.platform,
    required this.username,
    required this.active,
    required this.signedIn,
    required this.lastUsed,
  });

  final String key;
  final PlatformConfig platform;
  final String? username;

  /// Whether it is the account in use.
  final bool active;

  /// False once Keycloak ended its session; it can sign in again.
  final bool signedIn;
  final int lastUsed;
}

/// The session in use that Keycloak ended, and what the app went on with.
class SessionEnd {
  const SessionEnd({required this.ended, required this.inUse});

  /// The account whose session ended; it stays known, signed out.
  final AccountInfo ended;

  /// The account in use since, or null when the login screen shows.
  final AccountInfo? inUse;
}

/// The session state of one account slot.
class _Session {
  _Session(this.slot);

  final String slot;
  oauth2.Credentials? credentials;

  /// The refresh request still running, also after its caller gave up on it.
  /// A refresh of the same credentials waits on it instead of sending their
  /// refresh token a second time, unless it is older than [Auth.loginTimeout].
  _Refresh? refreshing;

  /// Whether the storage answered a read of the credentials. A read that
  /// failed, as on an iPhone before its first unlock, leaves it false and
  /// deletes nothing, so the next call reads again.
  bool loaded = false;

  /// Whether the last read of the credentials failed.
  bool readFailed = false;

  /// Set by every logout, cleared by a completed login with credentials.
  /// While set, the storage is not read: a deletion that failed would sign
  /// the logged-out account back in. [Settings.getSignedOut] does the same
  /// across starts.
  bool signedOut = false;

  /// Advanced by every login and logout of this slot. An operation that ends
  /// late compares it to tell whether the session it ran for still exists.
  int changes = 0;
}


/// The endpoints of a discovery document.
class _Discovery {
  _Discovery(this.tokenEndpoint, this.revocationEndpoint,
      this.deviceAuthorizationEndpoint);

  final Uri tokenEndpoint;
  final Uri? revocationEndpoint;

  /// Null when the server offers no sign-in with a code.
  final Uri? deviceAuthorizationEndpoint;
}

/// The code of a sign-in on another device, as the app shows it.
class DeviceCode {
  DeviceCode._(this.userCode, this.verificationUri, this.verificationUriComplete,
      this._expiresAt);

  /// What the user enters on the other device.
  final String userCode;

  /// Where the user enters it.
  final Uri verificationUri;

  /// [verificationUri] with the code filled in, when the server gives one.
  final Uri? verificationUriComplete;

  /// [Auth.monotonicNow] when the code expires.
  final Duration _expiresAt;

  /// The address to share: the one with the code in it when there is one.
  Uri get shareUri => verificationUriComplete ?? verificationUri;

  /// The time left until the code expires, never negative.
  Duration get remaining {
    final left = _expiresAt - Auth.monotonicNow();
    return left.isNegative ? Duration.zero : left;
  }
}

/// A device authorization: the code shown and what the polling needs.
class _DeviceGrant {
  _DeviceGrant(this.deviceCode, this.code, this.interval);

  /// Never shown or logged: it redeems the sign-in.
  final String deviceCode;
  final DeviceCode code;
  final Duration interval;
}

/// Thrown into a sign-in with a code that was cancelled.
class _CodeLoginCancelled implements Exception {
  const _CodeLoginCancelled();
}

/// One sign-in with a code. Its waits end at once when it is cancelled and
/// leave no timer behind.
class _CodeLogin {
  bool cancelled = false;

  /// Ends the wait that runs.
  void Function()? _interrupt;

  void cancel() {
    cancelled = true;
    final interrupt = _interrupt;
    _interrupt = null;
    interrupt?.call();
  }

  /// Waits [duration]; throws [_CodeLoginCancelled] once cancelled.
  Future<void> sleep(Duration duration) => _race<void>(duration, () {});

  /// [request]'s outcome, a [TimeoutException] past [bound], or
  /// [_CodeLoginCancelled] once cancelled. A late outcome is dropped.
  Future<T> bounded<T>(Future<T> request, Duration bound) => _race<T>(
      bound, () => throw TimeoutException("Code login request", bound), request);

  Future<T> _race<T>(Duration limit, T Function() atLimit,
      [Future<T>? request]) {
    if (cancelled) return Future.error(const _CodeLoginCancelled());
    final outcome = Completer<T>();
    late final Timer timer;
    late final void Function() interrupt;
    void settle(void Function() complete) {
      if (outcome.isCompleted) return;
      timer.cancel();
      if (identical(_interrupt, interrupt)) _interrupt = null;
      complete();
    }

    timer = Timer(limit, () => settle(() {
          try {
            outcome.complete(atLimit());
          } catch (e, s) {
            outcome.completeError(e, s);
          }
        }));
    interrupt =
        () => settle(() => outcome.completeError(const _CodeLoginCancelled()));
    _interrupt = interrupt;
    request?.then((value) => settle(() => outcome.complete(value)),
        onError: (Object e, StackTrace s) =>
            settle(() => outcome.completeError(e, s)));
    return outcome.future;
  }
}

/// The fallback after a refused refresh of [session], in use until then.
class _Fallback {
  _Fallback(this.session, this.changes, this.markedOn);

  final _Session session;

  /// [_Session.changes] once it ended.
  final int changes;

  /// The platform the outage mark was about.
  final PlatformConfig? markedOn;

  /// Ends it at [Auth.loginTimeout].
  Timer? bound;

  /// Completes once it is no longer wanted.
  final closed = Completer<void>();
}

/// Thrown by a switch that a fallback no longer wants.
class _Superseded implements Exception {
  const _Superseded();
}

/// Thrown instead of a refresh whose token endpoint is not the auth server of
/// the session's platform.
class _ForeignEndpoint implements Exception {
  const _ForeignEndpoint();
}

/// A discovery request and when it started.
class _RunningDiscovery {
  _RunningDiscovery(this.result, this.url, this.startedAt);

  final Future<_Discovery> result;

  /// The discovery URL it was started with.
  final String url;

  /// [Auth.monotonicNow] when it started.
  final Duration startedAt;
}

/// A refresh request and the session it started in.
class _Refresh {
  _Refresh(this.session, this.from, this.sessions, this.epoch, this.startedAt,
      this.request);

  /// Its outcome is stored there, also once another session is in use.
  final _Session session;

  /// The session's credentials it refreshes.
  final oauth2.Credentials from;

  /// [_Session.changes] when it started.
  final int sessions;

  /// [ApiAvailableService.reachabilityEpoch] when it started.
  final int epoch;

  /// [Auth.monotonicNow] when it started.
  final Duration startedAt;

  final Future<oauth2.Credentials> request;

  /// Completes once [Auth._settleRefresh] has applied the outcome.
  late final Future<void> settled;
}
