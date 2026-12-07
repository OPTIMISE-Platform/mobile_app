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

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:isar_community/isar.dart';
import 'package:mobile_app/app_initializer.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/cache_helper.dart';
import 'package:mobile_app/services/favorites_migration.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/widgets/shared/favorize_button.dart';
import 'package:path_provider/path_provider.dart';

import 'fake_backend.dart';
import 'golden_helper.dart';
import 'test_helper.dart';

const _a = 'aaaaaaaaaaa1';
const _b = 'bbbbbbbbbbb2';
const _accountA = 'user-a';
const _accountB = 'smartador:user-b';

Box<String> get _settingsBox => Hive.box<String>('settings.box');

DeviceInstance _device(String id) =>
    DeviceInstance.fromJson(deviceJson(id, 'Device $id'));

Future<Set<String>> _ids(Isar db) async =>
    (await db.deviceInstances.where().idProperty().findAll()).toSet();

/// Accounts A and B, each on a slot of its own.
Future<void> _register() => _settingsBox.put(
    AccountRegistry.storageKey,
    AccountRegistry.encode({
      _accountA: const AccountEntry(slot: _a, platformId: 'optimise'),
      _accountB: const AccountEntry(slot: _b, platformId: 'smartador'),
    }));

/// The commit point of a switch: the epoch, and the key right after it.
void _commit(String account) {
  AccountEpoch.advance();
  unawaited(_settingsBox.put('account', account));
}

Future<void> _switchTo(String account, String slot) async {
  _commit(account);
  await AccountDb.swap(slot);
}

