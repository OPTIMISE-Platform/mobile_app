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
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/function.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/detail_page.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';

const _lastValues = '/db/v3/last-values';
const _getLevel = 'urn:infai:ses:measuring-function:level';

/// A device page asks again for a connection state the list loaded as offline,
/// before it decides not to read the device. One testWidgets per file: a
/// memoized Dio future from an earlier test would not resolve here.
void main() {
  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  tearDown(() {
    resetAppStateForGolden();
    resetGoldenBackend();
  });

  testWidgets('a device the list took as offline is asked again and read when the platform has it online', (tester) async {
    AppState().platformFunctions[_getLevel] = PlatformFunction(_getLevel, 'Get-Level', '', 'Level');
    final d = DeviceInstance('dev-1', 'dev-1-local', 'Gas meter', null, 'type-1', false, 'owner-1', 'Gas meter',
        DeviceConnectionStatus.offline);
    AppState().devices.add(d);
    final reading = DeviceState(null, 'svc-level', 'group-1', _getLevel, null, false, null, null, d.id, 'level', 'group-1')
      ..deviceInstance = d;
    d.states.add(reading);
    final backend = FakeBackend()
      ..serveJson('GET', '/device-repository/extended-devices', 200, [deviceJson(d.id, d.name)])
      ..serveJson('POST', _lastValues, 200, [
        {'time': DateTime.now().toUtc().toIso8601String(), 'value': 42}
      ]);
    serveGoldenBackend(backend);

    await pumpGolden(tester, DetailPage(d, null), dark: false);
    // Not settled: the page keeps a ticking time.
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(d.connection_state, DeviceConnectionStatus.online);
    expect(backend.requests.where((r) => r.uri.path == _lastValues), hasLength(1),
        reason: 'a device taken as offline gets no values asked');
    expect(reading.value, 42);
  });
}
