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

@Tags(['isar'])
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:isar_community/isar.dart';
import 'package:mobile_app/app_initializer.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:path_provider/path_provider.dart';

import 'fake_auth_server.dart';
import 'fake_backend.dart' show deviceJson;
import 'golden_helper.dart';
import 'test_helper.dart';

Box<String> get _settingsBox => Hive.box<String>('settings.box');

DeviceInstance _device(String id) =>
    DeviceInstance.fromJson(deviceJson(id, 'Device $id'));

Future<Set<String>> _ids(Isar db) async =>
    (await db.deviceInstances.where().idProperty().findAll()).toSet();

Future<T> _within<T>(Future<T> future) =>
    future.timeout(const Duration(seconds: 10));

void main() {
  late String docs;
  late FakeAuthServer server;
  late SecureStore store;

  String slotOf(String key) => AccountRegistry.entryOf(key)!.slot;

  Future<String?> header() async =>
      (await _within(Auth().getHeaders()))['authorization'];

  Future<void> login(String user, [PlatformConfig? platform]) =>
      _within(Auth().login(user, 'pw', platform: platform));

  Future<void> put(String id) async {
    expect(
        await AccountDb.writeIfCurrent(
            AccountEpoch.current, (db) => db.deviceInstances.put(_device(id))),
        isTrue);
  }

  setUpAll(() async {
    await setUpGoldenEnvironment();
    await initTestIsarCore();
    docs = (await getApplicationDocumentsDirectory()).path;
  });

  setUp(() async {
    await pinTestServers();
    server = FakeAuthServer()..install();
    server.onToken = (form) async {
      final user = form['username'] ?? 'unused';
      return tokens('tok-$user', sub: user);
    };
    store = SecureStore()..install();
    LegacyIdentityStore().install();
    Auth.serverAvailableOverride = () async => true;
    ApiAvailableService.probeOverride = () async => true;
    await Settings.clear();
    await ActiveSlotSignal.write(AccountSlots.legacy);
  });

  tearDown(() async {
    await pumpEventQueue();
    await _within(Auth().deletionsForTest);
    FakeAuthServer.uninstall();
    LegacyIdentityStore.uninstall();
    Auth.serverAvailableOverride = null;
    await Auth().resetForTest();
    ApiAvailableService.resetForTest();
    resetGoldenBackend();
    final slots = {AccountSlots.legacy, ...AccountRegistry.entries.values.map((e) => e.slot)};
    await AccountDb.closeAllForTest();
    for (final slot in slots) {
      await AccountDb.delete(slot);
    }
    await Settings.clear();
    await Settings.setAccount('test-account', slot: AccountSlots.legacy);
  });

  test("whoever the switch tells reads the database of the new account",
      () async {
    await AccountDb.openActive();
    await login('a');
    await put('a1');
    final seen = <(String?, String, Future<Set<String>>)>[];
    void record() {
      final db = isar!;
      seen.add((Settings.getAccount(), db.name, _ids(db)));
    }

    Auth().addListener(record);
    addTearDown(() => Auth().removeListener(record));

    await login('b', PlatformConfig.smartador);
    await put('b1');
    expect(await _within(Auth().switchTo('a')), AccountSwitch.switched);

    final told = {for (final (account, name, _) in seen) (account, name)};
    expect(told, containsAll([
      ('smartador:b', AccountSlots.isarName(slotOf('smartador:b'))),
      ('a', AccountSlots.isarName(AccountSlots.legacy)),
    ]));
    for (final (account, name, ids) in seen) {
      expect(name, AccountSlots.isarName(slotOf(account!)),
          reason: "told while $account is in use");
      expect(await ids, isNot(contains(account == 'a' ? 'b1' : 'a1')));
    }
    expect(await _ids(isar!), {'a1'});
  });

  test("an installation from before slots keeps its login and data through a "
      "switch to a second account and back", () async {
    final legacy = await Isar.open(accountDbSchemas, directory: docs);
    await legacy.writeTxn(() => legacy.deviceInstances
        .putAll([_device('old-1'), _device('old-2')]));
    await legacy.close();
    // As the version before slots left it: an account, its login and
    // favorites, no registry.
    await _settingsBox.put('account', 'user-old');
    await Settings.close();
    await Settings.init();
    await Settings.setFavoriteDeviceIds({'old-1'});
    await Settings.setCredentialsStored(true);
    store.put(credentials('tok-old', sub: 'user-old'));

    await AppInitializer.openCache();
    await _within(Auth().init());

    expect(Auth().loggedIn, isTrue);
    expect(Settings.activeSlot(), AccountSlots.legacy);
    expect(await header(), 'Bearer tok-old');

    await login('b', PlatformConfig.smartador);
    final slotB = slotOf('smartador:b');
    expect(slotB, isNot(AccountSlots.legacy));
    expect(isar!.name, AccountSlots.isarName(slotB));
    expect(await _ids(isar!), isEmpty);
    expect(Settings.getFavoriteDeviceIds(), isEmpty);
    expect(await ActiveSlotSignal.read(), slotB);
    expect(await header(), 'Bearer tok-b');

    // Back without the network.
    Auth.serverAvailableOverride = () async => false;
    expect(await _within(Auth().switchTo('user-old')), AccountSwitch.switched);

    expect(Settings.getAccount(), 'user-old');
    expect(isar!.name, Isar.defaultName);
    expect(await _ids(isar!), {'old-1', 'old-2'});
    expect(Settings.getFavoriteDeviceIds(), {'old-1'});
    expect(await ActiveSlotSignal.read(), AccountSlots.legacy);
    expect(await header(), 'Bearer tok-old');
    expect(store.stored?.accessToken, 'tok-old');
    expect(Auth().signedInAccounts(), {'user-old', 'smartador:b'});
  });
}
