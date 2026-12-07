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

import "dart:convert";
import "dart:math";

import "package:flutter_test/flutter_test.dart";
import "package:hive/hive.dart";
import "package:isar_community/isar.dart";
import "package:mobile_app/config/platforms.dart";
import "package:mobile_app/services/account_registry.dart";
import "package:mobile_app/services/auth.dart";
import "package:mobile_app/services/cache_helper.dart";
import "package:mobile_app/services/settings.dart";
import "package:mobile_app/shared/error_reporter.dart";

import "test_helper.dart";

Box<String> get _settingsBox => Hive.box<String>("settings.box");
Box<String> get _marksBox => Hive.box<String>("secure_storage_marks.box");

Map<String, Object?> _storedRegistry() =>
    jsonDecode(_settingsBox.get(AccountRegistry.storageKey)!)
        as Map<String, Object?>;

/// Restarts Settings on the files as they are, as a new app start does.
Future<void> _restart() async {
  await Settings.close();
  await Settings.init();
}

void main() {
  setUpAll(() {
    setUpTestEnvironment();
    ErrorReporter.present = (_) {};
  });
  setUp(() async {
    await Settings.init();
  });
  tearDown(() async {
    await Settings.clear();
    await Settings.close();
  });

  group("the storage names", () {
    const slot = "abcdefghij12";

    test("of the legacy slot are those of an installation from before slots",
        () async {
      const legacy = AccountSlots.legacy;
      expect(AccountSlots.isarName(legacy), Isar.defaultName);
      expect(AccountSlots.credentialsKey(legacy), Auth.storageKeys.credentials);
      expect(AccountSlots.credentialsStoredMark(legacy),
          "auth_credentials_stored");
      expect(AccountSlots.signedOutMark(legacy), "auth_signed_out");
      expect(AccountSlots.keyOf("cacheUpdated_devices", legacy),
          "cacheUpdated_devices");
      expect(AccountSlots.httpCacheSuffix(legacy), "");
      final file = await CacheHelper.getCacheFile(
          customSuffix: AccountSlots.httpCacheSuffix(legacy));
      expect(file, endsWith("/cache.box"));
    });

    test("of another slot carry it", () async {
      expect(AccountSlots.isarName(slot), "acct_$slot");
      expect(AccountSlots.credentialsKey(slot), "auth_credentials@$slot");
      expect(AccountSlots.credentialsStoredMark(slot),
          "auth_credentials_stored@$slot");
      expect(AccountSlots.signedOutMark(slot), "auth_signed_out@$slot");
      expect(AccountSlots.keyOf("account_wipe_pending", slot),
          "account_wipe_pending@$slot");
      final file = await CacheHelper.getCacheFile(
          customSuffix: AccountSlots.httpCacheSuffix(slot));
      expect(file, endsWith("/cache@$slot.box"));
    });

    test("give back the slot of a key", () {
      expect(AccountSlots.slotOfKey("cacheUpdated_devices"), AccountSlots.legacy);
      expect(AccountSlots.slotOfKey("cacheUpdated_devices@$slot"), slot);
    });

    test("take only the legacy slot or twelve lowercase letters and digits",
        () {
      expect(AccountSlots.isValid(AccountSlots.legacy), isTrue);
      expect(AccountSlots.isValid(slot), isTrue);
      for (final bad in [
        "",
        "abcdefghij1",
        "abcdefghij123",
        "ABCDEFGHIJ12",
        "../../../etc",
        "abcdefghij/2",
        "abcdefghij@2",
      ]) {
        expect(AccountSlots.isValid(bad), isFalse, reason: bad);
      }
    });

    test("a new slot is valid and not one already taken", () {
      // A generator that repeats itself: the first draw is taken.
      final first = AccountSlots.newSlot(const [], Random(7));
      final again = AccountSlots.newSlot([first], Random(7));
      expect(AccountSlots.isValid(first), isTrue);
      expect(first, isNot(AccountSlots.legacy));
      expect(again, isNot(first));
      expect(AccountSlots.isValid(again), isTrue);
    });
  });

  group("the platform of an account key", () {
    test("inverts the key of every platform", () {
      for (final platform in PlatformConfig.all) {
        expect(PlatformConfig.ofAccountKey(platform.accountKey("sub-1")),
            same(platform), reason: platform.id);
      }
    });

    test("is optimise for a sub with a colon that names no other platform",
        () {
      expect(PlatformConfig.ofAccountKey("f:provider:user"),
          same(PlatformConfig.optimise));
      expect(PlatformConfig.ofAccountKey("optimise:x"),
          same(PlatformConfig.optimise));
      expect(PlatformConfig.ofAccountKey(":x"), same(PlatformConfig.optimise));
    });
  });

  group("the stored registry", () {
    test("leaves out what is not a well-formed entry", () {
      final decoded = AccountRegistry.decode(jsonEncode({
        "a": {"slot": AccountSlots.legacy, "platform": "optimise", "lastUsed": 1},
        "bad-slot": {"slot": "../x", "platform": "optimise"},
        "no-platform": {"slot": "abcdefghij12"},
        "bad-name": {"slot": "abcdefghij13", "platform": "optimise", "username": 3},
        "bad-time": {"slot": "abcdefghij14", "platform": "optimise", "lastUsed": "1"},
        "": {"slot": "abcdefghij15", "platform": "optimise"},
        "not-a-map": 5,
      }))!;
      expect(decoded.keys, ["a"]);
      expect(decoded["a"],
          const AccountEntry(slot: AccountSlots.legacy, platformId: "optimise", lastUsed: 1));
    });

    test("that is not a JSON object reads as none", () {
      expect(AccountRegistry.decode("{not json"), isNull);
      expect(AccountRegistry.decode("[]"), isNull);
    });

    test("keeps one account per slot, the most recently used", () {
      final decoded = AccountRegistry.decode(jsonEncode({
        "a": {"slot": "abcdefghij12", "platform": "optimise", "lastUsed": 5},
        "b": {"slot": "abcdefghij12", "platform": "optimise", "lastUsed": 9},
        "c": {"slot": "abcdefghij12", "platform": "optimise", "lastUsed": 2},
      }))!;
      expect(decoded.keys, ["b"]);
    });

    test("round-trips through its encoding", () {
      final entries = {
        "a": const AccountEntry(
            slot: AccountSlots.legacy, platformId: "optimise", lastUsed: 3),
        "smartador:b": const AccountEntry(
            slot: "abcdefghij12",
            platformId: "smartador",
            username: "user-b",
            lastUsed: 4),
      };
      expect(AccountRegistry.decode(AccountRegistry.encode(entries)), entries);
    });

    test("is read again after a write that bypassed it", () async {
      await Settings.setAccount("sub-1");
      expect(AccountRegistry.entries.keys, ["sub-1"]);

      await _settingsBox.put(
          AccountRegistry.storageKey,
          AccountRegistry.encode({
            "sub-2": const AccountEntry(
                slot: AccountSlots.legacy, platformId: "optimise"),
          }));
      expect(AccountRegistry.entries.keys, ["sub-2"]);

      await Settings.clear();
      expect(AccountRegistry.entries, isEmpty);
    });

    test("an unreadable value makes the account fall back to its key",
        () async {
      await _settingsBox.putAll({
        "account": "smartador:sub-1",
        AccountRegistry.storageKey: "{broken",
      });
      expect(AccountRegistry.entries, isEmpty);
      expect(Settings.getPlatform(), same(PlatformConfig.smartador));
      expect(Settings.activeSlot(), AccountSlots.legacy);
    });
  });

  group("activating an account", () {
    test("puts the first one on the legacy slot while no registry was written",
        () {
      final result = AccountRegistry.activated({}, "smartador:a",
          username: "user-a", now: 100, legacyFree: true);
      expect(result, {
        "smartador:a": const AccountEntry(
            slot: AccountSlots.legacy,
            platformId: "smartador",
            username: "user-a",
            lastUsed: 100),
      });
    });

    test("keeps the slot and the known username of the one already there", () {
      final entries = {
        "a": const AccountEntry(
            slot: "abcdefghij12",
            platformId: "optimise",
            username: "user-a",
            lastUsed: 100),
      };
      final result = AccountRegistry.activated(entries, "a", now: 200);
      expect(result["a"],
          const AccountEntry(
              slot: "abcdefghij12",
              platformId: "optimise",
              username: "user-a",
              lastUsed: 200));
    });

    test("orders it after every other, also with the clock set back", () {
      final entries = {
        "a": const AccountEntry(
            slot: AccountSlots.legacy, platformId: "optimise", lastUsed: 500),
        "b": const AccountEntry(
            slot: "abcdefghij12", platformId: "optimise", lastUsed: 900),
      };
      final result = AccountRegistry.activated(entries, "a", now: 100);
      expect(result["a"]!.lastUsed, 901);
      expect(result["b"], entries["b"]);
    });

    test("of another account puts it on a new slot and keeps the previous one",
        () {
      final entries = {
        "a": const AccountEntry(
            slot: AccountSlots.legacy, platformId: "optimise", lastUsed: 100),
      };
      final result =
          AccountRegistry.activated(entries, "smartador:b", now: 200);
      expect(result["a"], entries["a"]);
      final slot = result["smartador:b"]!.slot;
      expect(slot, isNot(AccountSlots.legacy));
      expect(AccountSlots.isValid(slot), isTrue);
    });

    test("does not keep a slot whose deletion is pending for a login, nor "
        "hand it out to another account", () {
      const pending = "abcdefghij12";
      final entries = {
        "a": const AccountEntry(slot: pending, platformId: "optimise"),
      };
      // A generator that repeats itself: its first draw is the pending slot.
      final first = AccountSlots.newSlot(const [], Random(7));
      final reserved = [first, pending];

      final again = AccountRegistry.registered(entries, "a",
          legacyFree: false, reserved: reserved, random: Random(7))["a"]!;
      final other = AccountRegistry.registered({}, "b",
          legacyFree: false, reserved: reserved, random: Random(7))["b"]!;

      expect(again.slot, isNot(anyOf(pending, first)));
      expect(other.slot, isNot(anyOf(pending, first)));
    });

    test("does not hand out the legacy slot once a registry was written, also "
        "when it is empty", () {
      final slot = AccountRegistry.activated({}, "a", now: 100)["a"]!.slot;
      expect(slot, isNot(AccountSlots.legacy));
    });
  });

  group("the migration", () {
    test("puts the account of an installation from before slots on the "
        "legacy slot, with the platform its key names", () async {
      await _settingsBox.put("account", "sub-1");
      await _restart();

      expect(_storedRegistry().keys, ["sub-1"]);
      final entry = AccountRegistry.entryOf("sub-1")!;
      expect(entry.slot, AccountSlots.legacy);
      expect(entry.platformId, PlatformConfig.optimise.id);
      expect(Settings.getPlatform(), same(PlatformConfig.optimise));
      expect(Settings.activeSlot(), AccountSlots.legacy);
    });

    test("takes the account's platform from its key, not from a login choice "
        "changed after it signed out", () async {
      // As the platform choice before the registry left the box.
      await _settingsBox.putAll({"account": "sub-1", "platform": "smartador"});
      await _restart();

      expect(AccountRegistry.entryOf("sub-1")!.platformId,
          PlatformConfig.optimise.id);
      expect(Settings.getPlatform(), same(PlatformConfig.optimise));
      expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
    });

    test("moves the login choice to its own key", () async {
      await _settingsBox.put("platform", "smartador");
      await _restart();

      expect(_settingsBox.containsKey("platform"), isFalse);
      expect(_settingsBox.get("login_platform"), "smartador");
      expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
    });

    test("keeps a login choice already moved, and drops the earlier key",
        () async {
      await _settingsBox
          .putAll({"platform": "optimise", "login_platform": "smartador"});
      await _restart();

      expect(_settingsBox.containsKey("platform"), isFalse);
      expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
    });

    test("writes nothing without an account; the first one takes the legacy "
        "slot", () async {
      await _restart();
      expect(_settingsBox.containsKey(AccountRegistry.storageKey), isFalse);

      await Settings.setAccount("smartador:sub-1");

      final entry = AccountRegistry.entryOf("smartador:sub-1")!;
      expect(entry.slot, AccountSlots.legacy);
      expect(entry.platformId, PlatformConfig.smartador.id);
    });

    test("leaves a registry alone", () async {
      final raw = AccountRegistry.encode({
        "sub-1": const AccountEntry(
            slot: "abcdefghij12", platformId: "optimise", lastUsed: 1),
      });
      await _settingsBox
          .putAll({"account": "sub-1", AccountRegistry.storageKey: raw});
      await _restart();

      expect(_settingsBox.get(AccountRegistry.storageKey), raw);
      expect(Settings.activeSlot(), "abcdefghij12");
    });
  });

  group("recording the account", () {
    test("writes the key and the registry in one write that reads back at "
        "once", () async {
      final written = Settings.setAccount("smartador:sub-1", username: "user-1");
      expect(Settings.getAccount(), "smartador:sub-1");
      expect(Settings.getPlatform(), same(PlatformConfig.smartador));
      expect(AccountRegistry.entryOf("smartador:sub-1")!.username, "user-1");
      await written;
    });

    test("again without a username keeps the known one", () async {
      await Settings.setAccount("sub-1", username: "user-1");
      await Settings.setAccount("sub-1");
      expect(AccountRegistry.entryOf("sub-1")!.username, "user-1");
    });

    test("of another account re-keys the legacy slot when given that slot",
        () async {
      await Settings.setAccount("sub-1");
      await Settings.setAccount("smartador:sub-2", slot: AccountSlots.legacy);

      expect(_storedRegistry().keys, ["smartador:sub-2"]);
      expect(Settings.activeSlot(), AccountSlots.legacy);
    });

    test("of a logout drops its entry in the write that records its "
        "deletion, and its slot is never handed out again", () async {
      final random = AccountSlots.random;
      addTearDown(() => AccountSlots.random = random);
      // A generator that repeats itself: every allocation draws the same
      // slots in the same order.
      AccountSlots.random = () => Random(7);
      await Settings.setAccount("sub-1");
      final slot = await Settings.registerAccount("sub-2");
      expect(slot, AccountSlots.newSlot(const [], Random(7)));

      final written = Settings.recordLogout("sub-2", slot);
      expect(AccountRegistry.entryOf("sub-2"), isNull);
      expect(Settings.getSlotsToDelete(), {slot: "sub-2"});
      expect(Settings.getSignedOut(slot: slot), isTrue);
      await written;
      await _restart();
      expect(AccountRegistry.entryOf("sub-2"), isNull);

      expect(await Settings.registerAccount("sub-2"), isNot(slot));
      await Settings.setAccount("sub-3");
      expect(AccountRegistry.entryOf("sub-3")!.slot, isNot(slot));
    });

    test("of a key without an entry gives no slot once a registry was "
        "written, and the keys of the slots stay untouched", () async {
      await Settings.setAccount("sub-1");
      await _settingsBox.put("account", "sub-2");

      expect(Settings.activeSlot(), isNull);
      await Settings.setSignedOut(true);
      expect(_settingsBox.containsKey("auth_signed_out"), isFalse);

      await Settings.forgetAccount("sub-1");
      expect(AccountRegistry.entries, isEmpty);
      expect(Settings.activeSlot(), isNull,
          reason: "an empty registry hands out no legacy slot either");
    });
  });

  group("the keys that describe an account's database", () {
    const other = "abcdefghij12";

    test("are those of the slot in use, the legacy names on the legacy slot",
        () async {
      await Settings.setAccount("sub-1");
      await Settings.setCacheUpdated("devices");
      await Settings.setAccountWipePending(true);
      await Settings.setFavoritesMoved(true);
      await Settings.setDeviceGroupsCachedWithAspectLists(true);
      await Settings.setSignedOut(true);
      await Settings.setCredentialsStored(true);

      expect(_settingsBox.keys, containsAll([
        "cacheUpdated_devices",
        "account_wipe_pending",
        "favorites_moved_off_cache",
        "device_groups_cached_with_aspect_lists",
        "auth_signed_out",
      ]));
      expect(_marksBox.get("auth_credentials_stored"), "true");
    });

    test("of another slot are kept apart from the legacy ones", () async {
      await Settings.setAccount("sub-1");
      await Settings.setCacheUpdated("devices", slot: other);
      await Settings.setAccountWipePending(true, slot: other);
      await Settings.setSignedOut(true, slot: other);
      await Settings.setCredentialsStored(true, slot: other);

      expect(Settings.getCacheUpdated("devices"), isNull);
      expect(Settings.getCacheUpdated("devices", slot: other), isNotNull);
      expect(Settings.getAccountWipePending(), isFalse);
      expect(Settings.getAccountWipePending(slot: other), isTrue);
      expect(Settings.getSignedOut(), isFalse);
      expect(Settings.getSignedOut(slot: other), isTrue);
      expect(Settings.getCredentialsStored(), isFalse);
      expect(Settings.getCredentialsStored(slot: other), isTrue);
      expect(_marksBox.get("auth_credentials_stored@$other"), "true");
      expect(_settingsBox.get("account_wipe_pending@$other"), "true");
    });

    test("are cleared for one slot only", () async {
      await Settings.setAccount("sub-1");
      await Settings.setCacheUpdated("devices");
      await Settings.setCacheUpdated("networks");
      await Settings.setCacheUpdated("devices", slot: other);

      await Settings.clearCacheUpdated();

      expect(Settings.getCacheUpdated("devices"), isNull);
      expect(Settings.getCacheUpdated("networks"), isNull);
      expect(Settings.getCacheUpdated("devices", slot: other), isNotNull);

      await Settings.clearCacheUpdated(slot: other);
      expect(Settings.getCacheUpdated("devices", slot: other), isNull);
    });

    test("the marks of every slot go when the secure storage's file is gone",
        () async {
      await Settings.setCredentialsStored(true);
      await Settings.setCredentialsStored(true, slot: other);

      await Settings.clearSecureStorageMarks();

      expect(Settings.getCredentialsStored(), isFalse);
      expect(Settings.getCredentialsStored(slot: other), isFalse);
    });
  });
}
