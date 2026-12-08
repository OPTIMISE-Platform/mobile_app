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
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/models/concept.dart';
import 'package:mobile_app/models/device_group.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/device_type.dart';
import 'package:mobile_app/models/function.dart';
import 'package:mobile_app/models/mgw.dart';
import 'package:mobile_app/models/network.dart';
import 'package:mobile_app/models/service.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/device_commands.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';

const _batch = '/device-command/commands/batch';
const _lastValues = '/db/v3/last-values';

/// Readings of platform devices come from last-values with their time, the
/// rest, and what last-values refuses, from device-command.
void main() {
  late _Backend backend;

  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  setUp(() {
    backend = _Backend();
    serveGoldenBackend(backend);
    AccountPermissions.instance.resetForTest();
  });

  tearDown(() async {
    resetAppStateForGolden();
    resetGoldenBackend();
    AccountPermissions.instance.resetForTest();
    ApiAvailableService.resetForTest();
    await Settings.setFunctionPreferredCharacteristicId('function-temp', null);
  });

  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  List<String> columnsOf(List<Map<String, dynamic>> body) =>
      [for (final e in body) e['columnName'] as String];

  /// A device whose readings are [paths] of an event service, plus one of a
  /// request service and one control.
  DeviceInstance device(List<String> paths, {String id = 'dev-1'}) {
    final d = DeviceInstance(id, '$id-local', 'Meter', null, 'type-1', false,
        'owner-1', 'Meter', DeviceConnectionStatus.online);
    for (final path in paths) {
      d.states.add(DeviceState(null, 'svc-event', 'group-1', 'function-$path',
          null, false, null, null, d.id, path, null)
        ..deviceInstance = d);
    }
    d.states.add(DeviceState(null, 'svc-request', 'group-1', 'function-req',
        null, false, null, null, d.id, 'req', null)
      ..deviceInstance = d);
    d.states.add(DeviceState(null, 'svc-set', 'group-1', 'function-set', null,
        true, null, null, d.id, 'set', null)
      ..deviceInstance = d);
    return d;
  }

  void registerType() {
    AppState().deviceTypes['type-1'] = DeviceType('type-1', 'Meter', '', 'class', [
      Service('svc-event', 'l1', 'Event', '', 'p', 'event', 'group-1', [], []),
      Service('svc-request', 'l2', 'Request', '', 'p', 'request', 'group-1', [], []),
      Service('svc-set', 'l3', 'Set', '', 'p', 'request', 'group-1', [], []),
    ], null);
  }

  Network gatewayNetwork(List<String> localIds) =>
      Network('network-1', 'Home', false, localIds, [],
          DeviceConnectionStatus.online, '', 'owner-1')
        ..localGateways = [
          MGW('gw.local', 'gw', '', '10.0.0.2', networkId: 'network-1')
        ];

  test('an event reading comes from last-values with its time; a request '
      'reading from device-command', () async {
    registerType();
    final d = device(['a', 'b']);
    backend.lastValues = {
      'a': {'time': '2026-12-01T10:00:00Z', 'value': 21.5},
      'b': {'time': '2026-12-01T11:00:00Z', 'value': 7},
    };
    backend.commandAnswers = {'function-req': {'status_code': 200, 'message': 3}};

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(backend.lastValueBodies, [
      [
        {'deviceId': 'dev-1', 'serviceId': 'svc-event', 'columnName': 'a'},
        {'deviceId': 'dev-1', 'serviceId': 'svc-event', 'columnName': 'b'},
      ]
    ], reason: 'one request, and no second one for the times');
    expect(backend.commandFunctions, [
      ['function-req']
    ]);
    expect(d.states[0].value, 21.5);
    expect(d.states[0].lastMessageTime, DateTime.utc(2026, 12, 1, 10));
    expect(d.states[1].value, 7);
    expect(d.states[1].lastMessageTime, DateTime.utc(2026, 12, 1, 11));
    expect(d.states[2].value, 3);
    expect(d.states.every((s) => !s.transitioning), isTrue);
  });

  test('a device behind a local gateway and a group are read through '
      'device-command', () async {
    registerType();
    final d = device(['a']);
    AppState().networks.add(gatewayNetwork([d.local_id]));
    backend.commandAnswers = {
      'function-a': {'status_code': 200, 'message': 1, 'time': '2026-12-01T10:00:00Z'},
      'function-req': {'status_code': 200, 'message': 2},
    };
    AppState().platformFunctions['function-g'] =
        PlatformFunction('function-g', 'g', '', 'Power');
    final group = DeviceGroup('grp', 'Group', [
      DeviceGroupCriteria.fromJson({
        'aspect_id': '', 'device_class_id': 'class', 'function_id': 'function-g',
        'interaction': 'event',
      }),
    ], '', [], null);
    backend.commandAnswers['function-g'] = {'status_code': 200, 'message': [true]};

    await AppState().loadStates([d], [group]);
    await backend.idle();

    expect(backend.lastValueBodies, isEmpty,
        reason: 'the gateway serves its devices; a group has no column');
    expect(d.states[0].value, 1);
    expect(group.states.single.value, true);
  });

  test('a reading is converted to the chosen unit, else to the base of its '
      'concept', () async {
    registerType();
    AppState().platformFunctions['function-temp'] =
        PlatformFunction('function-temp', 'temp', 'concept-temp', 'Temperature');
    AppState().concepts['concept-temp'] =
        Concept('concept-temp', 'Temperature', 'char-celsius', []);
    final d = device(['temp']);
    d.states[0].characteristicId = 'char-kelvin';
    backend.lastValues = {'temp': {'time': '2026-12-01T10:00:00Z', 'value': 20}};

    await AppState().loadStates([d], [], ['function-temp']);
    await backend.idle();

    expect(backend.lastValueBodies.last.single, {
      'deviceId': 'dev-1',
      'serviceId': 'svc-event',
      'columnName': 'temp',
      'sourceCharacteristicId': 'char-kelvin',
      'targetCharacteristicId': 'char-celsius',
      'conceptId': 'concept-temp',
    }, reason: 'device-command answers in the base without a preference');

    await Settings.setFunctionPreferredCharacteristicId('function-temp', 'char-fahrenheit');
    await AppState().loadStates([d], [], ['function-temp']);
    await backend.idle();
    expect(backend.lastValueBodies.last.single['targetCharacteristicId'],
        'char-fahrenheit');

    d.states[0].characteristicId = 'char-fahrenheit';
    await AppState().loadStates([d], [], ['function-temp']);
    await backend.idle();
    expect(backend.lastValueBodies.last.single, {
      'deviceId': 'dev-1',
      'serviceId': 'svc-event',
      'columnName': 'temp',
    }, reason: 'nothing to convert');
  });

  test('a reading that needs a conversion of an unknown concept is read '
      'through device-command', () async {
    registerType();
    await Settings.setFunctionPreferredCharacteristicId('function-temp', 'char-fahrenheit');
    final d = device(['temp']);
    d.states[0].characteristicId = 'char-kelvin';
    backend.commandAnswers = {'function-temp': {'status_code': 200, 'message': 68}};

    await AppState().loadStates([d], [], ['function-temp']);
    await backend.idle();

    expect(backend.lastValueBodies, isEmpty);
    expect(d.states[0].value, 68);
  });

  test('a column last-values answers 400 alone shows empty, is not asked '
      'through device-command, and is asked alone next time', () async {
    registerType();
    final d = device(['a', 'bad']);
    backend.lastValues = {'a': {'time': '2026-12-01T10:00:00Z', 'value': 1}};
    backend.columnStatus = {'bad': 400};
    backend.commandAnswers = {
      'function-bad': {'status_code': 200, 'message': 9},
      'function-req': {'status_code': 200, 'message': 2},
    };

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(d.states[0].value, 1);
    expect(d.states[1].value, isNull, reason: 'no stored data, e.g. no table yet');
    expect(d.states[1].readRefused, isFalse);
    expect(d.states[1].transitioning, isFalse);
    expect(backend.commandFunctions, [
      ['function-req']
    ]);
    expect(columnsOf(backend.lastValueBodies.first), ['a', 'bad']);
    expect(backend.lastValueBodies.skip(1).map(columnsOf), unorderedEquals([['a'], ['bad']]));

    backend.lastValueBodies.clear();
    backend.columnStatus.clear();
    backend.lastValues['bad'] = {'time': '2026-12-01T09:00:00Z', 'value': 3};
    await AppState().loadStates([d], []);
    await backend.idle();

    expect(backend.lastValueBodies.map(columnsOf), unorderedEquals([['a'], ['bad']]),
        reason: 'one remembered column no longer fails the others');
    expect(d.states[1].value, 3);
    expect(d.states[1].lastMessageTime, DateTime.utc(2026, 12, 1, 9));
  });

  test('a converted column that fails alone is read through device-command', () async {
    registerType();
    AppState().platformFunctions['function-temp'] =
        PlatformFunction('function-temp', 'temp', 'concept-temp', 'Temperature');
    AppState().concepts['concept-temp'] =
        Concept('concept-temp', 'Temperature', 'char-celsius', []);
    final d = device(['a', 'temp']);
    d.states[1].characteristicId = 'char-kelvin';
    backend.lastValues = {'a': {'time': '2026-12-01T10:00:00Z', 'value': 1}};
    backend.columnStatus = {'temp': 400};
    backend.commandAnswers = {
      'function-temp': {'status_code': 200, 'message': 20},
      'function-req': {'status_code': 200, 'message': 2},
    };

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(d.states[0].value, 1);
    expect(d.states[1].value, 20, reason: 'device-command converts it');
    expect(backend.commandFunctions.expand((b) => b), contains('function-temp'));
  });

  test('each answer of a column asked alone is shown as it arrives', () async {
    registerType();
    final d = device(['a', 'bad', 'slow']);
    backend.lastValues = {
      'a': {'time': '2026-12-01T10:00:00Z', 'value': 1},
      'slow': {'time': '2026-12-01T10:00:00Z', 'value': 3},
    };
    backend.columnStatus = {'bad': 400};
    final slow = Completer<void>();
    backend.holdAlone['slow'] = slow;

    final load = AppState().loadStates([d], []);
    await until(() => d.states[0].value == 1);

    expect(d.states[0].value, 1, reason: 'not held back by the slow column');
    expect(d.states[0].transitioning, isFalse);
    expect(d.states[2].transitioning, isTrue);

    slow.complete();
    await load;
    expect(d.states[2].value, 3);
  });

  test('last-values refused with 403 falls back to device-command; refused '
      'there too marks the reading', () async {
    registerType();
    final d = device(['a']);
    backend.lastValuesStatus = 403;
    backend.commandAnswers = {
      'function-a': {'status_code': 200, 'message': 4},
      'function-req': {'status_code': 200, 'message': 2},
    };

    await AppState().loadStates([d], []);
    await backend.idle();
    expect(d.states[0].value, 4);
    expect(d.states[0].readRefused, isFalse);

    backend.batchStatus = 403;
    await AppState().loadStates([d], []);
    await backend.idle();

    expect(d.states[0].value, isNull);
    expect(d.states[0].readRefused, isTrue);
    expect(d.states[1].readRefused, isTrue, reason: 'the request reading too');
    expect(d.states[0].transitioning, isFalse, reason: 'no endless spinner');
    expect(AccountPermissions.instance.mayCommand, isTrue,
        reason: 'a refused read says nothing about controls');

    d.states[0].value = 5;
    expect(d.states[0].readRefused, isFalse, reason: 'a value clears the mark');
  });

  test('a per-command 403 marks only that reading', () async {
    registerType();
    final d = device([]);
    backend.commandAnswers = {
      'function-req': {'status_code': 403, 'message': 'forbidden'}
    };

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(d.states[0].readRefused, isTrue);
    expect(AccountPermissions.instance.mayCommand, isTrue,
        reason: 'one device refused says nothing about the account');
  });

  test('another last-values failure reads through device-command, which '
      'refusing then shows empty', () async {
    registerType();
    final d = device(['a', 'b']);
    backend.lastValuesStatus = 500;
    backend.commandAnswers = {
      'function-a': {'status_code': 200, 'message': 4},
      'function-b': {'status_code': 200, 'message': 5},
      'function-req': {'status_code': 200, 'message': 2},
    };

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(backend.lastValueBodies, hasLength(1));
    expect(backend.commandFunctions.expand((b) => b),
        containsAll(['function-a', 'function-b', 'function-req']));
    expect(d.states[0].value, 4);
    expect(d.states[1].value, 5);

    backend.batchStatus = 403;
    await AppState().loadStates([d], []);
    await backend.idle();

    expect(d.states[0].value, isNull);
    expect(d.states[0].readRefused, isFalse,
        reason: 'last-values did not refuse it, so it may still be readable');
    expect(d.states[0].transitioning, isFalse);
  });

  test('a last-values timeout reads through device-command; the request waits '
      'as long as device-command', () async {
    registerType();
    // The probe a timeout starts finds the platform.
    ApiAvailableService.probeOverride = () async => true;
    final d = device(['a']);
    backend.lastValuesFailure = DioExceptionType.receiveTimeout;
    backend.commandAnswers = {
      'function-a': {'status_code': 200, 'message': 4},
      'function-req': {'status_code': 200, 'message': 2},
    };

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(d.states[0].value, 4);
    expect(backend.lastValueTimeouts.single, greaterThanOrEqualTo(batchReceiveTimeout));
  });

  test('a path with * is read through device-command', () async {
    registerType();
    final d = device(['list.*.v']);
    backend.commandAnswers = {
      'function-list.*.v': {'status_code': 200, 'message': 7},
      'function-req': {'status_code': 200, 'message': 2},
    };

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(backend.lastValueBodies, isEmpty,
        reason: 'last-values answers the whole list, device-command its first element');
    expect(d.states[0].value, 7);
  });

  test('a stored list of one stays a list', () async {
    registerType();
    final d = device(['a']);
    backend.lastValues = {'a': {'time': '2026-12-01T10:00:00Z', 'value': [5]}};

    await AppState().loadStates([d], [], ['function-a']);
    await backend.idle();

    expect(d.states[0].value, [5]);
  });

  test('a reading whose concept is not loaded is read through device-command', () async {
    registerType();
    AppState().platformFunctions['function-temp'] =
        PlatformFunction('function-temp', 'temp', 'concept-temp', 'Temperature');
    final d = device(['temp']);
    d.states[0].characteristicId = 'char-kelvin';
    backend.commandAnswers = {'function-temp': {'status_code': 200, 'message': 21}};

    await AppState().loadStates([d], [], ['function-temp']);
    await backend.idle();

    expect(backend.lastValueBodies, isEmpty,
        reason: 'last-values would answer the value unconverted');
    expect(d.states[0].value, 21);
  });

  test('a column refused alone under a previous account is not remembered', () async {
    registerType();
    final d = device(['a', 'bad']);
    backend.lastValues = {'a': {'time': '2026-12-01T10:00:00Z', 'value': 1}};
    backend.columnStatus = {'bad': 400};
    final hold = Completer<void>();
    backend.holdAlone['bad'] = hold;

    final load = AppState().loadStates([d], [], ['function-a', 'function-bad']);
    await until(() => backend.lastValueBodies.any((b) => columnsOf(b).join() == 'bad'));
    AccountEpoch.advance();
    hold.complete();
    await load;

    backend.lastValueBodies.clear();
    backend.columnStatus.clear();
    await AppState().loadStates([d], [], ['function-a', 'function-bad']);
    await backend.idle();

    expect(columnsOf(backend.lastValueBodies.first), ['a', 'bad'],
        reason: 'asked together, as the new account knows nothing of it');
  });

  test('nothing is asked while platform calls are off', () async {
    registerType();
    final d = device(['a']);
    ApiAvailableService.setUnreachableForTest(true);
    addTearDown(() => ApiAvailableService.setUnreachableForTest(false));

    await AppState().loadStates([d], []);
    await backend.idle();

    expect(backend.lastValueBodies, isEmpty);
    expect(d.states[0].value, isNull);
    expect(d.states[0].transitioning, isFalse);
  });
}

