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
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/live/live_values.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/widgets/shared/slice_position.dart';
import 'package:mobile_app/widgets/tabs/shared/device_list_item.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';
import 'live_views_support.dart';

void main() {
  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  final made = <RecordingConnection>[];

  setUp(() async {
    made.clear();
    recordConnectionsInto(made);
    // The test account is on optimise, which has a live broker, so the
    // devices are watched through it.
    expect(Settings.getPlatform(), same(PlatformConfig.optimise));
    LiveValues.cloudBrokerUrl = LiveValues.platformBrokerUrl;
    LiveValues.instance.lingerForTest = LiveValues.linger;
  });

  tearDown(() {
    LiveValues.cloudBrokerUrl = () => null;
    LiveValues.instance.lingerForTest = Duration.zero;
    restoreConnections();
    resetAppStateForGolden();
    resetGoldenBackend();
  });

  // The rows are swapped inside one mounted tree, as a reload of the list does.
  Widget list(ValueNotifier<List<DeviceInstance>> devices) => Scaffold(
        body: ValueListenableBuilder(
          valueListenable: devices,
          builder: (_, shown, __) => ListView(children: [
            for (final d in shown) DeviceListItem(d, null, position: SlicePosition.only, key: ValueKey(d.id)),
          ]),
        ),
      );

  testWidgets('a device row watches its device while it is built', (tester) async {
    serveGoldenBackend(FakeBackend());
    final first = testDevice('dev-1'), second = testDevice('dev-2');

    final shown = ValueNotifier([first, second]);
    addTearDown(shown.dispose);
    await pumpGolden(tester, list(shown), dark: false);
    expect(made, hasLength(1));
    expect(made.single.topics, {cloudTopic(first), cloudTopic(second)});

    // A reload hands the row a new object of the same device: the subscription
    // stays and no second connection is made.
    final reloaded = testDevice('dev-1');
    shown.value = [reloaded, second];
    await tester.pump();
    expect(made, hasLength(1));
    expect(made.single.topics, {cloudTopic(first), cloudTopic(second)});

    // A row that leaves the list releases its device.
    shown.value = [reloaded];
    await tester.pump();
    expect(made.single.topics, {cloudTopic(reloaded)});

    await tester.pumpWidget(const SizedBox());
    expect(made.single.topics, isEmpty);
    // The connection stays a moment for rows that come back, then closes.
    expect(made.single.disconnects, 0);
    await tester.pump(LiveValues.linger);
    expect(made.single.disconnects, 1);
  });
}
