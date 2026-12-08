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
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/exceptions/auth_exception.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';

import 'fake_auth_server.dart';
import 'golden_helper.dart' show pinTestServers;
import 'test_helper.dart';

const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
const _bound = Duration(milliseconds: 100);

Future<T> _within<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 2));

/// The secure storage behind its platform channel. A read of the credentials
/// waits for [holdRead] when set, then throws when [readFails] is set, or
/// never answers when [readHangs] is set.
class _ChannelStore {
  final data = <String, String>{};
  final reads = <String>[];
  Completer<void>? holdRead;
  bool readFails = false;
  bool readHangs = false;

  Future<Object?> handle(MethodCall call) async {
    final args = (call.arguments as Map).cast<String, Object?>();
    final key = args['key'] as String?;
    switch (call.method) {
      case 'read':
        reads.add(key!);
        if (key == Auth.storageKeys.credentials) {
          await holdRead?.future;
          if (readHangs) await Completer<void>().future;
          if (readFails) throw PlatformException(code: 'keystore');
        }
        return data[key];
      case 'write':
        data[key!] = args['value'] as String;
        return null;
      case 'delete':
        data.remove(key);
        return null;
      case 'containsKey':
        return data.containsKey(key);
      case 'readAll':
        return data;
      case 'deleteAll':
        data.clear();
        return null;
    }
    return null;
  }
}

void main() {
  late _ChannelStore store;
  late FakeAuthServer server;
  final credentialsKey = Auth.storageKeys.credentials;
  const expired = Duration(minutes: -1);

  void storeCredentials(String token,
          {Duration validFor = const Duration(hours: 1)}) =>
      store.data[credentialsKey] =
          credentials(token, validFor: validFor).toJson();

  setUpAll(() async {
    setUpTestEnvironment();
    if (!dotenv.isInitialized) {
      dotenv.loadFromString(
          envString: await File('.env.example').readAsString());
    }
    await Settings.init();
  });

  setUp(() async {
    await Settings.clear();
    // Where the fake auth server answers: a refresh goes only to the auth
    // server of the session's platform.
    await pinTestServers();
    // An established login, as the marks record it.
    await Settings.setAccount('test-account');
    await Settings.setCredentialsStored(true);
    store = _ChannelStore();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, store.handle);
    server = FakeAuthServer()..install();
    Auth.storageReadTimeout = _bound;
    Auth.clientSetupTimeout = _bound;
    Auth.tokenRefreshTimeout = _bound;
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
  });

  tearDown(() async {
    final hold = store.holdRead;
    if (hold != null && !hold.isCompleted) hold.complete();
    await pumpEventQueue();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    FakeAuthServer.uninstall();
    Auth.storageReadTimeout = const Duration(seconds: 5);
    Auth.clientSetupTimeout = const Duration(seconds: 5);
    Auth.tokenRefreshTimeout = const Duration(seconds: 5);
    Auth.serverAvailableOverride = null;
    ApiAvailableService.resetForTest();
    await Auth().resetForTest();
  });

  group('presumeSession', () {
    test('presumes a session the marks record, and notifies', () {
      var notified = 0;
      void listener() => notified++;
      Auth().addListener(listener);
      addTearDown(() => Auth().removeListener(listener));

      Auth().presumeSession();

      expect(Auth().presumed, isTrue);
      expect(Auth().loggedIn, isFalse);
      expect(notified, 1);
    });

    final refusals = <(String, Future<void> Function())>[
      ('no credentials are marked as stored',
          () => Settings.setCredentialsStored(false)),
      ('the last session ended with a logout',
          () => Settings.setSignedOut(true)),
      ('no account is known', () async {
        await Settings.clear();
        await Settings.setCredentialsStored(true);
      }),
    ];
    for (final (cause, arrange) in refusals) {
      test('presumes nothing when $cause', () async {
        await arrange();

        Auth().presumeSession();

        expect(Auth().presumed, isFalse);
      });
    }

    test('presumes nothing once the credentials are read', () async {
      await _within(Auth().init());

      Auth().presumeSession();

      expect(Auth().presumed, isFalse);
    });
  });

  group('a presumed start', () {
    test('holds the headers until the credentials are read, and sends the '
        'stored token without asking the auth server', () async {
      storeCredentials('stored');
      store.holdRead = Completer<void>();
      Auth().presumeSession();
      final init = Auth().init();

      var answered = false;
      final headers = Auth().getHeaders()..then((_) => answered = true);
      await pumpEventQueue();
      expect(answered, isFalse, reason: 'no request without a token');
      expect(Auth().presumed, isTrue);

      store.holdRead!.complete();
      await _within(init);

      expect((await _within(headers))['authorization'], 'Bearer stored');
      expect(Auth().presumed, isFalse);
      expect(Auth().loggedIn, isTrue);
      expect(server.requests, isEmpty);
    });

    test('ends at the login when no credentials are stored any more',
        () async {
      store.holdRead = Completer<void>();
      Auth().presumeSession();
      final init = Auth().init();
      final headers = Auth().getHeaders();

      store.holdRead!.complete();
      await _within(init);

      expect(Auth().presumed, isFalse);
      expect(Auth().isInitialized, isTrue);
      expect(Auth().loggedIn, isFalse, reason: 'the login screen shows');
      await expectLater(_within(headers), throwsA(isA<AuthException>()));
    });

    test('ends at the login when the read fails, and signs in once a later '
        'read succeeds', () async {
      storeCredentials('stored');
      store.readFails = true;
      Auth().presumeSession();
      final headers = Auth().getHeaders();

      await _within(Auth().init());

      expect(Auth().presumed, isFalse);
      expect(Auth().loggedIn, isFalse);
      await expectLater(_within(headers), throwsA(isA<AuthException>()));

      store.readFails = false;
      final retried = await _within(Auth().getHeaders());

      expect(retried['authorization'], 'Bearer stored');
      expect(Auth().loggedIn, isTrue);
    });

    test('ends at the login past the read bound when the storage never '
        'answers, and the headers do not hang', () async {
      storeCredentials('stored');
      store.readHangs = true;
      Auth().presumeSession();
      final headers = Auth().getHeaders();

      await _within(Auth().init());

      expect(Auth().presumed, isFalse);
      expect(Auth().loggedIn, isFalse);
      await expectLater(_within(headers), throwsA(isA<AuthException>()));
    });

    test('logs out when Keycloak refuses the refresh of the stored token',
        () async {
      storeCredentials('expired', validFor: expired);
      server.onToken = (_) async =>
          oauthError('invalid_grant', description: 'Token is not active');
      Auth().presumeSession();
      final headers = Auth().getHeaders();

      await _within(Auth().init());

      expect(await _within(headers), isEmpty);
      expect(Auth().loggedIn, isFalse, reason: 'the login screen shows');
      // The deletion follows the signed-out mark, a write to Settings.
      for (var i = 0; i < 200 && store.data[credentialsKey] != null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(store.data[credentialsKey], isNull);
    });

    test('keeps the session when the refresh outlasts its bound, and the '
        'headers end at the bound', () async {
      storeCredentials('expired', validFor: expired);
      server.holdToken = Completer<void>();
      addTearDown(() => server.holdToken!.complete());
      Auth().presumeSession();
      final headers = Auth().getHeaders();

      await _within(Auth().init());

      expect(await _within(headers), isEmpty);
      expect(Auth().loggedIn, isTrue);
      expect(store.data[credentialsKey], isNotNull);
    });
  });
}