/// Answers last-values per column and command batches per function.
class _Backend extends FakeBackend {
  Map<String, Map<String, dynamic>> lastValues = {};

  /// The status of a last-values request that holds one of these columns.
  Map<String, int> columnStatus = {};
  int lastValuesStatus = 200;
  DioExceptionType? lastValuesFailure;

  /// A last-values request of this column alone waits for its completer.
  final Map<String, Completer<void>> holdAlone = {};
  Map<String, Map<String, dynamic>> commandAnswers = {};
  int batchStatus = 200;

  final List<List<Map<String, dynamic>>> lastValueBodies = [];
  final List<Duration?> lastValueTimeouts = [];
  final List<List<String>> commandFunctions = [];
  int _open = 0;

  /// Waits until no request is open and the answers have been handed over.
  Future<void> idle() async {
    for (var i = 0; i < 100; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (_open == 0) return;
    }
  }

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final path = options.uri.path;
    if (path != _lastValues && path != _batch) {
      return super.fetch(options, requestStream, cancelFuture);
    }
    requests.add(options);
    _open++;
    try {
      final body = (jsonDecode(options.data as String) as List)
          .cast<Map<String, dynamic>>();
      if (path == _lastValues) {
        lastValueBodies.add(body);
        lastValueTimeouts.add(options.receiveTimeout);
        final hold = body.length == 1 ? holdAlone[body.single['columnName']] : null;
        if (hold != null) await hold.future;
        if (lastValuesFailure case final type?) {
          throw DioException(requestOptions: options, type: type);
        }
        if (lastValuesStatus != 200) return _json({'error': 'no'}, lastValuesStatus);
        for (final e in body) {
          final status = columnStatus[e['columnName']];
          if (status != null) return _json({'error': 'column'}, status);
        }
        return _json([for (final e in body) lastValues[e['columnName']]], 200);
      }
      commandFunctions.add([for (final c in body) c['function_id'] as String]);
      if (batchStatus != 200) return _json({'error': 'no'}, batchStatus);
      return _json([
        for (final c in body)
          commandAnswers[c['function_id']] ?? {'status_code': 502, 'message': 'none'}
      ], 200);
    } finally {
      _open--;
    }
  }

  ResponseBody _json(dynamic body, int status) => ResponseBody.fromString(
      jsonEncode(body), status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType]
      });
}
