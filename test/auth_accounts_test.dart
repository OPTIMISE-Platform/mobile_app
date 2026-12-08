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
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/exceptions/auth_exception.dart';
import 'package:mobile_app/live/client_certificate.dart';
import 'package:mobile_app/live/live_values.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/shared/http_client_adapter.dart';
import 'package:mobile_app/shared/secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'fake_auth_server.dart';
import 'fake_backend.dart';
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

final _cancelled = isA<DioException>()
    .having((e) => e.type, "type", DioExceptionType.cancel)
    .having((e) => e.error, "error", isA<AccountChangedException>());

/// Records each request whose cancellation reached the adapter.
class _CancelRecorder implements HttpClientAdapter {
  _CancelRecorder(this.inner);

  final HttpClientAdapter inner;
  final cancelled = <String>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) {
    cancelFuture?.then(
        (_) => cancelled.add("${options.method} ${options.uri.path}"));
    return inner.fetch(options, requestStream, cancelFuture);
  }

  @override
  void close({bool force = false}) => inner.close(force: force);
}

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
    Auth.loginTimeout = const Duration(seconds: 30);
    Auth.tokenRefreshTimeout = const Duration(seconds: 5);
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

  group("the FCM token registered for the account a switch leaves", () {
    const fcmTokens = "/notifications-v2/fcm-tokens";
    late FakeBackend backend;

    List<RequestOptions> deregistrations() =>
        backend.requests.where((r) => r.method == "DELETE").toList();

    setUp(() async {
      backend = FakeBackend()
        ..serveJson("DELETE", "$fcmTokens/fcm-1", 200, null);
      AppHttpClientAdapter.testOverride = backend;
      // Apart from optimise's, so the request shows which platform it went to.
      await Settings.setApiUrl(
          "https://api.smartador.test", PlatformConfig.smartador);
    });

    tearDown(() async {
      for (final hold in backend.holds.values) {
        if (!hold.isCompleted) hold.complete();
      }
      await _within(Auth().fcmDeregistrationsForTest);
      AppHttpClientAdapter.testOverride = null;
      AppState().fcmToken = null;
      Auth.logoutTimeout = const Duration(seconds: 5);
    });

    test("is deregistered at its platform with its access token, without a "
        "request to the auth server", () async {
      await login("a", PlatformConfig.optimise);
      await login("b", PlatformConfig.smartador);
      AppState().fcmToken = "fcm-1";
      final authRequests = server.requests.length;

      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
      await _within(Auth().fcmDeregistrationsForTest);

      final sent = deregistrations().single;
      expect(sent.uri.toString(), "https://api.smartador.test$fcmTokens/fcm-1");
      expect(sent.headers["authorization"], "Bearer tok-b");
      expect(server.requests, hasLength(authRequests));
      expect(await header(), "Bearer tok-a");
    });

    test("is not deregistered with an expired token, which is not refreshed "
        "for it", () async {
      await login("a");
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b", PlatformConfig.smartador);
      AppState().fcmToken = "fcm-1";
      final tokenRequests = server.tokenRequests.length;

      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
      await _within(Auth().fcmDeregistrationsForTest);

      expect(deregistrations(), isEmpty);
      expect(server.tokenRequests, hasLength(tokenRequests));
    });

    test("is deregistered once by a logout, not again by its fallback",
        () async {
      await login("a");
      await login("b", PlatformConfig.smartador);
      AppState().fcmToken = "fcm-1";

      expect(await _within(Auth().logoutActive()), "a");
      await _within(Auth().fcmDeregistrationsForTest);

      expect(deregistrations().single.headers["authorization"], "Bearer tok-b");
    });

    test("is not waited for by the switch", () async {
      Auth.logoutTimeout = const Duration(seconds: 30);
      backend.holds["DELETE $fcmTokens/fcm-1"] = Completer<void>();
      await login("a");
      await login("b", PlatformConfig.smartador);
      AppState().fcmToken = "fcm-1";

      expect(
          await Auth().switchTo("a").timeout(const Duration(seconds: 1)),
          AccountSwitch.switched);
      await _until(() => deregistrations().isNotEmpty);
      expect(deregistrations(), hasLength(1), reason: "sent, not answered");
      expect(await header(), "Bearer tok-a");
    });

    test("is aborted after the logout bound", () async {
      Auth.logoutTimeout = const Duration(milliseconds: 100);
      backend.holds["DELETE $fcmTokens/fcm-1"] = Completer<void>();
      final recorder = _CancelRecorder(backend);
      AppHttpClientAdapter.testOverride = recorder;
      await login("a");
      await login("b", PlatformConfig.smartador);
      AppState().fcmToken = "fcm-1";

      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);

      await _within(Auth().fcmDeregistrationsForTest);
      await _until(() => recorder.cancelled.isNotEmpty);
      expect(recorder.cancelled, ["DELETE $fcmTokens/fcm-1"]);
      expect(backend.holds.values.single.isCompleted, isFalse,
          reason: "ended without an answer");
    });

    test("is deregistered when an added account takes over", () async {
      await login("a", PlatformConfig.optimise);
      AppState().fcmToken = "fcm-1";

      await login("b", PlatformConfig.smartador);
      await _within(Auth().fcmDeregistrationsForTest);

      expect(Settings.getAccount(), "smartador:b");
      final sent = deregistrations().single;
      expect(sent.uri.toString(),
          "${Settings.getApiUrl(PlatformConfig.optimise)}$fcmTokens/fcm-1");
      expect(sent.headers["authorization"], "Bearer tok-a");
    });
  });

  group("a refresh Keycloak refuses for the account in use", () {
    test("falls back to the most recently used other account, and the "
        "refused one stays known, signed out, with its slot", () async {
      await login("a");
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final slotC = slotOf("c");
      final ended = Auth().sessionEnds.first;

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      final end = await _within(ended);

      expect(end.ended.key, "c");
      expect(end.ended.signedIn, isFalse);
      expect(end.inUse?.key, "b");
      expect(Settings.getAccount(), "b");
      expect(Auth().loggedIn, isTrue);
      expect(await header(), "Bearer tok-b");
      expect(AccountRegistry.entryOf("c")?.slot, slotC);
      expect(Settings.getSignedOut(slot: slotC), isTrue);
      expect(Auth().signedInAccounts(), {"a", "b"});
      // Waits for the rest of the cleanup.
      expect(await _within(Auth().switchTo("c")), AccountSwitch.signedOut);
      expect(tokenIn(slotC), isNull);
      await _within(Auth().deletionsForTest);
      expect(Settings.getSlotsToDelete(), isEmpty, reason: "nothing deleted");
      expect(tokenIn(slotOf("a")), "tok-a");
    });

    test("takes an account whose refresh fails, without a second refresh, "
        "when no other is left", () async {
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b");
      refreshes["a"] = () => http.Response("down", 503);
      refreshes["b"] = () => oauthError("invalid_grant");
      final ended = Auth().sessionEnds.first;

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));

      expect((await _within(ended)).inUse?.key, "a");
      expect(Settings.getAccount(), "a");
      expect(Auth().loggedIn, isTrue);
      expect(
          server.tokenRequests.where((r) => r["refresh_token"] == "refresh-tok-a"),
          hasLength(1));
    });

    test("without another signed-in account shows the login screen",
        () async {
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      refreshes["a"] = () => oauthError("invalid_grant");
      final ended = Auth().sessionEnds.first;

      expect(await _within(Auth().getHeaders()), isEmpty);

      final end = await _within(ended);
      expect(end.ended.key, "a");
      expect(end.inUse, isNull);
      expect(Auth().loggedIn, isFalse);
      expect(AccountRegistry.entryOf("a"), isNotNull);
    });

    test("ends within its bounds while requests wait for the refresh and a "
        "switch is asked for", () async {
      await login("a");
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b");
      refreshes["b"] = () => oauthError("invalid_grant");
      server.holdToken = Completer<void>();

      final first = Auth().getHeaders();
      await _until(() => server.tokenRequests.length == 3);
      final second = Auth().getHeaders();
      server.holdToken!.complete();
      await expectLater(_within(first), throwsA(_cancelled));
      final switched = Auth().switchTo("a");

      await expectLater(_within(second), throwsA(_cancelled));
      expect(await _within(switched), AccountSwitch.switched);
      expect(Settings.getAccount(), "a");
      expect(await header(), "Bearer tok-a");
    });

    test("forgets its live certificate before another account takes over, "
        "and unmounts its tabs until then", () async {
      await login("a");
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final certificate = [
        ClientCertificates.keyKeyOf("c"),
        ClientCertificates.certKeyOf("c"),
      ];
      for (final key in certificate) {
        store.data[key] = "pem";
      }
      // The fallback stops at b's refresh.
      final heldB = Completer<void>();
      addTearDown(() => heldB.isCompleted ? null : heldB.complete());
      final answer = server.onToken!;
      server.onToken = (form) async {
        if (form["refresh_token"] == "refresh-tok-b") await heldB.future;
        return answer(form);
      };
      final seen = <bool>[];
      void record() => seen.add(Auth().fallingBack);
      Auth().addListener(record);
      addTearDown(() => Auth().removeListener(record));

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      expect(Auth().fallingBack, isTrue);
      await _until(() => server.tokenRequests
          .any((r) => r["refresh_token"] == "refresh-tok-b"));

      expect(Settings.getAccount(), "c", reason: "not switched yet");
      expect(store.data.keys, isNot(contains(anyOf(certificate))));
      expect(Auth().fallingBack, isTrue);
      heldB.complete();
      await _within(Auth().fallbacksForTest);

      expect(Settings.getAccount(), "b");
      expect(Auth().fallingBack, isFalse);
      expect(seen.first, isTrue);
      expect(seen.last, isFalse);
    });

    test("ends at its bound with the login screen, and a switch it no "
        "longer wants does not happen", () async {
      Auth.loginTimeout = const Duration(milliseconds: 300);
      Auth.tokenRefreshTimeout = const Duration(seconds: 2);
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final heldB = Completer<void>();
      addTearDown(() => heldB.isCompleted ? null : heldB.complete());
      final answer = server.onToken!;
      server.onToken = (form) async {
        if (form["refresh_token"] == "refresh-tok-b") await heldB.future;
        return answer(form);
      };
      final ended = Auth().sessionEnds.first;

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      final end = await _within(ended);

      expect(end.ended.key, "c");
      expect(end.inUse, isNull);
      expect(Auth().loggedIn, isFalse);
      expect(Auth().fallingBack, isFalse);
      expect(AccountRegistry.entryOf("c"), isNotNull);
      // b's refresh answers now, after the bound.
      heldB.complete();
      await _within(Auth().fallbacksForTest);
      expect(Settings.getAccount(), "c");
      expect(Auth().loggedIn, isFalse);
    });

    test("does not keep a login waiting past the login bound", () async {
      Auth.loginTimeout = const Duration(milliseconds: 400);
      Auth.tokenRefreshTimeout = const Duration(seconds: 1);
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final heldB = Completer<void>();
      addTearDown(() => heldB.isCompleted ? null : heldB.complete());
      final answer = server.onToken!;
      server.onToken = (form) async {
        if (form["refresh_token"] == "refresh-tok-b") await heldB.future;
        return answer(form);
      };

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      await _until(() => server.tokenRequests
          .any((r) => r["refresh_token"] == "refresh-tok-b"));
      await login("d");

      expect(Settings.getAccount(), "d");
      expect(Auth().loggedIn, isTrue);
      expect(await header(), "Bearer tok-d");
    });

    test("past its bound leaves the account lock at once, also with more "
        "accounts whose refresh hangs", () async {
      Auth.loginTimeout = const Duration(milliseconds: 300);
      for (final user in ["a", "b", "c"]) {
        grants[user] = () => _expiredTokens("tok-$user", user);
        await login(user);
      }
      refreshes["c"] = () => oauthError("invalid_grant");
      // a's and b's refreshes answer only after the test.
      final held = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());
      final answer = server.onToken!;
      server.onToken = (form) async {
        final token = form["refresh_token"];
        if (token == "refresh-tok-a" || token == "refresh-tok-b") {
          await held.future;
        }
        return answer(form);
      };
      final ended = Auth().sessionEnds.first;

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      expect((await _within(ended)).inUse, isNull);
      expect(Auth().loggedIn, isFalse);

      // From the login screen, while b's refresh still hangs.
      await Auth()
          .login("d", "pw")
          .timeout(const Duration(seconds: 1));
      expect(Settings.getAccount(), "d");
      expect(
          server.tokenRequests.where((r) => r["refresh_token"] == "refresh-tok-a"),
          isEmpty,
          reason: "no candidate after the bound");
    });

    test("past its bound while a switch is about to commit does not switch",
        () async {
      Auth.loginTimeout = const Duration(milliseconds: 300);
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final commit = Completer<void>();
      final reached = Completer<void>();
      Auth.beforeSwitchCommitForTest = () async {
        if (!reached.isCompleted) reached.complete();
        await commit.future;
      };
      addTearDown(() => Auth.beforeSwitchCommitForTest = null);
      final ends = <SessionEnd>[];
      final subscription = Auth().sessionEnds.listen(ends.add);
      addTearDown(subscription.cancel);
      final epoch = AccountEpoch.current;

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      await _within(reached.future);
      await _until(() => !Auth().loggedIn);
      final atBound = AccountEpoch.current;
      commit.complete();
      await _within(Auth().fallbacksForTest);
      await pumpEventQueue();

      expect(Settings.getAccount(), "c");
      expect(Auth().loggedIn, isFalse);
      expect(AccountEpoch.current, atBound, reason: "no commit after the bound");
      expect(atBound, greaterThan(epoch));
      expect(ends.map((e) => (e.ended.key, e.inUse)), [("c", null)]);
    });

    test("leaves the account in use to a switch that took over meanwhile",
        () async {
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final heldA = Completer<void>();
      final answer = server.onToken!;
      server.onToken = (form) async {
        if (form["refresh_token"] == "refresh-tok-a") await heldA.future;
        return answer(form);
      };
      var ends = 0;
      final subscription = Auth().sessionEnds.listen((_) => ends++);
      addTearDown(subscription.cancel);

      // Holds the account lock while it refreshes a.
      final switching = Auth().switchTo("a");
      await _until(() => server.tokenRequests
          .any((r) => r["refresh_token"] == "refresh-tok-a"));
      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      heldA.complete();
      expect(await _within(switching), AccountSwitch.switched);
      final epoch = AccountEpoch.current;
      await _within(Auth().fallbacksForTest);
      await pumpEventQueue();

      expect(AccountEpoch.current, epoch, reason: "no second switch");
      expect(ends, 0);
      expect(Settings.getAccount(), "a");
      expect(await header(), "Bearer refreshed-a");
      expect(Auth().accounts.map((a) => (a.key, a.signedIn)),
          containsAll([("b", true), ("c", false)]));
    });
  });

  group("the outage mark", () {
    test("goes with a switch to another platform and stays with one on the "
        "same", () async {
      await login("a");
      await login("c");
      await login("b", PlatformConfig.smartador);
      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
      ApiAvailableService.setUnreachableForTest(true);

      expect(await _within(Auth().switchTo("c")), AccountSwitch.switched);
      expect(ApiAvailableService.isPlatformUnreachable, isTrue);

      expect(await _within(Auth().switchTo("smartador:b")),
          AccountSwitch.switched);
      expect(ApiAvailableService.isPlatformUnreachable, isFalse);
    });

    test("goes with the fallback of a logout to another platform, whatever "
        "the login choice", () async {
      await login("a");
      await login("b", PlatformConfig.smartador);
      await Settings.setLoginPlatform(PlatformConfig.optimise);
      ApiAvailableService.setUnreachableForTest(true);

      expect(await _within(Auth().logoutActive()), "a");

      expect(ApiAvailableService.isPlatformUnreachable, isFalse);
    });

    test("stays with the fallback of a logout on the same platform, whatever "
        "the login choice", () async {
      await login("a");
      await login("c");
      await Settings.setLoginPlatform(PlatformConfig.smartador);
      ApiAvailableService.setUnreachableForTest(true);

      expect(await _within(Auth().logoutActive()), "a");

      expect(ApiAvailableService.isPlatformUnreachable, isTrue);
    });

    test("goes with the fallback of a logout to an account whose refresh "
        "failed, on another platform, whatever the login choice", () async {
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b", PlatformConfig.smartador);
      await login("a", PlatformConfig.optimise);
      refreshes["b"] = () => http.Response("down", 503);
      await Settings.setLoginPlatform(PlatformConfig.smartador);
      ApiAvailableService.setUnreachableForTest(true);

      expect(await _within(Auth().logoutActive()), "smartador:b");

      expect(server.tokenRequests.where((r) => r["refresh_token"] == "refresh-tok-b"),
          hasLength(1),
          reason: "refused first, then taken without a refresh");
      expect(ApiAvailableService.isPlatformUnreachable, isFalse);
    });

    for (final (login: loginPlatform, dropped: dropped) in [
      (login: PlatformConfig.optimise, dropped: true),
      (login: PlatformConfig.smartador, dropped: false),
    ]) {
      final verb = dropped ? "goes" : "stays";
      test("$verb with the last logout when the login screen shows "
          "${loginPlatform.id}", () async {
        await login("b", PlatformConfig.smartador);
        await Settings.setLoginPlatform(loginPlatform);
        ApiAvailableService.setUnreachableForTest(true);

        expect(await _within(Auth().logoutActive()), isNull);

        expect(Auth().loggedIn, isFalse);
        expect(ApiAvailableService.isPlatformUnreachable, !dropped);
      });

      test("$verb with a refused session of the last account when the login "
          "screen shows ${loginPlatform.id}", () async {
        await login("b", PlatformConfig.smartador);
        await Settings.setLoginPlatform(loginPlatform);
        ApiAvailableService.setUnreachableForTest(true);

        await _within(Auth().onLogoutForTest());

        expect(Auth().loggedIn, isFalse);
        expect(ApiAvailableService.isPlatformUnreachable, !dropped);
      });
    }

    test("goes with the fallback after a refused session to another "
        "platform, and stays with one on the same", () async {
      await login("b", PlatformConfig.smartador);
      await login("c", PlatformConfig.optimise);
      await login("a", PlatformConfig.optimise);
      ApiAvailableService.setUnreachableForTest(true);

      await _within(Auth().onLogoutForTest());
      expect(Settings.getAccount(), "c");
      expect(ApiAvailableService.isPlatformUnreachable, isTrue);

      await _within(Auth().onLogoutForTest());
      expect(Settings.getAccount(), "smartador:b");
      expect(ApiAvailableService.isPlatformUnreachable, isFalse);
    });
  });

  group("live values", () {
    test("a switch keeps the client certificates of the accounts still "
        "signed in, a logout deletes only its own", () async {
      await login("a");
      await login("b", PlatformConfig.smartador);
      final keys = {
        for (final account in ["a", "smartador:b"])
          account: [
            ClientCertificates.keyKeyOf(account),
            ClientCertificates.certKeyOf(account)
          ],
      };
      for (final key in keys.values.expand((k) => k)) {
        store.data[key] = "pem";
      }

      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
      expect(await _within(Auth().switchTo("smartador:b")),
          AccountSwitch.switched);
      expect(store.data.keys, containsAll(keys.values.expand((k) => k)));

      expect(await _within(Auth().logoutActive()), "a");
      await _within(Auth().deletionsForTest);

      expect(store.data.keys, containsAll(keys["a"]!));
      for (final key in keys["smartador:b"]!) {
        expect(store.data.keys, isNot(contains(key)));
      }
    });

    test("the end of a fallback at its bound closes a connection set up "
        "meanwhile", () async {
      AppHttpClientAdapter.testOverride = FakeBackend();
      LiveValues.cloudBrokerUrl = () => "ssl://broker.test:28888";
      addTearDown(() {
        LiveValues.cloudBrokerUrl = () => null;
        AppHttpClientAdapter.testOverride = null;
      });
      Auth.loginTimeout = const Duration(milliseconds: 300);
      grants["b"] = () => _expiredTokens("tok-b", "b");
      await login("b");
      grants["c"] = () => _expiredTokens("tok-c", "c");
      await login("c");
      refreshes["c"] = () => oauthError("invalid_grant");
      final held = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());
      final answer = server.onToken!;
      server.onToken = (form) async {
        if (form["refresh_token"] == "refresh-tok-b") await held.future;
        return answer(form);
      };
      final ended = Auth().sessionEnds.first;

      await expectLater(_within(Auth().getHeaders()), throwsA(_cancelled));
      final handle = LiveValues.instance.watch(DeviceInstance("d1", "d1-local",
          "d1", null, "type-1", false, "owner", "d1",
          DeviceConnectionStatus.online));
      addTearDown(handle.release);
      expect(LiveValues.instance.hasConnection(LiveValues.cloudRoute), isTrue);

      await _within(ended);
      expect(LiveValues.instance.hasConnection(LiveValues.cloudRoute), isFalse);
    });

    test("a switch closes the connections of the account it leaves",
        () async {
      // The certificate request answers 404, so nothing connects.
      AppHttpClientAdapter.testOverride = FakeBackend();
      LiveValues.cloudBrokerUrl = () => "ssl://broker.test:28888";
      addTearDown(() {
        LiveValues.cloudBrokerUrl = () => null;
        AppHttpClientAdapter.testOverride = null;
      });
      await login("a");
      await login("b", PlatformConfig.smartador);
      final handle = LiveValues.instance.watch(DeviceInstance("d1", "d1-local",
          "d1", null, "type-1", false, "owner", "d1",
          DeviceConnectionStatus.online));
      addTearDown(handle.release);
      expect(LiveValues.instance.hasConnection(LiveValues.cloudRoute), isTrue);

      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);

      expect(LiveValues.instance.hasConnection(LiveValues.cloudRoute), isFalse);
    });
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
