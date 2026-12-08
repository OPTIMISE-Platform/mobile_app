/*
 * Copyright 2022 InfAI (CC SES)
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
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:isar_community/isar.dart';
import 'package:mobile_app/models/mgw_deployment.dart';
import 'package:mobile_app/services/account_registry.dart';
import 'package:mobile_app/services/cache_helper.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:path_provider/path_provider.dart';

import '../models/cached_metadata.dart';
import '../models/device_instance.dart';
import '../models/device_group.dart';
import '../models/network.dart';
import '../models/location.dart';
import '../models/exception_log_element.dart';
import '../models/notification.dart';

/// The database of the account in use; null while none is open. Only
/// [AccountDb] changes it.
Isar? get isar => AccountDb.active;

/// Every collection of an account's database.
const accountDbSchemas = <CollectionSchema<dynamic>>[
  DeviceInstanceSchema,
  DeviceGroupSchema,
  NetworkSchema,
  LocationSchema,
  ExceptionLogElementSchema,
  EndpointSchema,
  CachedMetadataSchema,
  NotificationSchema,
];

/// One open database of a slot.
class _Handle {
  _Handle(this.slot, this.db);

  final String slot;
  final Isar db;

  /// Write transactions started through [AccountDb] and not yet ended.
  int writes = 0;
  Completer<void>? drained;

  /// Set once the close has begun; from then on no write starts on [db].
  Future<bool>? closing;

  /// Set while a retirement or a close waits for the refreshes to end.
  Completer<_Wake>? wake;

  /// Retired but left open, because the refreshes did not end in time.
  bool lingering = false;

  bool get acceptsWrites => closing == null && db.isOpen;
}

enum _Wake { quiet, timeout, cut, reactivated }

/// One Isar database per account slot, and the one of the account in use
/// behind [isar]. Every write goes through [writeIfCurrent] or [writeTo], so it
/// lands in the database of the account it started for or not at all, and a
/// close waits for those writes and refuses new ones. Callers serialize
/// [swap], [close] and [delete] of one slot.
abstract final class AccountDb {
  static final Map<String, _Handle> _open = {};
  static final Map<String, Future<_Handle>> _opening = {};
  static final Set<Future<void>> _retiring = {};
  static _Handle? _active;

  /// How long a close waits for the entity refreshes to end. A retired
  /// database still busy after it stays open until the next swap.
  @visibleForTesting
  static Duration quiesceBound = const Duration(seconds: 30);

  /// Completes once no entity refresh runs.
  @visibleForTesting
  static Future<void> Function() quiesce = CacheHelper.whenIdle;

  static Isar? get active => _active?.db;

  /// The slot of [active].
  static String? get activeSlot => _active?.slot;

  /// Whether the database of [slot] is open and not closing.
  static bool isOpen(String slot) {
    final handle = _open[slot];
    return handle != null && handle.closing == null;
  }

  /// Opens the database of [slot] without making it the active one. The
  /// legacy slot keeps Isar's default name, so an installation from before
  /// slots finds its data where it lies.
  static Future<Isar> open(String slot) async => (await _openHandle(slot)).db;

  /// Opens the database of [slot] ahead of [activate].
  static Future<void> prepare(String slot) async {
    if (skipDatabasesForTest) return;
    await _openHandle(slot);
  }

  /// Makes [prepare] open nothing and [activate] leave no database active
  /// while still signalling, for tests of an account switch on a host without
  /// the Isar core.
  @visibleForTesting
  static bool skipDatabasesForTest = false;

  /// Opens the database of the account in use and makes it [active], as the
  /// app start does. Without one, signals that none is in use.
  static Future<Isar?> openActive() async {
    final slot = Settings.activeSlot();
    if (slot == null) {
      await ActiveSlotSignal.writeNone();
      return null;
    }
    return swap(slot);
  }

  /// Opens the database of [slot], makes it [active] and signals it, then
  /// closes the one it replaces once the refreshes have ended (see
  /// [whenRetired]).
  static Future<Isar> swap(String slot) async {
    while (true) {
      final handle = await _openHandle(slot);
      // A close of this slot that began meanwhile has to end first.
      if (handle.closing != null) continue;
      _activate(handle);
      await ActiveSlotSignal.write(slot);
      return handle.db;
    }
  }

  /// Makes the already open database of [slot] [active] at once, for a caller
  /// that must not await between the account change and the database. The
  /// signal is written in order with every other; the result completes once
  /// it is.
  static Future<void> activate(String slot) {
    if (skipDatabasesForTest) {
      _active = null;
      return ActiveSlotSignal.write(slot);
    }
    final handle = _open[slot];
    if (handle == null || handle.closing != null) {
      throw StateError('The database of $slot is not open');
    }
    _activate(handle);
    return ActiveSlotSignal.write(slot);
  }

  /// Leaves no database [active] at once, for the logout of the last account,
  /// and signals that none is in use; the result completes once it is. The
  /// one in use stays open until the caller closes or deletes it.
  static Future<void> deactivate() {
    _active = null;
    return ActiveSlotSignal.writeNone();
  }

  /// For the engine of the Android device controls, per call: makes the
  /// database of the slot the app last signalled [active]. That engine's copy
  /// of the settings may be stale, so they are not asked, also not by the
  /// writes. Throws a [StateError] while the app signals that no account is
  /// in use, after closing the database it followed.
  static Future<Isar> followSignal() async {
    _followsSignal = true;
    final signal = await ActiveSlotSignal.readSignal();
    _followed = signal;
    final slot = signal?.slot;
    _signalled = slot;
    if (slot == null) {
      final previous = _active;
      _active = null;
      if (previous != null) _retired(_close(previous));
      throw StateError('No account is in use');
    }
    while (true) {
      final current = _active;
      if (current != null && current.slot == slot && current.closing == null) {
        return current.db;
      }
      final handle = await _openHandle(slot);
      if (handle.closing != null) continue;
      _activate(handle);
      return handle.db;
    }
  }

  /// Completes when every retirement begun so far has closed its database or
  /// left it open past [quiesceBound].
  static Future<void> whenRetired() async {
    while (_retiring.isNotEmpty) {
      await Future.wait(_retiring.toList());
    }
  }

  /// Closes the database of [slot] once the refreshes have ended, at most
  /// [quiesceBound] later, and once the writes running on it have ended.
  /// Returns whether Isar closed it, false also when it was not open. The
  /// active one is deactivated first, so [isar] is null afterwards.
  static Future<bool> close(String slot) async {
    final handle = await _settledHandle(slot);
    if (handle == null) return false;
    if (identical(_active, handle)) _active = null;
    if (handle.closing == null) await _quiet(handle);
    return _close(handle);
  }

  /// Closes the database of [slot] as [close] does and deletes its files,
  /// those of no other slot; also when it is not open.
  static Future<void> delete(String slot) async {
    final handle = await _settledHandle(slot);
    if (handle != null) {
      if (identical(_active, handle)) _active = null;
      if (handle.closing == null) await _quiet(handle);
      await _close(handle, delete: true);
    }
    // A close begun earlier without the deletion leaves the files.
    await _deleteFiles(slot);
  }

  /// Runs [write] in a write transaction on the [active] database, unless the
  /// account changed since [epoch] or [active] is not the database of the
  /// account in use, and returns whether it ran. Checked again inside the
  /// transaction, with [stillValid], so a change queued after the check comes
  /// after the write.
  static Future<bool> writeIfCurrent(
      int epoch, Future<void> Function(Isar db) write,
      {bool Function()? stillValid}) async {
    final handle = _active;
    if (handle == null || !_current(handle, epoch) || !handle.acceptsWrites) {
      return false;
    }
    return _tracked(handle, () async {
      var written = false;
      await handle.db.writeTxn(() async {
        if (!_current(handle, epoch)) return;
        if (stillValid != null && !stillValid()) return;
        await write(handle.db);
        written = true;
      });
      return written;
    });
  }

  /// Runs [write] in a write transaction on [db], whatever account is in use,
  /// unless [db] is closing or not one of these databases; returns whether it
  /// ran. For what belongs to the database rather than to an account change,
  /// such as the log, and for a clear of the database a caller took at its
  /// start.
  static Future<bool> writeTo(Isar db, Future<void> Function() write) async {
    final handle = _open.values.where((h) => identical(h.db, db)).firstOrNull;
    if (handle == null || !handle.acceptsWrites) return false;
    return _tracked(handle, () async {
      await db.writeTxn(write);
      return true;
    });
  }

  /// Set by [followSignal]: the engine without the app, whose settings are a
  /// stale copy. Its slot in use is the one last signalled.
  static bool _followsSignal = false;
  static String? _signalled;
  static SlotSignal? _followed;

  /// What [followSignal] last read; null while no account is in use.
  static SlotSignal? get followed => _followed;

  static bool _current(_Handle handle, int epoch) =>
      epoch == AccountEpoch.current &&
      identical(_active, handle) &&
      // Between the account change and the swap the previous database is
      // still active; a write for the new account must not land there.
      (_followsSignal
          ? _signalled == handle.slot
          : !Settings.isInitialized || Settings.activeSlot() == handle.slot);

  static Future<bool> _tracked(
      _Handle handle, Future<bool> Function() write) async {
    handle.writes++;
    try {
      return await write();
    } finally {
      if (--handle.writes == 0) {
        final drained = handle.drained;
        handle.drained = null;
        drained?.complete();
      }
    }
  }

  static void _checkSlot(String slot) {
    if (!AccountSlots.isValid(slot)) {
      throw ArgumentError.value(slot, 'slot', 'not a slot');
    }
  }

  static Future<_Handle> _openHandle(String slot) {
    _checkSlot(slot);
    final handle = _open[slot];
    if (handle != null && handle.closing == null) return Future.value(handle);
    // Shared, as two Isar.open calls of one name would both reach the core.
    // The block body matters: whenComplete would await the removed future,
    // which is this one.
    return _opening[slot] ??=
        _openAfter(slot, handle?.closing).whenComplete(() {
      _opening.remove(slot);
    });
  }

  static Future<_Handle> _openAfter(String slot, Future<bool>? closing) async {
    if (closing != null) await closing.then((_) {}, onError: (Object _) {});
    final name = AccountSlots.isarName(slot);
    final db = Isar.getInstance(name) ??
        await Isar.open(
          accountDbSchemas,
          directory: await _directory(),
          name: name,
          // Inspector spins up a debug service; keep it out of release builds.
          inspector: kDebugMode,
        );
    final handle = _Handle(slot, db);
    _open[slot] = handle;
    return handle;
  }

  /// The handle of [slot] once an open in progress has ended; null when it
  /// is not open.
  static Future<_Handle?> _settledHandle(String slot) async {
    _checkSlot(slot);
    final opening = _opening[slot];
    if (opening != null) {
      try {
        await opening;
      } catch (_) {
        // Reported to whoever opened it.
      }
    }
    return _open[slot];
  }

  static void _activate(_Handle handle) {
    final previous = _active;
    _active = handle;
    handle.lingering = false;
    _wakeUp(handle, _Wake.reactivated);
    // At most the active one and the one it replaced stay open: an earlier
    // one still waiting or left open is closed now.
    for (final other in _open.values.toList()) {
      if (identical(other, handle) || other.closing != null) continue;
      if (other.wake != null) {
        _wakeUp(other, _Wake.cut);
      } else if (other.lingering) {
        _retired(_close(other));
      } else if (identical(other, previous)) {
        _retired(_retire(other));
      }
    }
  }

  static void _retired(Future<Object?> retirement) {
    late final Future<void> done;
    done = retirement.then<void>((_) {}, onError: (Object e, StackTrace s) {
      ErrorReporter.log('Could not close an account database', e, s);
    }).whenComplete(() => _retiring.remove(done));
    _retiring.add(done);
  }

  static Future<void> _retire(_Handle handle) async {
    final wake = await _quiet(handle);
    if (identical(_active, handle) || handle.closing != null) return;
    if (wake == _Wake.timeout) {
      handle.lingering = true;
      return;
    }
    await _close(handle);
  }

  /// Waits until no refresh runs, [quiesceBound] has passed, or an activation
  /// cuts it short. One wait per handle, shared by whoever asks meanwhile.
  static Future<_Wake> _quiet(_Handle handle) {
    final running = handle.wake;
    if (running != null) return running.future;
    final wake = handle.wake = Completer<_Wake>();
    final timer = Timer(quiesceBound, () => _wakeUp(handle, _Wake.timeout));
    quiesce().then((_) => _wakeUp(handle, _Wake.quiet),
        onError: (Object _) => _wakeUp(handle, _Wake.quiet));
    return wake.future.whenComplete(() {
      timer.cancel();
      if (identical(handle.wake, wake)) handle.wake = null;
    });
  }

  static void _wakeUp(_Handle handle, _Wake reason) {
    final wake = handle.wake;
    if (wake != null && !wake.isCompleted) wake.complete(reason);
  }

  static Future<bool> _close(_Handle handle, {bool delete = false}) =>
      handle.closing ??= () async {
        if (identical(_active, handle)) _active = null;
        _wakeUp(handle, _Wake.cut);
        // Isar's close waits only for the transactions running when it is
        // called; ours that started before end first, and none starts after.
        while (handle.writes > 0) {
          await (handle.drained ??= Completer<void>()).future;
        }
        try {
          return await handle.db.close(deleteFromDisk: delete);
        } finally {
          if (delete) await _deleteFiles(handle.slot);
          if (identical(_open[handle.slot], handle)) _open.remove(handle.slot);
        }
      }();

  static Future<String> _directory() async =>
      (await getApplicationDocumentsDirectory()).path;

  /// The two files Isar keeps per database; the lock file is `-lck`, not the
  /// `.lock` Isar's documentation names. Isar's own deletion leaves them while
  /// another isolate still holds the database.
  static Future<void> _deleteFiles(String slot) async {
    _checkSlot(slot);
    final path = '${await _directory()}/${AccountSlots.isarName(slot)}.isar';
    for (final file in [File(path), File('$path-lck')]) {
      if (await file.exists()) await file.delete();
    }
  }

  /// Makes [db] the [active] database of [slot], or none for null, without
  /// opening, closing or signalling anything.
  @visibleForTesting
  static void useForTest(Isar? db, {String slot = AccountSlots.legacy}) {
    if (db == null) {
      _active = null;
      return;
    }
    final handle = _Handle(slot, db);
    _open[slot] = handle;
    _active = handle;
  }

  /// Closes every database opened here and forgets them.
  @visibleForTesting
  static Future<void> closeAllForTest() async {
    await whenRetired();
    for (final handle in _open.values.toList()) {
      await _close(handle);
    }
    _open.clear();
    _active = null;
    _followsSignal = false;
    _signalled = null;
    _followed = null;
  }
}

/// Tells the engine of the Android device controls, an isolate with its own
/// stale copy of the settings, which slot, account and platform the app uses
/// ([SlotSignal]). A small file replaced by a rename, so a reader sees the old
/// or the new signal, never part of one.
abstract final class ActiveSlotSignal {
  static const fileName = 'active_account_slot';

  static Future<void> _writes = Future.value();

  /// What [writeNone] records; no slot has this form.
  static const _none = 'none';

  /// Records [slot] with the account and platform whose entry holds it, as
  /// they are at the call. Writes run in the order they were asked for, so
  /// the last one wins. A failed write is logged, not thrown; the next one
  /// replaces it.
  static Future<void> write(String slot) {
    if (!AccountSlots.isValid(slot)) {
      return Future.error(ArgumentError.value(slot, 'slot', 'not a slot'));
    }
    return _write(jsonEncode(Settings.signalOf(slot).toJson()));
  }

  /// Records that no account is in use, so the engine refuses every call.
  static Future<void> writeNone() => _write(_none);

  static Future<void> _write(String content) {
    return _writes = _writes.then((_) async {
      try {
        final path = await _path();
        final temporary = File('$path.tmp');
        await temporary.writeAsString(content, flush: true);
        await temporary.rename(path);
      } catch (e, s) {
        ErrorReporter.log('Could not signal the account in use', e, s);
      }
    });
  }

  /// The slot last written; see [readSignal].
  static Future<String?> read() async => (await readSignal())?.slot;

  /// The signal last written, null after [writeNone]. When nothing was ever
  /// written, the legacy slot as this engine's settings describe it: the app
  /// has not run since the update then. Throws a [FormatException] for
  /// content that is no signal.
  static Future<SlotSignal?> readSignal() async {
    final String content;
    try {
      content = await File(await _path()).readAsString();
    } on PathNotFoundException {
      return Settings.signalOf(AccountSlots.legacy);
    }
    if (content == _none) return null;
    Object? json;
    try {
      json = jsonDecode(content);
    } on FormatException {
      json = null;
    }
    final signal = SlotSignal.fromJson(json);
    if (signal == null) {
      throw const FormatException('The signalled account is not valid');
    }
    return signal;
  }

  static Future<String> _path() async =>
      '${(await getApplicationDocumentsDirectory()).path}/$fileName';
}

/// FNV-1a 64bit hash algorithm optimized for Dart Strings
/// Adopted from https://isar.dev/recipes/string_ids.html
var base = int.parse('0xcbf29ce484222325');
int fastHash(String string) {
  var hash = base;

  var i = 0;
  while (i < string.length) {
    final codeUnit = string.codeUnitAt(i++);
    hash ^= codeUnit >> 8;
    hash *= 0x100000001b3;
    hash ^= codeUnit & 0xFF;
    hash *= 0x100000001b3;
  }

  return hash;
}
