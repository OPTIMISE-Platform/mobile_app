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

import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:http/http.dart' as http;
import 'package:mobile_app/app_initializer.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/live/client_certificate.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/shared/http_client_adapter.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/shared/secure_storage.dart';
import 'package:oauth2/oauth2.dart' as oauth2;
import 'package:path_provider/path_provider.dart';

import 'fake_auth_server.dart';
import 'fake_backend.dart';
import 'golden_helper.dart';

Future<T> _within<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 5));

const _smartadorApi = "https://api-smartador.test";

String _subOf(String token) => token.split("-").last;

/// The Android device controls run in an engine of their own, whose copy of
/// the settings is stale: the app may have added and switched accounts since.
void main() {
  late FakeAuthServer server;
  late SecureStore store;
  late Directory storageDir;
  late Map<String, http.Response Function()> refreshes;
  late Box<String> box;

  /// The engine's settings: what the app had stored while only "a" was
  /// signed in, with a stale signed-out mark on the slot "b" now holds.
  late Map<dynamic, String> stale;
  late String slotB;

  Future<String?> header() async =>
      (await _within(Auth().getHeaders()))["authorization"];

  /// What the engine does on its start and before each call.
  Future<void> startEngine() async {
    await Auth().resetForTest();
    await box.clear();
    await box.putAll(stale);
    await _within(Auth().follow((await ActiveSlotSignal.readSignal())!));
    await _within(Auth().init());
  }

  Map<dynamic, String> settingsNow() => Map.of(box.toMap());

  setUpAll(() async {
    await setUpGoldenEnvironment();
    AccountDb.skipDatabasesForTest = true;
  });

  tearDownAll(() => AccountDb.skipDatabasesForTest = false);

  setUp(() async {
    refreshes = {};
    server = FakeAuthServer()..install();
    server.onToken = (form) async {
      if (form["grant_type"] == "password") {
        final user = form["username"]!;
        return tokens("tok-$user", sub: user);
      }
      final sub = _subOf(form["refresh_token"]!);
      return refreshes[sub]?.call() ?? tokens("refreshed-$sub", sub: sub);
    };
    store = SecureStore()..install();
    LegacyIdentityStore().install();
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
    storageDir = await Directory.systemTemp.createTemp("controls_engine");
    AppInitializer.secureStorageFile =
        () async => File("${storageDir.path}/FlutterSecureStorage.xml");
    await Settings.clear();
    await pinTestServers();
    await Settings.setApiUrl("https://api-before.test", PlatformConfig.smartador);
    await ActiveSlotSignal.write(AccountSlots.legacy);
    box = Hive.box<String>('settings.box');

    // The app: "a" signs in, the engine last saw that; then the API of the
    // other platform is changed and "b" there is added and in use.
    await _within(Auth().login("a", "pw"));
    stale = settingsNow();
    await Settings.setApiUrl(_smartadorApi, PlatformConfig.smartador);
    await _within(Auth().login("b", "pw", platform: PlatformConfig.smartador));
    slotB = AccountRegistry.entryOf("smartador:b")!.slot;
    stale[AccountSlots.signedOutMark(slotB)] = "true";
  });

  tearDown(() async {
    AppHttpClientAdapter.testOverride = null;
    FakeAuthServer.uninstall();
    LegacyIdentityStore.uninstall();
    Auth.serverAvailableOverride = null;
    await Auth().resetForTest();
    ApiAvailableService.resetForTest();
    SecureStorageHealth.resetForTest();
    await storageDir.delete(recursive: true);
    await Settings.clear();
    await pinTestServers();
    await Settings.setAccount("test-account", slot: AccountSlots.legacy);
  });

  test("the signal names the slot, account, platform and servers in use",
      () async {
    final docs = (await getApplicationDocumentsDirectory()).path;
    final content = File("$docs/${ActiveSlotSignal.fileName}").readAsStringSync();

    expect(jsonDecode(content), {
      "slot": slotB,
      "account": "smartador:b",
      "platform": PlatformConfig.smartador.id,
      "api": _smartadorApi,
      "auth": "https://localhost",
    });
  });

  test("the engine uses the account, platform and API the signal names, and "
      "writes nothing", () async {
    final backend = FakeBackend();
    AppHttpClientAdapter.testOverride = backend;
    backend.serveJson("GET", "/devices", 200, []);

    await startEngine();

    expect(Settings.getAccount(), "smartador:b");
    expect(Settings.activeSlot(), slotB);
    expect(Settings.getPlatform(), same(PlatformConfig.smartador));
    expect(Settings.getApiUrl(), _smartadorApi);
    expect(Auth.sessionPlatform, same(PlatformConfig.smartador));
    expect(Auth().loggedIn, isTrue);
    final headers = await _within(Auth().getHeaders());
    expect(headers["authorization"], "Bearer tok-b");
    // A cloud command of the controls: its URL and token belong together.
    final dio = await DioFactory.create(DioConfig.standard);
    await dio.get<dynamic>("${Settings.getApiUrl()}/devices",
        options: Options(headers: headers));
    expect(backend.requests.single.uri.host, "api-smartador.test");
    expect(settingsNow(), stale);
  });

  test("the engine writes no account records", () async {
    await startEngine();

    await expectLater(Settings.setAccount("a"), throwsStateError);
    await expectLater(Settings.registerAccount("c"), throwsStateError);
    await expectLater(Settings.forgetAccount("a"), throwsStateError);
    await expectLater(Settings.recordLogout("a", AccountSlots.legacy),
        throwsStateError);
    await expectLater(Settings.setSignedOut(true, slot: slotB), throwsStateError);
    expect(settingsNow(), stale);
  });

  /// Stores credentials of "b" that need a refresh, and b's certificate.
  Map<String, String> storeExpiredB() {
    store.putIn(
        slotB,
        oauth2.Credentials("old-b",
            refreshToken: "refresh-old-b",
            idToken: jwt({"sub": "b"}),
            tokenEndpoint: tokenEndpoint,
            expiration: DateTime.now().subtract(const Duration(minutes: 1))));
    store.data[ClientCertificates.certKeyOf("smartador:b")] = "cert-of-b";
    return Map.of(store.data);
  }

  test("a refresh in the engine stores the new credentials in the slot it "
      "follows, and nothing else", () async {
    final stored = storeExpiredB();
    await startEngine();

    expect(await header(), "Bearer refreshed-b");
    await pumpEventQueue();
    expect(store.storedIn(slotB)!.accessToken, "refreshed-b");
    expect(store.storedIn(slotB)!.refreshToken, "refresh-refreshed-b");
    final credentialsKey = Auth.credentialsKeyOf(slotB);
    expect({...store.data}..remove(credentialsKey),
        {...stored}..remove(credentialsKey));
    expect(settingsNow(), stale);
  });

  test("a refresh in the engine stores nothing once the app signals another "
      "account", () async {
    final stored = storeExpiredB();
    await startEngine();
    // The app switched to a after this call of the controls began.
    await ActiveSlotSignal.write(AccountSlots.legacy);

    expect(await header(), "Bearer refreshed-b");
    await pumpEventQueue();
    expect(store.data, stored);
    expect(settingsNow(), stale);
  });

  test("a refresh Keycloak refuses in the engine deletes nothing, and the "
      "next call reads again", () async {
    final stored = storeExpiredB();
    refreshes["b"] = () => oauthError("invalid_grant");
    await startEngine();

    expect(await _within(Auth().getHeaders()), isEmpty);
    await pumpEventQueue();

    expect(Auth().loggedIn, isFalse);
    expect(store.data, stored);
    expect(settingsNow(), stale);

    // The app signs in again; the next call of the controls reads that.
    store.putIn(slotB, credentials("tok-b2", sub: "b"));
    await _within(Auth().follow((await ActiveSlotSignal.readSignal())!));
    expect(Auth().loggedIn, isTrue);
    expect(await header(), "Bearer tok-b2");
  });

  test("without a signal file the engine follows the legacy slot as its "
      "settings describe it", () async {
    final docs = (await getApplicationDocumentsDirectory()).path;
    File("$docs/${ActiveSlotSignal.fileName}").deleteSync();
    await Settings.setAccount("a", slot: AccountSlots.legacy);

    expect(await ActiveSlotSignal.readSignal(),
        Settings.signalOf(AccountSlots.legacy));
    expect((await ActiveSlotSignal.readSignal())!.account, "a");
  });
}
