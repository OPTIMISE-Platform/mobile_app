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

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/mgw.dart';
import 'package:mobile_app/models/network.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/widgets/shared/no_permission.dart';
import 'package:mobile_app/widgets/shared/slice_position.dart';
import 'package:mobile_app/widgets/tabs/sensors/switch_tile.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/detail_page.dart';
import 'package:mobile_app/widgets/tabs/shared/device_list_item.dart';
import 'package:mobile_app/widgets/tabs/shared/group_list_item.dart';

import 'golden_helper.dart';
import 'sensor_switch_fixture.dart';

/// An account the platform refuses device commands sees readings only.
/// Devices behind a local gateway keep their controls.
void main() {
  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  setUp(() => AccountPermissions.instance.resetForTest());

  tearDown(() {
    resetAppStateForGolden();
    resetGoldenBackend();
    AccountPermissions.instance.resetForTest();
  });

  void refuseCommands() => AccountPermissions.instance
      .noteRefused(GatedAction.deviceCommand, AccountEpoch.current);

  DeviceInstance plug(String id, {bool value = true}) {
    final d = DeviceInstance(id, '$id-local', id, null, 'plug', false,
        'owner-1', id, DeviceConnectionStatus.online);
    DeviceState state(String function, bool controlling, dynamic v) =>
        DeviceState(v, 'svc', 'group-1', function, null, controlling, null,
            null, id, 'on', null,
            aspectIds: const ['power'])
          ..deviceInstance = d;
    d.states
      ..add(state(onOffFunction, false, value))
      ..add(state(setOnFunction, true, null))
      ..add(state(setOffFunction, true, null));
    return d;
  }

  void behindGateway(DeviceInstance d) {
    AppState().networks.add(Network('network-1', 'Home', false, [d.local_id],
        [], DeviceConnectionStatus.online, '', 'owner-1')
      ..localGateways = [
        MGW('gw.local', 'gw', '', '10.0.0.2', networkId: 'network-1')
      ]);
  }

  Finder rowToggle() => find.descendant(
      of: find.byType(DeviceListItem), matching: find.byType(IconButton));

  testWidgets('a device row offers its toggle only to an account that may '
      'send commands, or behind a gateway', (tester) async {
    await warmUpMgwStorage(tester);
    registerOnOffFunctions();
    Future<void> pump(DeviceInstance d) => pumpGolden(tester,
        Scaffold(body: DeviceListItem(d, null, position: SlicePosition.only)),
        dark: false);

    await pump(plug('a'));
    expect(rowToggle(), findsOneWidget);

    refuseCommands();
    await tester.pump();
    expect(rowToggle(), findsNothing, reason: 'the row follows the answer');

    final local = plug('b');
    behindGateway(local);
    await pump(local);
    expect(rowToggle(), findsOneWidget, reason: 'the gateway takes the command');
  });

  testWidgets('a group row loses its switch when commands are refused',
      (tester) async {
    await warmUpMgwStorage(tester);
    registerOnOffFunctions();
    final group = plugGroup('hall', ['class-plug'])..prepareStates();
    group.states.firstWhere((s) => s.functionId == onOffFunction).value = [true];

    await pumpGolden(tester,
        Scaffold(body: GroupListItem(group, null, position: SlicePosition.only)),
        dark: false);
    expect(find.descendant(of: find.byType(GroupListItem), matching: find.byType(IconButton)),
        findsOneWidget);

    refuseCommands();
    await tester.pump();
    expect(find.descendant(of: find.byType(GroupListItem), matching: find.byType(IconButton)),
        findsNothing);
  });

  testWidgets('the detail page shows readings only, and keeps the controls '
      'behind a gateway', (tester) async {
    registerOnOffFunctions();
    AppState().deviceTypes['plug'] = plugType('plug');
    final d = plug('fan');
    AppState().devices.add(d);
    refuseCommands();

    await pumpGolden(tester, DetailPage(d, null), dark: false);
    // After the page's own value load, which fails without a backend.
    d.states.first.value = true;
    d.notifyStateChanged();
    await tester.pump();

    expect(find.byType(Switch), findsNothing);
    expect(find.text('Control'), findsNothing);
    expect(find.text('On'), findsOneWidget, reason: 'the reading as text');

    behindGateway(d);
    d.notifyStateChanged();
    await tester.pump();
    expect(find.byType(Switch), findsOneWidget);
  });

  testWidgets('a reading the platform refused shows that instead of a value',
      (tester) async {
    registerOnOffFunctions();
    AppState().deviceTypes['plug'] = plugType('plug');
    final d = plug('fan');
    AppState().devices.add(d);

    await pumpGolden(tester, DetailPage(d, null), dark: false);
    d.states.first
      ..value = null
      ..transitioning = false
      ..readRefused = true;
    d.notifyStateChanged();
    await tester.pump();

    expect(find.byType(NoPermissionValue), findsOneWidget);
    expect(find.byType(Switch), findsNothing,
        reason: 'a value nobody may read switches nothing');
  });

  testWidgets('a switch tile whose reading was refused says so', (tester) async {
    await pumpGolden(
        tester,
        const Scaffold(
            body: SwitchTileFooter(
                reading: OnOffReading.unknown,
                busy: false,
                onToggle: null,
                refused: true)),
        dark: false);
    expect(find.text(noPermissionText), findsOneWidget);
  });
}
