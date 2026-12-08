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

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/models/device_command.dart';
import 'package:mobile_app/models/function.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/device_commands.dart';
import 'package:mobile_app/services/fcm_token.dart';
import 'package:mobile_app/shared/account_epoch.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';

void main() {
  final permissions = AccountPermissions.instance;
  late FakeBackend backend;

  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  setUp(() {
    backend = FakeBackend();
    serveGoldenBackend(backend);
    permissions.resetForTest();
  });

  tearDown(() {
    resetGoldenBackend();
    permissions.resetForTest();
    ApiAvailableService.resetForTest();
  });

  /// Answers every check with [answers] and counts the checks.
  var asked = 0;
  void answer(List<bool> answers) {
    asked = 0;
    AccountPermissions.ask = (_) async {
      asked++;
      return answers;
    };
  }

  test('the check asks ladon for the gated endpoints and keeps its answer',
      () async {
    backend.serveJson('POST', '/ladon/allowed', 200, {
      'allowed': [false, true]
    });

    await permissions.refresh();

    final sent = backend.requests.single;
    expect(sent.uri.path, '/ladon/allowed');
    expect(jsonDecode(sent.data as String), [
      {'method': 'POST', 'endpoint': '/device-command/commands/batch'},
      {'method': 'DELETE', 'endpoint': '/notifications-v2/fcm-tokens/token'},
    ]);
    expect(permissions.mayCommand, isFalse);
    expect(permissions.allows(GatedAction.fcmDeregistration), isTrue);
  });

  test('an answer belongs to its account: a switch makes it unknown again',
      () async {
    answer([false, false]);
    await permissions.refresh();
    expect(permissions.mayCommand, isFalse);

    AccountEpoch.advance();

    expect(permissions.mayCommand, isTrue);
    expect(permissions.allows(GatedAction.fcmDeregistration), isTrue);
  });

  test('an answer that arrives after a switch is dropped', () async {
    final gate = Completer<List<bool>>();
    AccountPermissions.ask = (_) => gate.future;

    final running = permissions.refresh();
    AccountEpoch.advance();
    gate.complete([false, false]);
    await running;

    expect(permissions.mayCommand, isTrue,
        reason: 'the previous account was refused, not this one');
  });

  test('forget drops the answers and one still on its way', () async {
    answer([false, true]);
    await permissions.refresh();
    expect(permissions.mayCommand, isFalse);
    permissions.forget();
    expect(permissions.mayCommand, isTrue);

    final gate = Completer<List<bool>>();
    AccountPermissions.ask = (_) => gate.future;
    final running = permissions.refresh();
    permissions.forget();
    gate.complete([false, false]);
    await running;
    expect(permissions.mayCommand, isTrue);
  });

  test('unknown counts as allowed: no check yet, a failed or a refused one',
      () async {
    expect(permissions.mayCommand, isTrue);

    backend.serveJson('POST', '/ladon/allowed', 403, {'error': 'forbidden'});
    await permissions.refresh();
    expect(permissions.mayCommand, isTrue);

    AccountPermissions.ask = (_) async => throw StateError('offline');
    await permissions.refresh();
    expect(permissions.mayCommand, isTrue);

    answer([false]);
    await permissions.refresh();
    expect(permissions.mayCommand, isTrue, reason: 'an answer of the wrong length');
  });

  test('a failed check keeps what the account was told before', () async {
    answer([false, true]);
    await permissions.refresh();
    AccountPermissions.ask = (_) async => throw StateError('offline');
    await permissions.refresh();
    expect(permissions.mayCommand, isFalse);
  });

  test('a malformed answer is no answer', () {
    expect(AccountPermissions.parseAllowed({'allowed': [true, false]}), [true, false]);
    expect(AccountPermissions.parseAllowed('{"allowed":[true]}'), [true]);
    expect(() => AccountPermissions.parseAllowed({'allowed': [true, 'yes']}),
        throwsFormatException);
    expect(() => AccountPermissions.parseAllowed({'allowed': null}), throwsFormatException);
    expect(() => AccountPermissions.parseAllowed([true]), throwsFormatException);
  });

  test('checks of one account join; a refusal noted for another is dropped',
      () async {
    answer([true, true]);
    await Future.wait([permissions.refresh(), permissions.refresh()]);
    expect(asked, 1);

    final before = AccountEpoch.current;
    AccountEpoch.advance();
    permissions.noteRefused(GatedAction.deviceCommand, before);
    expect(permissions.mayCommand, isTrue);

    permissions.noteRefused(GatedAction.deviceCommand, AccountEpoch.current);
    expect(permissions.mayCommand, isFalse);
  });

  test('listeners hear a change of what is allowed, not a repeated answer',
      () async {
    var heard = 0;
    void listener() => heard++;
    permissions.addListener(listener);
    addTearDown(() => permissions.removeListener(listener));

    answer([true, true]);
    await permissions.refresh();
    expect(heard, 0);
    answer([false, true]);
    await permissions.refresh();
    expect(heard, 1);
    await permissions.refresh();
    expect(heard, 1);
  });

  test('nothing is asked while platform calls are off', () async {
    answer([false, false]);
    ApiAvailableService.setUnreachableForTest(true);
    await permissions.refresh();
    expect(asked, 0);
    expect(permissions.mayCommand, isTrue);
  });

  test('a refusal holds for a while, then the next look asks again and keeps '
      'it hidden meanwhile', () async {
    var now = Duration.zero;
    AccountPermissions.clock = () => now;
    answer([false, true]);
    await permissions.refresh();
    expect(permissions.mayCommand, isFalse);

    now = AccountPermissions.refusalLifetime - const Duration(seconds: 1);
    expect(permissions.mayCommand, isFalse);
    await pumpEventQueue();
    expect(asked, 1, reason: 'not yet stale');

    // The authorization service answered false by mistake, now it answers.
    now = AccountPermissions.refusalLifetime;
    answer([true, true]);
    expect(permissions.mayCommand, isFalse, reason: 'hidden until the answer');
    await pumpEventQueue();
    expect(asked, 1);
    expect(permissions.mayCommand, isTrue);
  });

  test('a stale refusal whose check fails counts as unknown', () async {
    var now = Duration.zero;
    AccountPermissions.clock = () => now;
    answer([false, false]);
    await permissions.refresh();

    now = const Duration(minutes: 6);
    AccountPermissions.ask = (_) async => throw StateError('offline');
    expect(permissions.mayCommand, isFalse);
    await pumpEventQueue();
    expect(permissions.mayCommand, isTrue);
    expect(permissions.allows(GatedAction.fcmDeregistration), isTrue);
  });

  test('ensureChecked asks again for a stale refusal', () async {
    var now = Duration.zero;
    AccountPermissions.clock = () => now;
    answer([false, true]);
    await permissions.refresh();
    await permissions.ensureChecked();
    expect(asked, 1);

    now = const Duration(minutes: 5);
    answer([true, true]);
    await permissions.ensureChecked();
    expect(asked, 1);
    expect(permissions.mayCommand, isTrue);
  });

  test('only a command batch tells whether the account may send commands',
      () async {
    const batch = '/device-command/commands/batch';
    final read = DeviceCommand('urn:infai:ses:measuring-function:x', 'dev', 'svc', null);
    final control = DeviceCommand('$controllingFunctionPrefix:x', 'dev', 'svc', null);
    backend.serveJson('POST', batch, 403, {'error': 'forbidden'});

    final answers = await DeviceCommandsService.runCommands([read]);
    expect(answers.single.status_code, 403);
    expect(permissions.mayCommand, isTrue, reason: 'a read may be refused for its own reason');

    await DeviceCommandsService.runCommands([control]);
    expect(permissions.mayCommand, isFalse);

    backend.serveJson('POST', batch, 200, [
      {'status_code': 200, 'message': null}
    ]);
    await DeviceCommandsService.runCommands([control]);
    expect(permissions.mayCommand, isTrue, reason: 'the platform took a command');
  });

  test('the FCM token is not deregistered where that is refused', () async {
    backend.serveJson('DELETE', '/notifications-v2/fcm-tokens/tok', 204, null);
    await FcmTokenService.deregisterFcmToken('tok');
    expect(backend.requests.where((r) => r.method == 'DELETE'), hasLength(1));

    answer([true, false]);
    await permissions.refresh();
    await FcmTokenService.deregisterFcmToken('tok');
    expect(backend.requests.where((r) => r.method == 'DELETE'), hasLength(1),
        reason: 'no request that is known to be refused');
  });
}