void main() {
  late String docs;

  setUpAll(() async {
    await setUpGoldenEnvironment();
    await initTestIsarCore();
    docs = (await getApplicationDocumentsDirectory()).path;
    Auth().loggedIn = true;
  });

  tearDownAll(() => Auth().loggedIn = false);

  setUp(() async {
    await pinTestServers();
    await _register();
    await Settings.setFavoritesMoved(true, slot: _a);
    await Settings.setFavoritesMoved(true, slot: _b);
    await Settings.setDeviceGroupsCachedWithAspectLists(true, slot: _a);
  });

  tearDown(() async {
    CacheHelper.afterDeviceChunkForTest = null;
    resetGoldenBackend();
    await AccountDb.closeAllForTest();
    for (final slot in [AccountSlots.legacy, _a, _b]) {
      await AccountDb.delete(slot);
    }
  });

  test("a database from before slots opens with its rows, without a request",
      () async {
    final legacy = await Isar.open(accountDbSchemas, directory: docs);
    await legacy.writeTxn(() => legacy.deviceInstances
        .putAll([_device('old-1'), _device('old-2')]));
    await legacy.close();
    // An installation from before slots: an account, no registry.
    await Settings.clear();
    await _settingsBox.put('account', 'user-old');
    await Settings.close();
    await Settings.init();
    final backend = FakeBackend();
    serveGoldenBackend(backend);

    await AppInitializer.openCache();

    expect(AccountRegistry.entryOf('user-old')?.slot, AccountSlots.legacy);
    expect(isar!.name, Isar.defaultName);
    expect(isar!.directory, docs);
    expect(await _ids(isar!), {'old-1', 'old-2'});
    expect(backend.requests, isEmpty);
    expect(await ActiveSlotSignal.read(), AccountSlots.legacy);
  });

  test("each slot keeps its rows across switches A, B and back to A",
      () async {
    await _switchTo(_accountA, _a);
    expect(
        await AccountDb.writeIfCurrent(AccountEpoch.current,
            (db) => db.deviceInstances.putAll([_device('a1'), _device('a2')])),
        isTrue);
    await _switchTo(_accountB, _b);
    expect(
        await AccountDb.writeIfCurrent(
            AccountEpoch.current, (db) => db.deviceInstances.put(_device('b1'))),
        isTrue);
    await AccountDb.whenRetired();
    expect(AccountDb.isOpen(_a), isFalse,
        reason: "the replaced database closes once nothing refreshes");

    await _switchTo(_accountA, _a);

    expect(isar!.name, 'acct_$_a');
    expect(await _ids(isar!), {'a1', 'a2'});
    expect(await _ids(await AccountDb.open(_b)), {'b1'});
  });

  test("a write for the new account before the swap lands in neither database",
      () async {
    await _switchTo(_accountA, _a);
    final dbA = isar!;
    _commit(_accountB);

    expect(
        await AccountDb.writeIfCurrent(
            AccountEpoch.current, (db) => db.deviceInstances.put(_device('b1'))),
        isFalse);

    await AccountDb.swap(_b);
    expect(await _ids(isar!), isEmpty);
    await AccountDb.whenRetired();
    expect(dbA.isOpen, isFalse);
    expect(await _ids(await AccountDb.open(_a)), isEmpty);
  });

  test("a device refresh started on A that ends after the swap writes nothing "
      "into B", () async {
    final backend = FakeBackend();
    serveGoldenBackend(backend);
    await _switchTo(_accountA, _a);
    backend.serveDevicesPaged(
        [for (var i = 0; i < 1200; i++) deviceJson('d$i', 'Device $i')]);
    var chunks = 0;
    CacheHelper.afterDeviceChunkForTest = () async {
      if (++chunks == 1) await _switchTo(_accountB, _b);
    };

    expect(await CacheHelper.refreshDevicesInBackgroundForTest(), isFalse);

    expect(chunks, 1);
    expect(await isar!.deviceInstances.count(), 0);
    expect(Settings.getCacheUpdated('devices', slot: _b), isNull);
    expect(Settings.getCacheUpdated('devices', slot: _a), isNull);
    await AccountDb.whenRetired();
    expect(AccountDb.isOpen(_a), isFalse);
    expect(await (await AccountDb.open(_a)).deviceInstances.count(), 500,
        reason: "the chunk written before the switch stays with A");
  });

  test("a favorite toggled during a swap is not written to B", () async {
    await _switchTo(_accountA, _a);
    await AccountDb.open(_b);
    final device = _device('d1');

    final click = FavorizeButton(device, null).click();
    _commit(_accountB);
    await AccountDb.swap(_b);
    await click;

    expect(await _ids(isar!), isEmpty);
    expect(Settings.getFavoriteDeviceIds(), isEmpty,
        reason: "B's list does not take A's tap");
  });

  test("the favorites migration started under A writes nothing once B is in "
      "use", () async {
    // Only the legacy slot can hold favorites on its rows.
    await _settingsBox.put(
        AccountRegistry.storageKey,
        AccountRegistry.encode({
          _accountA: const AccountEntry(
              slot: AccountSlots.legacy, platformId: 'optimise'),
          _accountB: const AccountEntry(slot: _b, platformId: 'smartador'),
        }));
    await _switchTo(_accountA, AccountSlots.legacy);
    await Settings.setFavoritesMoved(false, slot: AccountSlots.legacy);
    await isar!.writeTxn(
        () => isar!.deviceInstances.put(_device('fav')..favorite = true));

    final run = FavoritesMigration.run();
    _commit(_accountB);
    await run;

    expect(Settings.getFavoriteDeviceIds(), isEmpty,
        reason: "B's list does not take A's rows");
    expect(Settings.getFavoritesMoved(slot: AccountSlots.legacy), isFalse,
        reason: "A's rows are moved by a later run under A");
  });

  test("a close waits for the running transaction and refuses later writes",
      () async {
    await _switchTo(_accountA, _a);
    final dbA = isar!;
    final entered = Completer<void>();
    final release = Completer<void>();
    final running =
        AccountDb.writeIfCurrent(AccountEpoch.current, (db) async {
      entered.complete();
      await release.future;
      await db.deviceInstances.put(_device('a1'));
    });
    await entered.future;
    var closed = false;
    final close = AccountDb.close(_a).whenComplete(() => closed = true);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(closed, isFalse);
    final late =
        AccountDb.writeTo(dbA, () => dbA.deviceInstances.put(_device('a2')));

    release.complete();
    expect(await running, isTrue);
    expect(await late, isFalse, reason: "no write starts on a closing database");
    expect(await close, isTrue);
    expect(dbA.isOpen, isFalse);
    expect(await _ids(await AccountDb.open(_a)), {'a1'});
  });

  test("deleting a slot removes its files and no others", () async {
    await AccountDb.open(AccountSlots.legacy);
    await AccountDb.open(_a);
    await AccountDb.open(_b);
    File file(String name) => File('$docs/$name');
    expect(file('acct_$_a.isar').existsSync(), isTrue);
    expect(file('acct_$_a.isar-lck').existsSync(), isTrue);

    await AccountDb.delete(_a);

    expect(file('acct_$_a.isar').existsSync(), isFalse);
    expect(file('acct_$_a.isar-lck').existsSync(), isFalse);
    expect(AccountDb.isOpen(_a), isFalse);
    expect(file('acct_$_b.isar').existsSync(), isTrue);
    expect(file('acct_$_b.isar-lck').existsSync(), isTrue);
    expect(file('default.isar').existsSync(), isTrue);
    expect(AccountDb.isOpen(_b), isTrue);
    expect(AccountDb.isOpen(AccountSlots.legacy), isTrue);
  });

  test("the controls engine opens the slot the app signalled", () async {
    final signal = File('$docs/${ActiveSlotSignal.fileName}');
    if (signal.existsSync()) signal.deleteSync();
    expect((await AccountDb.followSignal()).name, Isar.defaultName);

    await ActiveSlotSignal.write(_b);
    expect((await AccountDb.followSignal()).name, 'acct_$_b');
    expect(AccountDb.activeSlot, _b);
    await AccountDb.whenRetired();
    expect(AccountDb.isOpen(AccountSlots.legacy), isFalse);
  });
}
