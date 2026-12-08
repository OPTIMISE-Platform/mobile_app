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
import 'dart:math';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:hive/hive.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/shared/error_reporter.dart';

/// The storage names of one account's data, derived from its slot. The
/// [legacy] slot maps to the names every installation used before there were
/// slots, so its data is found where it already lies.
abstract final class AccountSlots {
  static const legacy = 'default';

  static final _pattern = RegExp(r'^[a-z0-9]{12}$');
  static const _alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';

  /// Only these end up in file and key names.
  static bool isValid(String slot) => slot == legacy || _pattern.hasMatch(slot);

  /// Makes the generator [newSlot] draws from when the caller passes none.
  @visibleForTesting
  static Random Function() random = Random.secure;

  /// A new random slot that is not in [taken].
  static String newSlot(Iterable<String> taken, [Random? random]) {
    final rng = random ?? AccountSlots.random();
    final used = taken.toSet();
    while (true) {
      final slot = String.fromCharCodes(List.generate(
          12, (_) => _alphabet.codeUnitAt(rng.nextInt(_alphabet.length))));
      if (!used.contains(slot)) return slot;
    }
  }

  /// The name of the Isar instance; the legacy slot keeps Isar's default.
  static String isarName(String slot) =>
      slot == legacy ? 'default' : 'acct_$slot';

  /// The secure-storage entry of the credentials.
  static String credentialsKey(String slot) => keyOf('auth_credentials', slot);

  /// The mark, in the secure-storage marks box, that credentials are stored.
  static String credentialsStoredMark(String slot) =>
      keyOf('auth_credentials_stored', slot);

  /// The mark, in the settings box, that the account signed out.
  static String signedOutMark(String slot) => keyOf('auth_signed_out', slot);

  /// [base] for a settings key that describes the account's database, such as
  /// `cacheUpdated_devices` or `account_wipe_pending`.
  static String keyOf(String base, String slot) =>
      slot == legacy ? base : '$base@$slot';

  /// The slot a key made by [keyOf] belongs to. The bases contain no `@`.
  static String slotOfKey(String key) {
    final at = key.lastIndexOf('@');
    return at < 0 ? legacy : key.substring(at + 1);
  }

  /// The suffix of the HTTP cache's directory name (`cache<suffix>.box`).
  static String httpCacheSuffix(String slot) => slot == legacy ? '' : '@$slot';

  /// The Hive box of the HTTP cache. Hive keeps one open box per name, so a
  /// slot needs its own name besides its own directory.
  static String httpCacheBox(String slot) =>
      slot == legacy ? 'dio_cache' : 'dio_cache_$slot';
}

/// What the registry records of one account.
class AccountEntry {
  const AccountEntry({
    required this.slot,
    required this.platformId,
    this.username,
    this.lastUsed = 0,
  });

  final String slot;
  final String platformId;
  final String? username;

  /// Milliseconds since the epoch, strictly increasing over all entries, so
  /// the order of use survives a clock set back.
  final int lastUsed;

  /// Null for a platform this version does not know.
  PlatformConfig? get platform => PlatformConfig.byId(platformId);

  Map<String, Object?> toJson() => {
        'slot': slot,
        'platform': platformId,
        if (username != null) 'username': username,
        'lastUsed': lastUsed,
      };

