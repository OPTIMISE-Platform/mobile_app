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

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';

import 'fake_auth_server.dart';
import 'golden_helper.dart';

Future<T> _within<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 2));

void main() {
  late FakeAuthServer server;

  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  setUp(() async {
    server = FakeAuthServer()..install();
    SecureStore().install();
    LegacyIdentityStore().install();
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
    // No account yet, so a login records its key without switching.
    await Settings.clear();
  });

  tearDown(() async {
    await pumpEventQueue();
    FakeAuthServer.uninstall();
    LegacyIdentityStore.uninstall();
    Auth.serverAvailableOverride = null;
    await Auth().resetForTest();
    ApiAvailableService.resetForTest();
    await Settings.clear();
  });

  test("the discovery URL follows the platform, an override of the auth "
      "server still wins", () async {
    await Settings.setLoginPlatform(PlatformConfig.optimise);
    expect(Auth().discoveryUrl,
        "https://auth.senergy-platform.de/auth/realms/master/.well-known/openid-configuration");
    await Auth().selectPlatform(PlatformConfig.smartador);
    expect(Auth().discoveryUrl,
        "https://auth.smartador.com/auth/realms/master/.well-known/openid-configuration");
    await Settings.setKeycloakUrl("https://auth.override.test");
    expect(Auth().discoveryUrl,
        "https://auth.override.test/auth/realms/master/.well-known/openid-configuration");
  });

  test("a login on smartador asks its auth server as its client and records "
      "the account under the platform", () async {
    await Auth().selectPlatform(PlatformConfig.smartador);

    await _within(Auth().login("user", "pw"));

    expect(server.requests.first.url.toString(),
        "https://auth.smartador.com/auth/realms/master/.well-known/openid-configuration");
    expect(server.tokenRequests.single["client_id"],
        PlatformConfig.smartador.clientId);
    expect(Auth().loggedIn, isTrue);
    expect(Settings.getAccount(), "smartador:test-account");
  });

  test("a login on optimise records the plain sub", () async {
    await Auth().selectPlatform(PlatformConfig.optimise);

    await _within(Auth().login("user", "pw"));

    expect(server.tokenRequests.single["client_id"],
        PlatformConfig.optimise.clientId);
    expect(Settings.getAccount(), "test-account");
  });

  test("a platform change forgets what was discovered, so the next login "
      "asks again", () async {
    await Auth().selectPlatform(PlatformConfig.optimise);
    await _within(Auth().login("user", "pw"));
    await _within(Auth().onLogoutForTest());
    expect(server.discoveries, 1);

    await Auth().selectPlatform(PlatformConfig.smartador);
    await Auth().selectPlatform(PlatformConfig.optimise);
    await _within(Auth().login("user", "pw"));

    expect(server.discoveries, 2);
  });

  test("another platform chosen while signed out drops the outage mark, the "
      "same one keeps it", () async {
    await Auth().selectPlatform(PlatformConfig.optimise);
    ApiAvailableService().markPlatformUnreachable();

    await Auth().selectPlatform(PlatformConfig.optimise);
    expect(ApiAvailableService.isPlatformUnreachable, isTrue);

    await Auth().selectPlatform(PlatformConfig.smartador);
    expect(ApiAvailableService.isPlatformUnreachable, isFalse);
    expect(ApiAvailableService.rechecking, isFalse);
  });

  test("the platform cannot change while signed in", () async {
    await Auth().selectPlatform(PlatformConfig.optimise);
    await _within(Auth().login("user", "pw"));

    expect(() => Auth().selectPlatform(PlatformConfig.smartador),
        throwsStateError);
    expect(Settings.getLoginPlatform(), same(PlatformConfig.optimise));
    expect(Settings.getPlatform(), same(PlatformConfig.optimise));
  });
}
