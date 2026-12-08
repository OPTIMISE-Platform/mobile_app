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

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_app/app_initializer.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/live/client_certificate.dart';
import 'package:mobile_app/models/function.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/shared/http_client_adapter.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/shared/secure_storage.dart';
import 'package:oauth2/oauth2.dart' as oauth2;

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

String _subOf(String token) => token.split("-").last;

const _smartadorApi = "https://api-smartador.test";

final _cancelled = isA<DioException>()
    .having((e) => e.type, "type", DioExceptionType.cancel)
    .having((e) => e.error, "error", isA<AccountChangedException>());

void main() {
  late FakeAuthServer server;
  late SecureStore store;
  late Directory storageDir;
  late Map<String, http.Response Function()> grants;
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
    store = SecureStore()..install();
    LegacyIdentityStore().install();
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
    storageDir = await Directory.systemTemp.createTemp("auth_races");
    AppInitializer.secureStorageFile =
        () async => File("${storageDir.path}/FlutterSecureStorage.xml");
    await Settings.clear();
    await pinTestServers();
    await Settings.setApiUrl(_smartadorApi, PlatformConfig.smartador);
    await ActiveSlotSignal.write(AccountSlots.legacy);
  });

  tearDown(() async {
    final held = server.holdToken;
    if (held != null && !held.isCompleted) held.complete();
    await pumpEventQueue();
    await _within(Auth().deletionsForTest);
    AppHttpClientAdapter.testOverride = null;
    FakeAuthServer.uninstall();
    LegacyIdentityStore.uninstall();
    Auth.serverAvailableOverride = null;
    Auth.loginTimeout = const Duration(seconds: 30);
    Auth.tokenRefreshTimeout = const Duration(seconds: 5);
    await Auth().resetForTest();
    ApiAvailableService.resetForTest();
    SecureStorageHealth.resetForTest();
    resetAppStateForGolden();
    await storageDir.delete(recursive: true);
    await Settings.clear();
    await pinTestServers();
    await Settings.setAccount("test-account", slot: AccountSlots.legacy);
  });

  test("a switch during the start's read of the credentials ends, and the "
      "start with it", () async {
    await login("a");
    await login("b", PlatformConfig.smartador);
    expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);

    // The next start, and a switch while it reads the credentials.
    await Auth().resetForTest();
    final started = Auth().init();
    final switched = Auth().switchTo("smartador:b");

    expect(await _within(switched), AccountSwitch.switched);
    await _within(started);
    expect(Auth().isInitialized, isTrue);
    expect(Settings.getAccount(), "smartador:b");
    expect(Auth().loggedIn, isTrue);
    expect(await header(), "Bearer tok-b");
    // Nothing is left holding a lock.
    expect(await _within(Auth().logoutActive()), "a");
  });

  test("a presumed start that re-keys its slot while a live certificate is "
      "fetched ends, and the certificate is forgotten after", () async {
    final device = ClientCertificates.device;
    final headers = ClientCertificates.headers;
    addTearDown(() {
      ClientCertificates.device = device;
      ClientCertificates.headers = headers;
    });
    AppHttpClientAdapter.testOverride = FakeBackend();
    // Credentials of b on the slot of a, as a kill left them in a version
    // from before slots.
    await Settings.setAccount("a", slot: AccountSlots.legacy);
    store.putIn(AccountSlots.legacy, credentials("tok-b", sub: "b"));
    await Settings.setCredentialsStored(true, slot: AccountSlots.legacy);
    store.data[ClientCertificates.certKeyOf("a")] = "cert-of-a";
    await Auth().resetForTest();
    ClientCertificates.device = () async => ("acme", "phone");
    var asked = false;
    ClientCertificates.headers = () {
      asked = true;
      return Auth().getHeaders();
    };
    Auth().presumeSession();
    expect(Auth().presumed, isTrue);
    // Holds the lock of the certificates while it waits for the headers.
    final certificate = ClientCertificates.current();
    await _until(() => asked);

    await _within(Auth().init());

    expect(Settings.getAccount(), "b");
    expect(Auth().loggedIn, isTrue);
    expect(await _within(certificate), isNull);
    await _until(() => !Settings.getAccountWipePending());
    expect(Settings.getAccountWipePending(), isFalse);
    expect(store.data[ClientCertificates.certKeyOf("a")], isNull);
  });

  group("a login", () {
    test("that adds an account holds nothing the requests of the account in "
        "use wait for", () async {
      await login("a");
      server.holdToken = Completer<void>();
      final adding = login("b", PlatformConfig.smartador);
      await _until(() => server.tokenRequests.length == 2);

      final headers = await Auth()
          .getHeaders()
          .timeout(const Duration(seconds: 1));

      expect(headers["authorization"], "Bearer tok-a");
      server.holdToken!.complete();
      await adding;
      expect(Settings.getAccount(), "smartador:b");
    });

    test("started signed out signs in the user entered, also when a switch "
        "to another account came first", () async {
      await login("a");
      await login("b", PlatformConfig.smartador);
      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
      // As after a start: b's credentials are not read yet.
      await Auth().resetForTest();
      await _within(Auth().init());
      // Keycloak ended a's session while b's could not be read: the login
      // screen shows instead of b.
      store.readFails = true;
      await _within(Auth().onLogoutForTest());
      store.readFails = false;
      expect(Auth().loggedIn, isFalse);
      expect(Settings.getAccount(), "a");
      // Forgets what was discovered, so the login asks again and waits.
      await Auth().selectPlatform(PlatformConfig.optimise);
      final discoveries = server.discoveries;
      server.holdDiscovery = Completer<void>();

      final entered = Auth().login("x", "pw");
      await _until(() => server.discoveries > discoveries);
      expect(await _within(Auth().switchTo("smartador:b")),
          AccountSwitch.switched);
      server.holdDiscovery!.complete();
      await _within(entered);

      expect(Settings.getAccount(), "x");
      expect(Auth().loggedIn, isTrue);
      expect(await header(), "Bearer tok-x");
      expect(Auth().signedInAccounts(), {"smartador:b", "x"});
    });
  });

  group("a request", () {
    test("whose headers were taken before an added account took over is "
        "cancelled, not sent to the new platform", () async {
      final backend = FakeBackend();
      AppHttpClientAdapter.testOverride = backend;
      await login("a");
      server.holdToken = Completer<void>();
      final adding = login("b", PlatformConfig.smartador);
      await _until(() => server.tokenRequests.length == 2);
      // A request of a's screen: the headers first, the URL later.
      final headers = await _within(Auth().getHeaders());
      server.holdToken!.complete();
      await adding;
      final url = "${Settings.getApiUrl()}/device-repository/devices";
      expect(url, startsWith(_smartadorApi));

      final dio = await DioFactory.create(DioConfig.standard);
      await expectLater(
          dio.get<dynamic>(url, options: Options(headers: headers)),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);
    });

    test("whose refresh would go to another host than the auth server of its "
        "platform is not sent, and the session stays", () async {
      await login("a");
      final foreign = Uri.parse("https://auth-elsewhere.test/token");
      store.putIn(
          AccountSlots.legacy,
          oauth2.Credentials("stale",
              refreshToken: "refresh-stale",
              idToken: jwt({"sub": "a"}),
              tokenEndpoint: foreign,
              expiration: DateTime.now().subtract(const Duration(minutes: 1))));
      await Auth().resetForTest();
      await _within(Auth().init());
      final sent = server.requests.length;

      expect(await _within(Auth().getHeaders()), isEmpty);

      expect(server.requests.skip(sent).where((r) => r.url.host == foreign.host),
          isEmpty);
      expect(Auth().loggedIn, isTrue);
      expect(tokenIn(AccountSlots.legacy), "stale");
    });

    test("of a session that ended gets no token from what is still stored",
        () async {
      await login("a");
      final cleanup = Auth().onLogoutForTest();

      expect(await _within(Auth().getToken()), isEmpty);
      await _within(cleanup);
    });

    test("of a revocation at another host than the auth server is not sent",
        () async {
      await login("a");
      // The discovery now names endpoints on another host than it asks.
      await Settings.setKeycloakUrl(
          "https://auth-moved.test", PlatformConfig.optimise);

      await _within(Auth().logoutActive());

      expect(server.revocations, isEmpty);
      expect(Auth().loggedIn, isFalse);
    });
  });

  group("a logout with a fallback", () {
    test("records the account as signed out and to be deleted before the "
        "fallback's refresh", () async {
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      await login("b");
      final slotB = slotOf("b");
      final seen = <(bool, String?, AccountEntry?)>[];
      refreshes["a"] = () {
        seen.add((
          Settings.getSignedOut(slot: slotB),
          Settings.getSlotsToDelete()[slotB],
          AccountRegistry.entryOf("b"),
        ));
        return tokens("refreshed-a", sub: "a");
      };

      expect(await _within(Auth().logoutActive()), "a");

      expect(seen, [(true, "b", null)]);
    });

    test("hands out no headers of the logged-out account while it runs",
        () async {
      final backend = FakeBackend();
      AppHttpClientAdapter.testOverride = backend;
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      await login("b");
      final taken = await header();
      server.holdToken = Completer<void>();
      final sent = server.tokenRequests.length;
      final logout = Auth().logoutActive();
      // The fallback refreshes a's token; b is still the key in use.
      await _until(() => server.tokenRequests.length > sent);
      expect(Settings.getAccount(), "b");

      await expectLater(
          Auth().getHeaders().timeout(const Duration(seconds: 1)),
          throwsA(_cancelled));
      expect(Auth().tokenValid, isFalse);
      // Nor does b's token go out with headers taken before the logout.
      expect(taken, "Bearer tok-b");
      final dio = await DioFactory.create(DioConfig.standard);
      await expectLater(
          dio.get<dynamic>("https://localhost/x",
              options: Options(headers: {"authorization": taken})),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);

      server.holdToken!.complete();
      expect(await _within(logout), "a");
      expect(await header(), "Bearer refreshed-a");
    });

    test("that the app did not outlive past the switch leaves the account "
        "forgotten, and a new slot when it signs in again", () async {
      await login("a");
      await login("b");
      final slotB = slotOf("b");
      // What the logout of b leaves when the app ends after the fallback's
      // switch, before anything else.
      await Settings.recordLogout("b", slotB);
      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);

      await Auth().resetForTest();
      await _within(Auth().init());
      await _within(Auth().deletionsForTest);

      expect(Settings.getAccount(), "a");
      expect(Auth().accounts.map((a) => a.key), ["a"]);
      expect(Settings.getSlotsToDelete(), isEmpty);
      expect(tokenIn(slotB), isNull);

      await login("b");
      expect(slotOf("b"), isNot(slotB));
      expect(tokenIn(slotOf("b")), "tok-b");
    });

    test("that the app did not outlive goes on at the next start with the "
        "most recently used account and deletes the logged-out one", () async {
      await login("a");
      await login("c");
      await login("b");
      final slotB = slotOf("b");
      // What the logout of b leaves when the app ends during its fallback.
      await Settings.recordLogout("b", slotB);

      await Auth().resetForTest();
      Auth().presumeSession();
      expect(Auth().presumed, isFalse);
      await _within(Auth().init());

      expect(Settings.getAccount(), "c");
      expect(Auth().loggedIn, isTrue);
      expect(await header(), "Bearer tok-c");
      expect(await ActiveSlotSignal.read(), slotOf("c"));
      expect(AccountRegistry.entryOf("b"), isNull);
      await _within(Auth().deletionsForTest);
      expect(tokenIn(slotB), isNull);
      expect(Settings.getSlotsToDelete(), isEmpty);
      expect(tokenIn(slotOf("a")), "tok-a");
    });

    test("of the last account that the app did not outlive shows the login "
        "screen at the next start and deletes it", () async {
      await login("a");
      await Settings.recordLogout("a", slotOf("a"));

      await Auth().resetForTest();
      await _within(Auth().init());

      expect(Auth().loggedIn, isFalse);
      expect(Settings.activeSlot(), isNull);
      expect(AccountRegistry.entries, isEmpty);
      expect(await ActiveSlotSignal.read(), isNull);
      await _within(Auth().deletionsForTest);
      expect(tokenIn(AccountSlots.legacy), isNull);
      expect(Settings.getSlotsToDelete(), isEmpty);
    });

    test("is no part of an account Keycloak signed out: at the next start "
        "another signed-in account takes over and it stays known", () async {
      await login("a");
      await login("b");
      // Keycloak ended b's session, and the app ended before its fallback.
      await Settings.setSignedOut(true, slot: slotOf("b"));
      store.data.remove(Auth.credentialsKeyOf(slotOf("b")));
      await Settings.setCredentialsStored(false, slot: slotOf("b"));

      await Auth().resetForTest();
      await _within(Auth().init());

      expect(Settings.getAccount(), "a");
      expect(Auth().loggedIn, isTrue);
      expect(await header(), "Bearer tok-a");
      expect(Auth().accounts.map((a) => (a.key, a.signedIn)),
          containsAll([("a", true), ("b", false)]));
      expect(Settings.getSlotsToDelete(), isEmpty);
    });
  });

  group("a switch", () {
    final device = ClientCertificates.device;
    tearDown(() => ClientCertificates.device = device);

    /// Holds the lock of the live certificates, which a cleanup takes, until
    /// the result completes.
    Completer<void> holdCertificates() {
      final held = Completer<void>();
      ClientCertificates.device = () async {
        await held.future;
        throw StateError("no device");
      };
      unawaited(ClientCertificates.current());
      return held;
    }

    test("waits for the cleanup of the session that ended", () async {
      await login("a");
      await login("b");
      final held = holdCertificates();
      final cleanup = Auth().onLogoutForTest();

      var done = false;
      final switched = Auth().switchTo("a").whenComplete(() => done = true);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(done, isFalse);

      held.complete();
      expect(await _within(switched), AccountSwitch.switched);
      await _within(cleanup);
      expect(Settings.getAccount(), "a");
      expect(await header(), "Bearer tok-a");
    });

    test("past a cleanup that runs on leaves that cleanup to its own account",
        () async {
      final backend = FakeBackend();
      AppHttpClientAdapter.testOverride = backend;
      await login("a");
      await login("b");
      final slotA = slotOf("a");
      final slotB = slotOf("b");
      // One cached answer in each account's HTTP cache.
      const path = "/race-cache";
      backend.serveJson("GET", path, 200, {"v": 1});
      for (final slot in [slotA, slotB]) {
        final dio = await DioFactory.create(DioConfig.cached365, slot: slot);
        await dio.get<dynamic>("https://localhost$path");
      }
      backend.stopServing("GET", path);

      Auth.loginTimeout = const Duration(milliseconds: 200);
      final held = holdCertificates();
      final cleanup = Auth().onLogoutForTest();
      expect(await _within(Auth().switchTo("a")), AccountSwitch.switched);
      AppState().platformFunctions["f"] = PlatformFunction("f", "f", "c", "f");
      held.complete();
      await _within(cleanup);

      expect(AppState().platformFunctions, contains("f"),
          reason: "a's state is not reset by b's cleanup");
      final cachedA = await DioFactory.create(DioConfig.cached365, slot: slotA);
      expect((await cachedA.get<dynamic>("https://localhost$path")).data,
          {"v": 1});
      final cachedB = await DioFactory.create(DioConfig.cached365, slot: slotB);
      await expectLater(cachedB.get<dynamic>("https://localhost$path"),
          throwsA(isA<DioException>()));
    });

    test("whose refresh runs past its bound stays on the account in use and "
        "keeps the target signed in", () async {
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      await login("b", PlatformConfig.smartador);
      Auth.tokenRefreshTimeout = const Duration(milliseconds: 100);
      server.holdToken = Completer<void>();

      expect(await _within(Auth().switchTo("a")), AccountSwitch.unreachable);

      expect(Settings.getAccount(), "smartador:b");
      expect(Auth().loggedIn, isTrue);
      expect(Auth().signedInAccounts(), {"a", "smartador:b"});
      expect(tokenIn(slotOf("a")), "tok-a");
      server.holdToken!.complete();
      expect(await header(), "Bearer tok-b");
    });

    test("whose refresh fails otherwise stays as well", () async {
      grants["a"] = () => _expiredTokens("tok-a", "a");
      await login("a");
      await login("b", PlatformConfig.smartador);
      refreshes["a"] = () => http.Response("", 503);

      expect(await _within(Auth().switchTo("a")), AccountSwitch.unreachable);
      expect(Settings.getAccount(), "smartador:b");
      expect(Auth().signedInAccounts(), {"a", "smartador:b"});
    });
  });

  test("the deletion of a logged-out slot keeps the live certificate of the "
      "same account signed in again on another slot", () async {
    final device = ClientCertificates.device;
    addTearDown(() => ClientCertificates.device = device);
    await login("a");
    await login("b");
    final oldSlot = slotOf("b");
    final held = Completer<void>();
    ClientCertificates.device = () async {
      await held.future;
      throw StateError("no device");
    };
    unawaited(ClientCertificates.current());

    expect(await _within(Auth().logoutActive()), "a");
    // b signs in again, on a new slot, and has a certificate there.
    await login("b");
    expect(slotOf("b"), isNot(oldSlot));
    store.data[ClientCertificates.certKeyOf("b")] = "cert-of-b";
    held.complete();
    await _within(Auth().deletionsForTest);

    expect(tokenIn(oldSlot), isNull);
    expect(store.data[ClientCertificates.certKeyOf("b")], "cert-of-b");
  });
}
