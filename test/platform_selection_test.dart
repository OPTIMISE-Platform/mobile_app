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

import "package:flutter_dotenv/flutter_dotenv.dart";
import "package:flutter_test/flutter_test.dart";
import "package:hive/hive.dart";
import "package:mobile_app/config/platforms.dart";
import "package:mobile_app/services/api_available.dart";
import "package:mobile_app/services/device_types.dart";
import "package:mobile_app/services/fcm_token.dart";
import "package:mobile_app/services/networks.dart";
import "package:mobile_app/services/protocols.dart";
import "package:mobile_app/services/settings.dart";

import "test_helper.dart";

void main() {
  setUpAll(() {
    setUpTestEnvironment();
    dotenv.loadFromString(envString: "KEYCLOAK_REDIRECT=app://default");
  });
  setUp(() async {
    await Settings.init();
  });
  tearDown(() async {
    await Settings.clear();
    await Settings.close();
  });

  group("the login platform", () {
    test("is none before the choice", () {
      expect(Settings.getLoginPlatform(), isNull);
      expect(Settings.getPlatform(), isNull);
      expect(Settings.getApiUrl(), isNull);
      expect(Settings.getKeycloakUrl(), isNull);
    });

    test("is stored and survives a restart", () async {
      await Settings.setLoginPlatform(PlatformConfig.smartador);
      await Settings.close();
      await Settings.init();
      expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
    });

    test("without a choice is the platform of the account in use", () async {
      // As an installation from before the choice left the box.
      await Hive.box<String>("settings.box").put("account", "sub-1");
      expect(Settings.getLoginPlatform(), same(PlatformConfig.optimise));
      await Settings.setAccount("smartador:sub-1");
      expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
    });

    test("reads back at once, before its write completed", () async {
      final stored = Settings.setLoginPlatform(PlatformConfig.smartador);
      expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
      expect(Settings.getApiUrl(), PlatformConfig.smartador.apiUrl);
      await stored;
    });
  });

  group("the platform of the account in use", () {
    test("is that of its key, also from before the registry", () async {
      await Hive.box<String>("settings.box").put("account", "sub-1");
      expect(Settings.getPlatform(), same(PlatformConfig.optimise));
      await Settings.setAccount("smartador:sub-1");
      expect(Settings.getPlatform(), same(PlatformConfig.smartador));
    });

    test("is not changed by the login choice, and addresses the servers",
        () async {
      await Settings.setAccount("sub-1");
      await Settings.setLoginPlatform(PlatformConfig.smartador);

      expect(Settings.getPlatform(), same(PlatformConfig.optimise));
      expect(Settings.getApiUrl(), PlatformConfig.optimise.apiUrl);
      expect(Settings.getKeycloakUrl(), PlatformConfig.optimise.keycloakUrl);
      expect(Settings.getKeycloakUrl(PlatformConfig.smartador),
          PlatformConfig.smartador.keycloakUrl);
    });
  });

  group("the server overrides", () {
    test("win over the platform's servers", () async {
      await Settings.setLoginPlatform(PlatformConfig.smartador);
      expect(Settings.getApiUrl(), "https://api.smartador.com");
      expect(Settings.getKeycloakUrl(), "https://auth.smartador.com");

      await Settings.setApiUrl("https://api.override.test");
      await Settings.setKeycloakUrl("https://auth.override.test");
      expect(Settings.getApiUrl(), "https://api.override.test");
      expect(Settings.getKeycloakUrl(), "https://auth.override.test");
    });

    test("belong to one platform and survive a change of the login choice",
        () async {
      await Settings.setLoginPlatform(PlatformConfig.optimise);
      await Settings.setApiUrl("https://api.override.test");
      await Settings.setKeycloakUrl("https://auth.override.test");
      await Settings.setKeycloakRedirect("app://override");

      await Settings.setLoginPlatform(PlatformConfig.smartador);

      expect(Settings.getApiUrl(), PlatformConfig.smartador.apiUrl);
      expect(Settings.getKeycloakUrl(), PlatformConfig.smartador.keycloakUrl);
      expect(Settings.getKeycloakRedirect(), "app://default");

      await Settings.setLoginPlatform(PlatformConfig.optimise);

      expect(Settings.getApiUrl(), "https://api.override.test");
      expect(Settings.getKeycloakUrl(), "https://auth.override.test");
      expect(Settings.getKeycloakRedirect(), "app://override");
    });

    test("can be set for a platform not in use", () async {
      await Settings.setAccount("sub-1");
      await Settings.setApiUrl(
          "https://api.override.test", PlatformConfig.smartador);

      expect(Settings.getApiUrl(), PlatformConfig.optimise.apiUrl);
      expect(Settings.getApiUrl(PlatformConfig.smartador),
          "https://api.override.test");
      expect(Hive.box<String>("settings.box").get("api_url@smartador"),
          "https://api.override.test");
    });

    test("of an earlier version still count on optimise only", () async {
      // Stored without a platform, as before the per-platform overrides.
      await Hive.box<String>("settings.box").putAll({
        "api_url": "https://api.override.test",
        "keycloak_url": "https://auth.override.test",
        "keycloak_redirect": "app://override",
      });

      expect(Settings.getApiUrl(PlatformConfig.optimise),
          "https://api.override.test");
      expect(Settings.getKeycloakUrl(PlatformConfig.optimise),
          "https://auth.override.test");
      expect(Settings.getKeycloakRedirect(PlatformConfig.optimise),
          "app://override");
      expect(Settings.getApiUrl(PlatformConfig.smartador),
          PlatformConfig.smartador.apiUrl);
      expect(Settings.getKeycloakRedirect(PlatformConfig.smartador),
          "app://default");
    });

    test("reset on optimise also drops the value of an earlier version",
        () async {
      await Hive.box<String>("settings.box")
          .put("api_url", "https://api.old.test");
      await Settings.setApiUrl("https://api.override.test",
          PlatformConfig.optimise);
      expect(Settings.getApiUrl(PlatformConfig.optimise),
          "https://api.override.test");

      await Settings.setApiUrl(null, PlatformConfig.optimise);

      expect(Settings.getApiUrl(PlatformConfig.optimise),
          PlatformConfig.optimise.apiUrl);
    });

    test("at a former default of the platform read as none and stay stored, "
        "as a save of the server settings left them", () async {
      final box = Hive.box<String>("settings.box");
      await box.putAll({
        "api_url@optimise": "https://api.senergy.infai.org:443/",
        "keycloak_url@optimise": "https://AUTH.senergy.infai.org",
      });

      expect(Settings.getApiUrl(PlatformConfig.optimise),
          "https://api.senergy-platform.de");
      expect(Settings.getKeycloakUrl(PlatformConfig.optimise),
          "https://auth.senergy-platform.de");
      expect(box.get("api_url@optimise"), "https://api.senergy.infai.org:443/");

      await box.delete("api_url@optimise");
      await box.put("api_url", "https://api.senergy.infai.org");
      expect(Settings.getApiUrl(PlatformConfig.optimise),
          "https://api.senergy-platform.de",
          reason: "the value of an earlier version too");

      for (final kept in [
        "https://api.senergy.infai.org/proxy",
        "http://api.senergy.infai.org",
        "https://api.senergy.infai.org:8443",
      ]) {
        await box.put("api_url@optimise", kept);
        expect(Settings.getApiUrl(PlatformConfig.optimise), kept);
      }
      await box.put("api_url@smartador", "https://api.senergy.infai.org");
      expect(Settings.getApiUrl(PlatformConfig.smartador),
          "https://api.senergy.infai.org");
    });

    test("read back at once, before their write completed", () async {
      await Settings.setAccount("sub-1");
      final stored = Settings.setApiUrl("https://api.override.test");
      expect(Settings.getApiUrl(), "https://api.override.test");
      await stored;
    });

    test("without any platform go to optimise's", () async {
      await Settings.setApiUrl("https://api.override.test");
      expect(Settings.getApiUrl(), isNull);
      expect(Settings.getApiUrl(PlatformConfig.optimise),
          "https://api.override.test");
    });
  });

  test("the outage check addresses the platform of the next login", () async {
    // Signed out of an optimise account, with smartador chosen for the next.
    await Settings.setAccount("sub-1");
    await Settings.setLoginPlatform(PlatformConfig.smartador);

    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://api.smartador.com/x")), isTrue);
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://auth.smartador.com/x")), isTrue);
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://api.senergy-platform.de/x")), isFalse);
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://api.senergy.infai.org/x")), isFalse);
  });

  test("the outage check counts the former addresses of the platform",
      () async {
    await Settings.setAccount("sub-1");

    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://api.senergy.infai.org/x")), isTrue);
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://auth.senergy.infai.org/x")), isTrue);
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://api.smartador.com/x")), isFalse);

    await Settings.setApiUrl("https://api.override.test");
    await Settings.setKeycloakUrl("https://auth.override.test");
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://api.senergy.infai.org/x")), isFalse);
    expect(ApiAvailableService.isPlatformUri(
        Uri.parse("https://auth.override.test/x")), isTrue);
  });

  group("the account key", () {
    test("is the plain sub on optimise", () {
      expect(PlatformConfig.optimise.accountKey("sub-1"), "sub-1");
    });

    test("carries the platform elsewhere", () {
      expect(PlatformConfig.smartador.accountKey("sub-1"), "smartador:sub-1");
    });
  });

  test("service addresses follow the platform of the account in use without "
      "a restart", () async {
    await Settings.setAccount("sub-1");
    expect(NetworksService.uri, startsWith("https://api.senergy-platform.de/"));
    expect(ProtocolsService.uri, startsWith("https://api.senergy-platform.de/"));
    expect(FcmTokenService.baseUrl,
        startsWith("https://api.senergy-platform.de/"));
    expect(DeviceTypesService.uri, startsWith("https://api.senergy-platform.de/"));

    await Settings.setAccount("smartador:sub-1");

    expect(NetworksService.uri, startsWith("https://api.smartador.com/"));
    expect(ProtocolsService.uri, startsWith("https://api.smartador.com/"));
    expect(FcmTokenService.baseUrl, startsWith("https://api.smartador.com/"));
    expect(DeviceTypesService.uri, startsWith("https://api.smartador.com/"));
    expect(DeviceTypesService.userUri, startsWith("https://api.smartador.com/"));
  });
}
