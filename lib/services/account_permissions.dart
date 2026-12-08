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

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/shared/error_reporter.dart';

/// A platform request the app offers or skips depending on the account's roles.
enum GatedAction {
  /// Sending device commands through the platform: controls and the reads
  /// that only device-command serves.
  deviceCommand('POST', '/device-command/commands/batch'),

  /// Deregistering the FCM token on logout and token rotation. The token in
  /// the path is a placeholder, since policies match the path pattern.
  fcmDeregistration('DELETE', '/notifications-v2/fcm-tokens/token');

  final String method, endpoint;

  const GatedAction(this.method, this.endpoint);
}

/// What the platform lets the account in use do, asked once per account from
/// `POST /ladon/allowed`. An action counts as allowed until the platform said
/// otherwise for this account: a failed or refused check must not hide the
/// controls of an account that has them.
class AccountPermissions extends ChangeNotifier {
  AccountPermissions._();

  static final instance = AccountPermissions._();

  /// How long a refusal holds before the next look at it asks again: ladon
  /// also answers false when the authorization service fails internally.
  static const refusalLifetime = Duration(minutes: 5);

  /// A monotonic clock, so a change of the wall clock neither keeps nor drops
  /// a refusal.
  @visibleForTesting
  static Duration Function() clock = _monotonic;

  static final _watch = Stopwatch()..start();

  static Duration _monotonic() => _watch.elapsed;

  /// Answers by action for the account of [_key]. A missing action is unknown.
  final Map<GatedAction, bool> _answers = {};

  /// When each refusal in [_answers] was recorded, by [clock].
  final Map<GatedAction, Duration> _refusedAt = {};

  /// [forget] is bumped by the controls engine, which follows another account
  /// without an [AccountEpoch] change.
  int _generation = 0;
  (int, int) _key = (AccountEpoch.current, 0);

  (int, int) get _currentKey => (AccountEpoch.current, _generation);

  Future<void>? _running;
  (int, int)? _runningKey;

  /// Asks the platform for every [GatedAction], in order, one answer each.
  @visibleForTesting
  static Future<List<bool>> Function(List<GatedAction> actions) ask = _askLadon;

  /// False only when the platform said so for the account in use. A refusal
  /// older than [refusalLifetime] still holds while it is asked again, which
  /// this starts.
  bool allows(GatedAction action) {
    if (_allowed(action)) return true;
    // Out of the caller, which may be a build: a failed check notifies.
    if (_isStale(action)) scheduleMicrotask(() => unawaited(refresh()));
    return false;
  }

  bool get mayCommand => allows(GatedAction.deviceCommand);

  bool _isStale(GatedAction action) {
    final at = _refusedAt[action];
    return at != null && clock() - at >= refusalLifetime;
  }

  /// Whether every action has an answer for the account in use, and none is
  /// a stale refusal.
  bool get _complete =>
      _key == _currentKey &&
      _answers.length == GatedAction.values.length &&
      !GatedAction.values.any(_isStale);

  /// Asks again for the account in use and joins a check of the same account
  /// that is running. Nothing is asked while platform calls are off.
  Future<void> refresh() {
    if (ApiAvailableService.platformCallsOff) return Future.value();
    final key = _currentKey;
    final running = _running;
    if (running != null && _runningKey == key) return running;
    _runningKey = key;
    late final Future<void> run;
    run = _check(key).whenComplete(() {
      if (identical(_running, run)) {
        _running = null;
        _runningKey = null;
      }
    });
    _running = run;
    return run;
  }

  /// [refresh] unless every action is answered for the account in use.
  Future<void> ensureChecked() => _complete ? Future.value() : refresh();

  Future<void> _check((int, int) key) async {
    const actions = GatedAction.values;
    final List<bool> answers;
    try {
      answers = await ask(actions);
    } catch (e, s) {
      ErrorReporter.log('Could not check the permissions of the account', e, s);
      _dropStale(key);
      return;
    }
    // An answer about an account no longer in use says nothing about this one.
    if (key != _currentKey) return;
    if (answers.length != actions.length) {
      ErrorReporter.log('The permission check answered ${answers.length} '
          'entries for ${actions.length} questions');
      _dropStale(key);
      return;
    }
    _record({for (var i = 0; i < actions.length; i++) actions[i]: answers[i]});
  }

  /// A failed check keeps the answers the account had, except stale
  /// refusals: those become unknown, which is allowed.
  void _dropStale((int, int) key) {
    if (key != _currentKey || _key != _currentKey) return;
    final stale = GatedAction.values.where(_isStale).toList(growable: false);
    if (stale.isEmpty) return;
    for (final a in stale) {
      _answers.remove(a);
      _refusedAt.remove(a);
    }
    notifyListeners();
  }

  /// Records that the platform refused [action] for the account of [epoch]:
  /// a command batch answered 403, never a read.
  void noteRefused(GatedAction action, int epoch) {
    if (epoch != AccountEpoch.current) return;
    _record({action: false});
  }

  /// Records that the platform took [action] for the account of [epoch]: a
  /// command batch it answered.
  void noteAllowed(GatedAction action, int epoch) {
    if (epoch != AccountEpoch.current) return;
    _record({action: true});
  }

  void _record(Map<GatedAction, bool> answers) {
    final before = {for (final a in GatedAction.values) a: _allowed(a)};
    if (_key != _currentKey) {
      _answers.clear();
      _refusedAt.clear();
      _key = _currentKey;
    }
    _answers.addAll(answers);
    final now = clock();
    answers.forEach((a, allowed) {
      if (allowed) {
        _refusedAt.remove(a);
      } else {
        _refusedAt[a] = now;
      }
    });
    if (GatedAction.values.any((a) => before[a] != _allowed(a))) {
      notifyListeners();
    }
  }

  /// [allows] without asking again.
  bool _allowed(GatedAction action) => _key != _currentKey || (_answers[action] ?? true);

  /// Drops every answer, for the controls engine when the account it follows
  /// changes. An answer still on its way is dropped too.
  void forget() {
    final restricted = GatedAction.values.any((a) => !_allowed(a));
    _generation++;
    _answers.clear();
    _refusedAt.clear();
    _key = _currentKey;
    if (restricted) notifyListeners();
  }

  @visibleForTesting
  void resetForTest() {
    _answers.clear();
    _refusedAt.clear();
    clock = _monotonic;
    _generation++;
    _key = _currentKey;
    _running = null;
    _runningKey = null;
    ask = _askLadon;
  }

  static Future<List<bool>> _askLadon(List<GatedAction> actions) async {
    final api = Settings.getApiUrl();
    if (api == null) throw StateError('no API URL');
    final headers = await Auth().getHeaders();
    final dio = await DioFactory.create(DioConfig.standard);
    final resp = await dio.post<dynamic>('$api/ladon/allowed',
        options: Options(headers: headers),
        data: json.encode([
          for (final a in actions) {'method': a.method, 'endpoint': a.endpoint}
        ]));
    return parseAllowed(resp.data);
  }

  /// The `allowed` list of a ladon answer. Throws [FormatException] for
  /// anything else, so a malformed answer counts as no answer.
  @visibleForTesting
  static List<bool> parseAllowed(dynamic data) {
    final decoded = data is String ? json.decode(data) : data;
    if (decoded is! Map || decoded['allowed'] is! List) {
      throw const FormatException('no allowed list');
    }
    final allowed = decoded['allowed'] as List;
    if (allowed.any((a) => a is! bool)) {
      throw const FormatException('allowed holds a non-boolean');
    }
    return allowed.cast<bool>();
  }
}