  /// Null for anything that is not a well-formed entry.
  static AccountEntry? fromJson(Object? json) {
    if (json is! Map) return null;
    final slot = json['slot'];
    final platform = json['platform'];
    final username = json['username'];
    final lastUsed = json['lastUsed'] ?? 0;
    if (slot is! String || !AccountSlots.isValid(slot)) return null;
    if (platform is! String || platform.isEmpty) return null;
    if (username != null && username is! String) return null;
    if (lastUsed is! int) return null;
    return AccountEntry(
      slot: slot,
      platformId: platform,
      username: username as String?,
      lastUsed: lastUsed,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AccountEntry &&
      other.slot == slot &&
      other.platformId == platformId &&
      other.username == username &&
      other.lastUsed == lastUsed;

  @override
  int get hashCode => Object.hash(slot, platformId, username, lastUsed);

  @override
  String toString() => 'AccountEntry${toJson()}';
}

/// The accounts known on this installation, by account key, each with the
/// slot its data is stored under. One settings value, so every change is a
/// single Hive write.
abstract final class AccountRegistry {
  static const storageKey = 'account_slots';

  static Box<String>? _box;

  static String? _decodedRaw;
  static Map<String, AccountEntry> _decoded = const {};

  /// Called by `Settings.init` before anything reads a slot. Without a
  /// registry, an installation with an [activeAccount] gets one that puts it
  /// on the [AccountSlots.legacy] slot; nothing is moved or renamed.
  static Future<void> init(Box<String> box,
      {required String? activeAccount, int Function()? clock}) async {
    _box = box;
    if (box.containsKey(storageKey) || activeAccount == null) return;
    final entry = AccountEntry(
      slot: AccountSlots.legacy,
      platformId: PlatformConfig.ofAccountKey(activeAccount).id,
      lastUsed: (clock ?? _now)(),
    );
    await box.put(storageKey, encode({activeAccount: entry}));
    await box.flush();
  }

  static void close() {
    _box = null;
    _decodedRaw = null;
    _decoded = const {};
    _decodedOk = true;
  }

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  /// Whether a registry was ever written.
  static bool get exists => _box?.containsKey(storageKey) ?? false;

  /// Decoded once per stored value, so a write from elsewhere, such as a
  /// cleared box, is always seen.
  static Map<String, AccountEntry> get entries {
    final raw = _box?.get(storageKey);
    if (raw == null) return const {};
    if (raw != _decodedRaw) {
      final decoded = decode(raw);
      if (decoded == null) {
        ErrorReporter.log('The account registry is not readable');
      }
      _decoded = Map.unmodifiable(decoded ?? const <String, AccountEntry>{});
      _decodedOk = decoded != null;
      _decodedRaw = raw;
    }
    return _decoded;
  }

  static bool _decodedOk = true;

  /// False for a stored value that is not a JSON object; true without one.
  static bool get readable {
    entries;
    return _box?.get(storageKey) == null || _decodedOk;
  }

  static AccountEntry? entryOf(String? account) =>
      account == null ? null : entries[account];

  /// Null when [raw] is not a JSON object. Malformed entries are left out, and
  /// of several entries on one slot only the most recently used stays: two
  /// accounts must never share a database.
  static Map<String, AccountEntry>? decode(String raw) {
    final Object? json;
    try {
      json = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (json is! Map) return null;
    final result = <String, AccountEntry>{};
    final holders = <String, String>{};
    for (final MapEntry(:key, :value) in json.entries) {
      if (key is! String || key.isEmpty) continue;
      final entry = AccountEntry.fromJson(value);
      if (entry == null) continue;
      final holder = holders[entry.slot];
      if (holder != null) {
        if (result[holder]!.lastUsed >= entry.lastUsed) continue;
        result.remove(holder);
      }
      holders[entry.slot] = key;
      result[key] = entry;
    }
    return result;
  }

  static String encode(Map<String, AccountEntry> entries) =>
      jsonEncode({for (final e in entries.entries) e.key: e.value.toJson()});

  /// The slot [account] stores its data under: its own, else a new one that
  /// is none of [reserved], the slots whose deletion is pending. The legacy
  /// slot only while [legacyFree], before any registry was written: once one
  /// exists the legacy database may belong to an account that left, and a
  /// deleted slot's name must never come back.
  static String slotFor(Map<String, AccountEntry> entries, String account,
      {required bool legacyFree,
      Iterable<String> reserved = const [],
      Random? random}) {
    final own = entries[account];
    if (own != null) return own.slot;
    if (legacyFree && entries.isEmpty && !reserved.contains(AccountSlots.legacy)) {
      return AccountSlots.legacy;
    }
    return AccountSlots.newSlot([
      AccountSlots.legacy,
      ...entries.values.map((e) => e.slot),
      ...reserved,
    ], random);
  }

  /// [entries] with [account] as the one in use, stamped with a [lastUsed]
  /// above every other, on [slot] when given, else on [slotFor]. Whoever held
  /// [slot] before is dropped: that is the re-keying of a slot whose stored
  /// credentials name another account. [username] null keeps the known one.
  static Map<String, AccountEntry> activated(
      Map<String, AccountEntry> entries, String account,
      {String? username,
      required int now,
      String? slot,
      bool legacyFree = false,
      Iterable<String> reserved = const []}) {
    final own = entries[account];
    final target = slot ??
        slotFor(entries, account, legacyFree: legacyFree, reserved: reserved);
    final latest = entries.values.fold(0, (m, e) => max(m, e.lastUsed));
    final result = <String, AccountEntry>{
      for (final e in entries.entries)
        if (e.key != account && e.value.slot != target) e.key: e.value,
    };
    result[account] = AccountEntry(
      slot: target,
      platformId:
          own?.platformId ?? PlatformConfig.ofAccountKey(account).id,
      username: username ?? own?.username,
      lastUsed: max(now, latest + 1),
    );
    return result;
  }

  /// [entries] with [account] recorded on [slotFor] without making it the one
  /// in use; its [AccountEntry.lastUsed] is kept. An own slot among
  /// [reserved] is replaced by a new one: its pending deletion would take
  /// what a login stores there.
  static Map<String, AccountEntry> registered(
      Map<String, AccountEntry> entries, String account,
      {String? username,
      required bool legacyFree,
      Iterable<String> reserved = const [],
      Random? random}) {
    final own = entries[account];
    final others = {...entries}..remove(account);
    final slot = own != null && !reserved.contains(own.slot)
        ? own.slot
        : slotFor(others, account,
            legacyFree: legacyFree, reserved: reserved, random: random);
    return {
      ...entries,
      account: AccountEntry(
        slot: slot,
        platformId:
            own?.platformId ?? PlatformConfig.ofAccountKey(account).id,
        username: username ?? own?.username,
        lastUsed: own?.lastUsed ?? 0,
      ),
    };
  }

  /// The key whose entry holds [slot], or null.
  static String? keyOfSlot(String slot) {
    for (final MapEntry(:key, :value) in entries.entries) {
      if (value.slot == slot) return key;
    }
    return null;
  }

  /// The stored value [activated] gives for the current registry.
  static String activation(String account,
          {String? username,
          int? now,
          String? slot,
          Iterable<String> reserved = const []}) =>
      encode(activated(entries, account,
          username: username,
          now: now ?? _now(),
          slot: slot,
          legacyFree: !exists,
          reserved: reserved));
}

/// What the app tells the engine of the Android device controls about the
/// account in use: its slot, key and platform, and the servers of that
/// platform. The engine's own settings are a stale copy and name none of them
/// reliably.
class SlotSignal {
  const SlotSignal(this.slot,
      {this.account, this.platformId, this.apiUrl, this.keycloakUrl});

  final String slot;
  final String? account;
  final String? platformId;
  final String? apiUrl;
  final String? keycloakUrl;

  /// Null for a platform this version does not know.
  PlatformConfig? get platform => PlatformConfig.byId(platformId);

  Map<String, Object?> toJson() => {
        'slot': slot,
        if (account != null) 'account': account,
        if (platformId != null) 'platform': platformId,
        if (apiUrl != null) 'api': apiUrl,
        if (keycloakUrl != null) 'auth': keycloakUrl,
      };

  /// Null for anything that is not a well-formed signal.
  static SlotSignal? fromJson(Object? json) {
    if (json is! Map) return null;
    final slot = json['slot'];
    if (slot is! String || !AccountSlots.isValid(slot)) return null;
    String? text(String name) {
      final value = json[name];
      return value is String && value.isNotEmpty ? value : null;
    }

    for (final name in const ['account', 'platform', 'api', 'auth']) {
      if (json[name] != null && json[name] is! String) return null;
    }
    return SlotSignal(slot,
        account: text('account'),
        platformId: text('platform'),
        apiUrl: text('api'),
        keycloakUrl: text('auth'));
  }

  @override
  bool operator ==(Object other) =>
      other is SlotSignal &&
      other.slot == slot &&
      other.account == account &&
      other.platformId == platformId &&
      other.apiUrl == apiUrl &&
      other.keycloakUrl == keycloakUrl;

  @override
  int get hashCode => Object.hash(slot, account, platformId, apiUrl, keycloakUrl);

  @override
  String toString() => 'SlotSignal${toJson()}';
}
