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

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/shared/http_client_adapter.dart';
import 'package:mobile_app/shared/token_guard.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';

const _slotA = 'aaaaaaaaaaa1';
const _slotB = 'bbbbbbbbbbb2';
const _smartadorApi = 'https://api-smartador.test';

final _cancelled = isA<DioException>()
    .having((e) => e.type, 'type', DioExceptionType.cancel)
    .having((e) => e.error, 'error', isA<AccountChangedException>());

void main() {
  late FakeBackend backend;

  Options bearer(String token, {String name = 'authorization'}) =>
      Options(headers: {name: 'Bearer $token'});

  setUpAll(setUpGoldenEnvironment);

  setUp(() async {
    backend = FakeBackend();
    AppHttpClientAdapter.testOverride = backend;
    await pinTestServers();
    await Settings.setApiUrl(_smartadorApi, PlatformConfig.smartador);
    backend.serveJson('GET', '/guarded', 200, {'v': 1});
    TokenGuard.issued('tok-a',
        slot: _slotA,
        platform: PlatformConfig.optimise,
        expiration: DateTime.now().add(const Duration(minutes: 5)));
  });

  tearDown(() async {
    AppHttpClientAdapter.testOverride = null;
    TokenGuard.clear();
    await pinTestServers();
  });

  test("a token goes to the API and the auth server of its platform",
      () async {
    await Settings.setKeycloakUrl(
        'https://auth.localhost:8443', PlatformConfig.optimise);
    final dio = await DioFactory.create(DioConfig.standard);

    await dio.get<dynamic>('https://localhost/guarded', options: bearer('tok-a'));
    await dio.get<dynamic>('https://AUTH.localhost:8443/guarded',
        options: bearer('tok-a'));

    expect(backend.requests, hasLength(2));
  });

  const shipped = [
    'https://api.senergy.infai.org/guarded',
    'https://auth.senergy.infai.org/guarded',
    'https://api.senergy-platform.de/guarded',
    'https://auth.senergy-platform.de/guarded',
  ];

  test("a token goes to the addresses its platform has and had by default, "
      "as URLs the platform made before its move point there", () async {
    await Settings.setApiUrl(null, PlatformConfig.optimise);
    await Settings.setKeycloakUrl(null, PlatformConfig.optimise);
    final dio = await DioFactory.create(DioConfig.standard);

    for (final url in shipped) {
      await dio.get<dynamic>(url, options: bearer('tok-a'));
    }

    expect(backend.requests, hasLength(4));
    await expectLater(
        dio.get<dynamic>('https://api.smartador.com/guarded',
            options: bearer('tok-a')),
        throwsA(_cancelled));
    await expectLater(
        dio.get<dynamic>('https://senergy.infai.org/guarded',
            options: bearer('tok-a')),
        throwsA(_cancelled));
    expect(backend.requests, hasLength(4));
  });

  group("a token is not sent", () {
    test("to the addresses its platform has or had by default while the "
        "servers are overridden", () async {
      final dio = await DioFactory.create(DioConfig.standard);

      for (final url in shipped) {
        await expectLater(dio.get<dynamic>(url, options: bearer('tok-a')),
            throwsA(_cancelled),
            reason: url);
      }
      expect(backend.requests, isEmpty);
    });

    test("to the default API when only the auth server is overridden",
        () async {
      await Settings.setApiUrl(null, PlatformConfig.optimise);
      final dio = await DioFactory.create(DioConfig.standard);

      await dio.get<dynamic>('https://api.senergy.infai.org/guarded',
          options: bearer('tok-a'));
      await expectLater(
          dio.get<dynamic>('https://auth.senergy.infai.org/guarded',
              options: bearer('tok-a')),
          throwsA(_cancelled));
      expect(backend.requests, hasLength(1));
    });

    test("to the API of another platform", () async {
      final dio = await DioFactory.create(DioConfig.standard);

      await expectLater(
          dio.get<dynamic>('$_smartadorApi/guarded', options: bearer('tok-a')),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);
    });

    test("by a hand-built client either", () async {
      final dio = Dio()..httpClientAdapter = AppHttpClientAdapter.plain();

      await expectLater(
          dio.get<dynamic>('$_smartadorApi/guarded',
              options: bearer('tok-a', name: 'Authorization')),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);
    });

    test("whatever the case of the header, the scheme or the host", () async {
      final dio = Dio()..httpClientAdapter = AppHttpClientAdapter.plain();

      for (final (url, header) in [
        ('$_smartadorApi/guarded', {'AUTHORIZATION': 'bearer tok-a'}),
        ('https://API-SMARTADOR.test/guarded', {'Authorization': 'BEARER  tok-a'}),
        ('http://localhost/guarded', {'authorization': 'Bearer tok-a'}),
        ('https://localhost:8443/guarded', {'authorization': 'Bearer tok-a'}),
      ]) {
        await expectLater(
            dio.get<dynamic>(url, options: Options(headers: header)),
            throwsA(_cancelled),
            reason: '$url with $header');
      }
      expect(backend.requests, isEmpty);
    });

    test("once its session ended", () async {
      final dio = await DioFactory.create(DioConfig.standard);
      TokenGuard.ended(_slotA);

      await expectLater(
          dio.get<dynamic>('https://localhost/guarded', options: bearer('tok-a')),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);
    });

    test("once its session ended, also when its session hands it out again",
        () async {
      final dio = await DioFactory.create(DioConfig.standard);
      TokenGuard.ended(_slotA);
      TokenGuard.issued('tok-a',
          slot: _slotA,
          platform: PlatformConfig.optimise,
          expiration: DateTime.now().add(const Duration(minutes: 5)));

      await expectLater(
          dio.get<dynamic>('https://localhost/guarded', options: bearer('tok-a')),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);
    });

    test("once its session ended, also long past its expiration", () async {
      final dio = await DioFactory.create(DioConfig.standard);
      TokenGuard.issued('tok-old',
          slot: _slotA,
          platform: PlatformConfig.optimise,
          expiration: DateTime.now().subtract(const Duration(hours: 2)));
      TokenGuard.ended(_slotA);
      // The record of another token is kept, which drops expired ones.
      TokenGuard.issued('tok-other',
          slot: _slotB, platform: PlatformConfig.optimise);

      await expectLater(
          dio.get<dynamic>('https://localhost/guarded',
              options: bearer('tok-old')),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);
    });

    test("through the HTTP cache of another account, nor read from it",
        () async {
      final cacheOfB = await DioFactory.create(DioConfig.cached365, slot: _slotB);
      // An answer in B's cache, fetched without a token.
      await cacheOfB.get<dynamic>('https://localhost/guarded');
      backend.requests.clear();

      await expectLater(
          cacheOfB.get<dynamic>('https://localhost/guarded',
              options: bearer('tok-a')),
          throwsA(_cancelled));
      expect(backend.requests, isEmpty);

      final cacheOfA = await DioFactory.create(DioConfig.cached365, slot: _slotA);
      expect(
          (await cacheOfA.get<dynamic>('https://localhost/guarded',
                  options: bearer('tok-a')))
              .statusCode,
          200);
    });
  });

  test("a token Auth did not hand out in this run goes anywhere, as a test's",
      () async {
    final dio = await DioFactory.create(DioConfig.standard);

    await dio.get<dynamic>('$_smartadorApi/guarded', options: bearer('fixed'));

    expect(backend.requests, hasLength(1));
  });

  test("an auth call goes only to the origin of the platform's auth server",
      () async {
    await Settings.setKeycloakUrl(
        'https://auth.localhost:8443/', PlatformConfig.optimise);
    bool allows(String url) =>
        TokenGuard.allowsAuthCall(PlatformConfig.optimise, Uri.parse(url));

    expect(allows('https://auth.localhost:8443/auth/realms/x/token'), isTrue);
    expect(allows('https://AUTH.localhost:8443/token'), isTrue);
    expect(allows('http://auth.localhost:8443/token'), isFalse);
    expect(allows('https://auth.localhost/token'), isFalse);
    expect(allows('https://auth.localhost.evil.test:8443/token'), isFalse);
    expect(allows('https://localhost/token'), isFalse);
    expect(allows('/token'), isFalse);
    expect(allows('https://auth.senergy-platform.de/token'), isFalse);
    expect(allows('https://auth.senergy.infai.org/token'), isFalse);
  });

  test("an auth call also goes to the former and the default auth server of "
      "the platform, which issued its older sessions", () async {
    // As the app signals the auth server to the device controls.
    await Settings.setKeycloakUrl(
        'https://auth.senergy-platform.de', PlatformConfig.optimise);
    bool allows(String url) =>
        TokenGuard.allowsAuthCall(PlatformConfig.optimise, Uri.parse(url));

    expect(allows('https://auth.senergy.infai.org/auth/realms/master/token'),
        isTrue);
    expect(allows('https://auth.senergy-platform.de/token'), isTrue);
    expect(allows('http://auth.senergy.infai.org/token'), isFalse);
    expect(allows('https://auth.senergy.infai.org:8443/token'), isFalse);
    expect(allows('https://api.senergy.infai.org/token'), isFalse);
    expect(TokenGuard.allowsAuthCall(PlatformConfig.smartador,
        Uri.parse('https://auth.senergy.infai.org/token')), isFalse);
  });

  test("the cancellation is logged, not shown", () {
    final shown = <String>[];
    ErrorReporter.present = shown.add;
    addTearDown(ErrorReporter.resetForTest);

    ErrorReporter.report("Could not load devices",
        AccountChangedException.cancel(RequestOptions(path: '/x')));
    ErrorReporter.report(
        "Could not load devices", const AccountChangedException());

    expect(shown, isEmpty);
  });
}
