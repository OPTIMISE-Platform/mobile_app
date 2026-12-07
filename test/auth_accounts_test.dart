/*
 * Copyright 2026 InfAI (CC SES)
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

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_app/app_initializer.dart';
import 'package:dio/dio.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/exceptions/auth_exception.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/shared/secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'fake_auth_server.dart';
import 'golden_helper.dart';

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 300 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<T> _within<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 5));

/// Tokens of [sub] that are expired on arrival: oauth2 takes 10 s off.
http.Response _expiredTokens(String accessToken, String sub) {
  final json = jsonDecode(tokens(accessToken, sub: sub).body) as Map;
  return http.Response(jsonEncode({...json, "expires_in": 1}), 200,
      headers: {"content-type": "application/json"});
}

/// The sub that [token] was issued to, as `tok-<sub>` or `refreshed-<sub>`.
String _subOf(String token) => token.split("-").last;

/// Fails the read of the check entry as an undecryptable Android store does,
/// which resets the storage at once.
class _UndecryptableStore extends SecureStore {
  bool broken = false;

  @override
  String? operator [](Object? key) {
    if (broken && key == AppInitializer.secureStorageCheckKey) {
      throw PlatformException(
          code: "Exception encountered",
          message: "read",
          details: "java.lang.SecurityException: Could not decrypt value.");
    }
    return super[key];
  }
}

void main() {
  late FakeAuthServer server;
  late _UndecryptableStore store;
  late Directory storageDir;

  /// Answers for the password grant of user `x`, by user; by default
  /// `tok-x` for sub `x`.
  late Map<String, http.Response Function()> grants;

  /// Answers for a refresh, by the sub the refreshed token belongs to; by
  /// default `refreshed-<sub>`.
  late Map<String, http.Response Function()> refreshes;

  String slotOf(String key) => AccountRegistry.entryOf(key)!.slot;

  String? tokenIn(String slot) => store.storedIn(slot)?.accessToken;

  Future<String?> header() async =>
      (await _within(Auth().getHeaders()))["authorization"];

  Future<void> login(String user, [PlatformConfig? platform]) =>
      _within(Auth().login(user, "pw", platform: platform));

  setUpAll(() async {
    await setUpGoldenEnvironment();
    AccountDb.skipDatabasesForTest = true;
  });

  tearDownAll(() => AccountDb.skipDatabasesForTest = false);

  setUp(() async {
    grants = {};
    refreshes = {};
    server = FakeAuthServer()..install();
    server.onToken = (form) async {
      if (form["grant_type"] == "password") {
        final user = form["username"]!;
        return grants[user]?.call() ?? tokens("tok-$user", sub: user);
      }
      final sub = _subOf(form["refresh_token"]!);
      return refreshes[sub]?.call() ?? tokens("refreshed-$sub", sub: sub);
    };
    store = _UndecryptableStore()..install();
    LegacyIdentityStore().install();
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
    storageDir = await Directory.systemTemp.createTemp("auth_accounts");
    AppInitializer.secureStorageFile =
        () async => File("${storageDir.path}/FlutterSecureStorage.xml");
    // A fresh installation: no account, no registry.
    await Settings.clear();
    // The fake auth server answers there; a refresh or revocation goes only
    // to the auth server of the session's platform.
    await pinTestServers();
    await ActiveSlotSignal.write(AccountSlots.legacy);
  });

  tearDown(() async {
    await pumpEventQueue();
    await _within(Auth().deletionsForTest);
    FakeAuthServer.uninstall();
    LegacyIdentityStore.uninstall();
    Auth.serverAvailableOverride = null;
    await Auth().resetForTest();
    ApiAvailableService.resetForTest();
    SecureStorageHealth.resetForTest();
    await storageDir.delete(recursive: true);
    await Settings.clear();
    await Settings.setAccount("test-account", slot: AccountSlots.legacy);
  });

  test("two accounts on two platforms switch without a request", () async {
    await login("a", PlatformConfig.optimise);
    await login("b", PlatformConfig.smartador);

    expect(Settings.getAccount(), "smartador:b");
    expect(slotOf("a"), AccountSlots.legacy);
    expect(slotOf("smartador:b"), isNot(AccountSlots.legacy));
    expect(Auth().accounts.map((a) => (a.key, a.platform.id, a.active)), [
      ("smartador:b", PlatformConfig.smartador.id, true),
      ("a", PlatformConfig.optimise.id, false),
    ]);
    expect(Auth().signedInAccounts(), {"a", "smartador:b"});
    expect(tokenIn(AccountSlots.legacy), "tok-a");
    expect(tokenIn(slotOf("smartador:b")), "tok-b");

    // Offline from here on.
    Auth.serverAvailableOverride = () async => false;
    server.discoveryError = const SocketException("offline");
    server.tokenError = const SocketException("offline");
    final requests = server.requests.length;

    expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
    expect(Settings.getAccount(), "a");
    expect(Settings.activeSlot(), AccountSlots.legacy);
    expect(Auth.sessionPlatform, same(PlatformConfig.optimise));
    expect(await header(), "Bearer tok-a");

    expect(await _within(Auth().switchTo("smartador:b")),
        AccountSwitch.switched);
    expect(Auth.sessionPlatform, same(PlatformConfig.smartador));
    expect(await header(), "Bearer tok-b");
    expect(server.requests, hasLength(requests));
  });

  test("a refresh of A that ends after the switch to B is stored in A's slot",
      () async {
    await login("b", PlatformConfig.smartador);
    grants["a"] = () => _expiredTokens("tok-a", "a");
    await login("a", PlatformConfig.optimise);
    expect(Settings.getAccount(), "a");
    server.holdToken = Completer<void>();

    final headersOfA = Auth().getHeaders();
    await _until(() => server.tokenRequests.length == 3);
    expect(server.tokenRequests.last["refresh_token"], "refresh-tok-a");
    expect(await _within(Auth().switchTo("smartador:b")),
        AccountSwitch.switched);
    server.holdToken!.complete();
    // A's headers are not handed out once B is in use.
    await expectLater(
        _within(headersOfA),
        throwsA(isA<DioException>()
            .having((e) => e.type, "type", DioExceptionType.cancel)
            .having((e) => e.error, "error", isA<AccountChangedException>())));

    expect(tokenIn(slotOf("a")), "refreshed-a");
    expect(tokenIn(slotOf("smartador:b")), "tok-b");
    expect(Settings.getAccount(), "smartador:b");
    expect(await header(), "Bearer tok-b");

    Auth.serverAvailableOverride = () async => false;
    expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
    expect(await header(), "Bearer refreshed-a");
  });

  test("invalid_grant for A in the background signs out only A", () async {
    await login("b", PlatformConfig.smartador);
    grants["a"] = () => _expiredTokens("tok-a", "a");
    await login("a", PlatformConfig.optimise);
    refreshes["a"] = () => oauthError("invalid_grant");
    server.holdToken = Completer<void>();

    final headersOfA = Auth().getHeaders().then((_) {}, onError: (_) {});
    await _until(() => server.tokenRequests.length == 3);
    expect(await _within(Auth().switchTo("smartador:b")),
        AccountSwitch.switched);
    server.holdToken!.complete();
    await _within(headersOfA);
    final slotA = slotOf("a");
    await _until(() => tokenIn(slotA) == null);

    expect(tokenIn(slotA), isNull);
    expect(Settings.getSignedOut(slot: slotA), isTrue);
    expect(AccountRegistry.entryOf("a"), isNotNull, reason: "stays known");
    expect(Auth().signedInAccounts(), {"smartador:b"});
    expect(Auth().loggedIn, isTrue);
    expect(Settings.getAccount(), "smartador:b");
    expect(tokenIn(slotOf("smartador:b")), "tok-b");
    expect(await header(), "Bearer tok-b");
    expect(await _within(Auth().switchTo("a")), AccountSwitch.signedOut);
    expect(Settings.getAccount(), "smartador:b");
  });

  test("a switch to an account Keycloak ended keeps it known as signed out "
      "and the account in use", () async {
    grants["a"] = () => _expiredTokens("tok-a", "a");
    await login("a");
    await login("b", PlatformConfig.smartador);
    refreshes["a"] = () => oauthError("invalid_grant");
    final signal = await ActiveSlotSignal.read();

    expect(await _within(Auth().switchTo("a")), AccountSwitch.signedOut);

    expect(Settings.getAccount(), "smartador:b");
    expect(await ActiveSlotSignal.read(), signal);
    expect(Auth().loggedIn, isTrue);
    expect(await header(), "Bearer tok-b");
    expect(
        Auth().accounts.map((a) => (a.key, a.signedIn)),
        containsAll([("a", false), ("smartador:b", true)]));
  });

  test("the logout of the account in use falls back to the most recently "
      "used other one and deletes the slot after the switch", () async {
    await login("a");
    await login("b");
    await login("c");
    expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
    final slotA = slotOf("a");

    expect(await _within(Auth().logoutActive()), "c");

    expect(Settings.getAccount(), "c");
    expect(Auth().loggedIn, isTrue);
    expect(await ActiveSlotSignal.read(), slotOf("c"));
    expect(AccountRegistry.entryOf("a"), isNull);
    expect(await header(), "Bearer tok-c");
    expect(server.revocations.single["token"], "refresh-tok-a");
    await _within(Auth().deletionsForTest);
    expect(tokenIn(slotA), isNull);
    expect(Settings.getSlotsToDelete(), isEmpty);
    expect(tokenIn(slotOf("b")), "tok-b");
    expect(tokenIn(slotOf("c")), "tok-c");
  });

  test("the last logout shows the login screen and signals no account",
      () async {
    await login("a");
    var notified = 0;
    void count() => notified++;
    Auth().addListener(count);
    addTearDown(() => Auth().removeListener(count));

    expect(await _within(Auth().logoutActive()), isNull);

    expect(Auth().loggedIn, isFalse);
    expect(notified, greaterThan(0));
    expect(Auth().accounts, isEmpty);
    expect(Settings.activeSlot(), isNull);
    expect(await ActiveSlotSignal.read(), isNull);
    await _within(Auth().deletionsForTest);
    expect(tokenIn(AccountSlots.legacy), isNull);

    // The next login gets a slot of its own, not the deleted one.
    await login("b");
    expect(Auth().loggedIn, isTrue);
    expect(slotOf("b"), isNot(AccountSlots.legacy));
    expect(await ActiveSlotSignal.read(), slotOf("b"));
  });

  test("at most 5 accounts are signed in at once", () async {
    for (final user in ["a", "b", "c", "d", "e"]) {
      await login(user);
    }
    expect(Auth().canAddAccount, isFalse);

    await expectLater(
        login("f"),
        throwsA(isA<AuthException>()
            .having((e) => e.message, "message", Auth.tooManyAccounts)));

    expect(Settings.getAccount(), "e");
    expect(AccountRegistry.entryOf("f"), isNull);
    expect(store.data.values.where((v) => v.contains("tok-f")), isEmpty);
    await _until(() => server.revocations.isNotEmpty);
    expect(server.revocations.single["token"], "refresh-tok-f");

    // One already signed in signs in again.
    await login("c");
    expect(Settings.getAccount(), "c");
    expect(Auth().signedInAccounts(), hasLength(5));

    await _within(Auth().logoutActive());
    expect(Auth().canAddAccount, isTrue);
    await login("f");
    expect(Settings.getAccount(), "f");
  });

  test("a reset of the secure storage signs every account out", () async {
    await AppInitializer.checkSecureStorage();
    await login("a");
    await login("b", PlatformConfig.smartador);
    final slotB = slotOf("smartador:b");
    store.broken = true;

    await AppInitializer.checkSecureStorage();

    expect(tokenIn(AccountSlots.legacy), isNull);
    expect(tokenIn(slotB), isNull);
    expect(Settings.getCredentialsStored(slot: AccountSlots.legacy), isFalse);
    expect(Settings.getCredentialsStored(slot: slotB), isFalse);

    // The next start.
    store.broken = false;
    await Auth().resetForTest();
    await _within(Auth().init());
    expect(Auth().loggedIn, isFalse);
    expect(Auth().signedInAccounts(), isEmpty);
    expect(await _within(Auth().switchTo("a")), AccountSwitch.signedOut);
  });

  test("the signal names the new slot once the switch tells anyone",
      () async {
    await login("a");
    final file = File("${(await getApplicationDocumentsDirectory()).path}/"
        "${ActiveSlotSignal.fileName}");
    final seen = <(String?, SlotSignal?)>[];
    void record() => seen.add((Settings.getAccount(),
        SlotSignal.fromJson(jsonDecode(file.readAsStringSync()))));
    Auth().addListener(record);
    addTearDown(() => Auth().removeListener(record));

    await login("b", PlatformConfig.smartador);
    final slotB = slotOf("smartador:b");
    expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);

    expect(seen.map((s) => (s.$1, s.$2?.slot)),
        containsAll([("smartador:b", slotB), ("a", AccountSlots.legacy)]));
    for (final (account, signal) in seen) {
      expect(signal?.slot, slotOf(account!), reason: "told while $account is in use");
      expect(signal?.account, account);
    }
  });

  test("a logout never deletes the slot the device controls are told to use",
      () async {
    await login("a");
    // An account that logged out while its slot stayed signalled, as when the
    // app ended before it wrote the next one.
    final slotX = await Settings.registerAccount("x");
    store.putIn(slotX, credentials("tok-x", sub: "x"));
    await Settings.forgetAccount("x");
    await ActiveSlotSignal.write(slotX);

    await Auth().resetForTest();
    await _within(Auth().init());
    await _within(Auth().deletionsForTest);

    expect(tokenIn(slotX), "tok-x");
    expect(Settings.getSlotsToDelete().keys, [slotX]);

    await ActiveSlotSignal.write(AccountSlots.legacy);
    await Auth().resetForTest();
    await _within(Auth().init());
    await _within(Auth().deletionsForTest);

    expect(tokenIn(slotX), isNull);
    expect(Settings.getSlotsToDelete(), isEmpty);
    expect(tokenIn(AccountSlots.legacy), "tok-a");
  });

  test("an account key without an entry reads no slot once others are "
      "recorded", () async {
    await login("a");
    expect(tokenIn(AccountSlots.legacy), "tok-a");
    // A key the registry does not name, as written by a stale engine.
    await Hive.box<String>("settings.box").put("account", "stranger");

    await Auth().resetForTest();
    await _within(Auth().init());

    expect(Settings.activeSlot(), isNull);
    expect(Auth().loggedIn, isFalse);
    expect(tokenIn(AccountSlots.legacy), "tok-a", reason: "a's stays a's");
  });
}
