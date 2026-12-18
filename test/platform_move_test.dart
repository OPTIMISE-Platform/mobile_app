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

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:oauth2/oauth2.dart' as oauth2;

import 'fake_auth_server.dart';
import 'golden_helper.dart';

const _former = 'auth.senergy.infai.org';
const _current = 'auth.senergy-platform.de';

Uri _endpoint(String host, String name) =>
    Uri.parse('https://$host/auth/realms/master/protocol/openid-connect/$name');

Future<T> _within<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 2));

/// Keycloak behind both names of the moved platform: each name discovers
/// endpoints of its own, and a refresh token is taken only at the name that
/// issued it.
class _MovedKeycloak {
  final requests = <http.Request>[];

  /// The host each refresh token was issued at.
  final issuedAt = <String, String>{};

  void install() => Auth.httpClient = () => MockClient(_handle);

  List<http.Request> at(String host, String name) =>
      [for (final r in requests) if (r.url == _endpoint(host, name)) r];

  List<Uri> get discoveries => [
        for (final r in requests)
          if (r.url.path.endsWith('/.well-known/openid-configuration')) r.url
      ];

  Future<http.Response> _handle(http.Request request) async {
    requests.add(request);
    final host = request.url.host;
    if (host != _former && host != _current) return http.Response('', 404);
    if (request.url.path ==
        '/auth/realms/master/.well-known/openid-configuration') {
      return http.Response(
          jsonEncode({
            'token_endpoint': '${_endpoint(host, 'token')}',
            'revocation_endpoint': '${_endpoint(host, 'revoke')}',
          }),
          200,
          headers: {'content-type': 'application/json'});
    }
    if (request.url == _endpoint(host, 'revoke')) return http.Response('', 200);
    if (request.url != _endpoint(host, 'token')) return http.Response('', 404);
    final form = request.bodyFields;
    if (form['grant_type'] == 'refresh_token' &&
        issuedAt[form['refresh_token']] != host) {
      return oauthError('invalid_grant', description: 'Invalid token issuer');
    }
    final token = form['grant_type'] == 'password' ? 'signed-in' : 'refreshed';
    issuedAt['refresh-$token'] = host;
    return tokens(token);
  }
}

/// Credentials of test-account as a login at [host] stored them.
oauth2.Credentials _issuedAt(String host, String accessToken,
        {Duration validFor = const Duration(hours: 1)}) =>
    oauth2.Credentials(accessToken,
        refreshToken: 'refresh-$accessToken',
        idToken: jwt({
          'sub': 'test-account',
          'iss': 'https://$host/auth/realms/master',
        }),
        tokenEndpoint: _endpoint(host, 'token'),
        expiration: DateTime.now().add(validFor));

void main() {
  late _MovedKeycloak keycloak;
  late SecureStore store;
  late LegacyIdentityStore legacy;
  const expired = Duration(minutes: -1);

  setUpAll(setUpGoldenEnvironment);

  setUp(() async {
    keycloak = _MovedKeycloak()..install();
    store = SecureStore()..install();
    legacy = LegacyIdentityStore()..install();
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
    // The servers as shipped, without the test overrides.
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

  test('optimise is at senergy-platform.de and knows its former addresses',
      () {
    const optimise = PlatformConfig.optimise;
    expect(optimise.apiUrl, 'https://api.senergy-platform.de');
    expect(optimise.keycloakUrl, 'https://auth.senergy-platform.de');
    expect(optimise.liveMqttUrl,
        'ssl://certconnector.senergy-platform.de:28888');
    expect(optimise.formerApiUrls, ['https://api.senergy.infai.org']);
    expect(optimise.formerKeycloakUrls, ['https://auth.senergy.infai.org']);
  });

  test('a new login goes to the new auth server', () async {
    await _within(Auth().login('user', 'pw'));

    expect(keycloak.discoveries.single.host, _current);
    expect(keycloak.at(_current, 'token').single.bodyFields['grant_type'],
        'password');
    expect(store.stored!.tokenEndpoint, _endpoint(_current, 'token'));
    expect(Settings.getAccount(), 'test-account');
  });

  test('a new login goes to the new auth server also when the former one is '
      'stored as override', () async {
    await Settings.setKeycloakUrl('https://auth.senergy.infai.org/');

    await _within(Auth().login('user', 'pw'));

    expect(keycloak.discoveries.single.host, _current);
    expect(store.stored!.tokenEndpoint, _endpoint(_current, 'token'));
  });

  group('a session issued at the former auth server', () {
    setUp(() async {
      await Settings.setAccount('test-account', slot: AccountSlots.legacy);
    });

    test('is refreshed there and keeps its token endpoint', () async {
      store.put(_issuedAt(_former, 'old', validFor: expired));
      keycloak.issuedAt['refresh-old'] = _former;
      await _within(Auth().init());

      final headers = await _within(Auth().getHeaders());

      expect(headers['authorization'], 'Bearer refreshed');
      expect(keycloak.at(_former, 'token').single.bodyFields['refresh_token'],
          'refresh-old');
      expect(keycloak.requests.where((r) => r.url.host == _current), isEmpty);
      expect(store.stored!.tokenEndpoint, _endpoint(_former, 'token'));
      expect(Auth().loggedIn, isTrue);
    });

    test('is revoked there at its logout', () async {
      store.put(_issuedAt(_former, 'old'));
      await _within(Auth().init());

      await _within(Auth().logoutActive());
      await _within(Auth().deletionsForTest);

      expect(keycloak.at(_former, 'revoke').single.bodyFields['token'],
          'refresh-old');
      expect(keycloak.requests.where((r) => r.url.host == _current), isEmpty);
      expect(Auth().loggedIn, isFalse);
    });

    test('moved from before, without a token endpoint, is refreshed where '
        'its tokens name as issuer', () async {
      legacy.put('old',
          expiresAt: DateTime.now().subtract(const Duration(minutes: 1)));
      legacy.values['ID_TOKEN'] = jwt({
        'sub': 'test-account',
        'iss': 'https://$_former/auth/realms/master',
      });
      keycloak.issuedAt['refresh-old'] = _former;
      await _within(Auth().init());
      expect(store.stored!.tokenEndpoint, isNull);

      final headers = await _within(Auth().getHeaders());

      expect(headers['authorization'], 'Bearer refreshed');
      expect(keycloak.discoveries.single.host, _former);
      expect(store.stored!.tokenEndpoint, _endpoint(_former, 'token'));
    });
  });

  test('credentials of the former auth server without an account record '
      'belong to optimise, whatever platform the login screen shows', () async {
    await Settings.setLoginPlatform(PlatformConfig.smartador);
    store.put(_issuedAt(_former, 'old'));

    await _within(Auth().init());

    expect(Auth().loggedIn, isTrue);
    expect(Settings.getAccount(), 'test-account');
    expect(Settings.getPlatform(), same(PlatformConfig.optimise));
  });
}
