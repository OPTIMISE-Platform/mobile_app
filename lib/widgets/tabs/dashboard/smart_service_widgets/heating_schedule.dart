/*
 * Copyright (c) 2026 InfAI (CC SES)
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

// Dashboard widget of the Heizungssteuerung: one row per zone that says what the room does, with the details and the week behind a tap.

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:mobile_app/exceptions/unexpected_status_code_exception.dart';
import 'package:mobile_app/models/db_query.dart';
import 'package:mobile_app/models/device_command.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/smart_service.dart';
import 'package:mobile_app/services/db_query.dart';
import 'package:mobile_app/services/device_commands.dart';
import 'package:mobile_app/services/device_types.dart';
import 'package:mobile_app/services/devices.dart';
import 'package:mobile_app/services/smart_service.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/toast.dart';
import 'package:mobile_app/widgets/tabs/dashboard/dashboard.dart';
import 'package:mobile_app/widgets/tabs/dashboard/smart_service_widgets/base.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_behaviour.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_editor.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_model.dart';
import 'package:mobile_app/widgets/tabs/smart-services/automation_suggestions_load.dart' show exportHasNoTable;
import 'package:mobile_app/widgets/tabs/smart-services/heating_warmup_model.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_zone_editor.dart';
import 'package:mobile_app/widgets/tabs/smart-services/instance_parameters.dart';

/// How often the thermostat values are read again; the plan is read on load only.
const heatingValuesInterval = Duration(minutes: 5);

/// What a zone does right now, for the icon of its row.
enum HeatingZoneState { heating, reached, idle, unknown }

/// The sentence of a zone row. The target is the set point someone chose by hand, else the plan.
(HeatingZoneState, String) heatingZoneSentence(
    {required double? room, required double planned, required HeatingOverride? manual, required bool heating}) {
  final target = formatHeatingTemperature(manual?.temperature ?? planned);
  if (room == null) return (HeatingZoneState.unknown, "No room temperature, plan ${formatHeatingTemperature(planned)}");
  if (heating) return (HeatingZoneState.heating, "Heating to $target");
  if ((room - (manual?.temperature ?? planned)).abs() <= 0.5) return (HeatingZoneState.reached, "Target $target reached");
  return (HeatingZoneState.idle, "Target $target");
}

/// "Set by hand, back to plan at 22:00"; the set points are named in the details when they differ.
String heatingManualLine(DateTime now, HeatingOverride o, [HeatingManualStage stage = const HeatingManualStage.next()]) =>
    heatingManualText(now, o, stage);

/// A line below the sentence of a zone.
typedef _Line = ({IconData? icon, String text, bool warn});

class SmSeHeatingSchedule extends SmartServiceModuleWidget {
  static const _messageUnits = 3.0;

  // Pixel heights of the parts of the body; [height] adds them up to grid units. Heights of text
  // are for the unscaled font and grow with the text scale of the last build.
  static const _framePx = 2 * Spacing.md + 4.0;
  static const _headerPx = 40.0;
  static const _legendPx = 20.0;
  static const _zonePadPx = 2 * Spacing.sm + 1;
  static const _namePx = 22.0;
  static const _sentencePx = 38.0;
  static const _linePx = 18.0;
  static const _stripPx = 14.0;
  static const _detailPx = 20.0;
  static const _axisPx = 16.0;
  static const _dayRowPx = 22.0;

  /// Day labels and axis grow only this far, so the bars keep their room.
  static const _chartTextScale = 1.3;

  double _textScale = 1;

  SmartServiceInstance? _instance;
  HeatingPlan? _plan;
  List<HeatingThermostat> _thermostats = const [];
  List<HeatingZone>? _zones;
  String? _error;

  /// The stored schedule text when it cannot be read, so the user sees what is there.
  String? _raw;

  /// What the thermostats reported, by device id; empty while unknown or when reading failed.
  Map<String, HeatingDeviceValues> _values = const {};

  /// Set when the instance has a warm-up export; null for every older instance.
  HeatingWarmupConfig? _warmup;

  /// How long a set point changed by hand holds; the old behaviour without the parameter.
  HeatingManualStage _manual = const HeatingManualStage.next();

  /// The history column of the set point per thermostat id, with the column's unit conversion.
  Map<String, ({String serviceId, String path, String? conceptId})> _targetColumns = const {};

  /// The set point reports of the zones that show a counted override, by thermostat id; absent when unread.
  Map<String, List<HeatingReport>> _targetHistory = const {};

  /// The newest export row per zone key; null while unknown or when reading failed.
  Map<String, HeatingWarmupRow>? _warmupRows;

  List<DeviceCommand>? _commands;
  List<(String, HeatingValueKind)> _asked = const [];

  /// Zones whose details the user opened or closed, by zone name; a single zone starts open.
  final Map<String, bool> _open = {};

  DashboardState? _dashboard;
  Timer? _valuesTimer;

  @override
  setPreview(bool enabled) => null;

  @override
  double width = 1;

  @override
  Future<void> configure(dynamic data) async {
    _warmup = HeatingWarmupConfig.from(data);
    _manual = HeatingManualStage.from(data);
  }

  bool _expanded(HeatingZone zone) => _open[zone.name] ?? _zones!.length == 1;

  /// The lines below the sentence of [zone]: what deviates from the plan or is missing, else the next switch.
  List<_Line> _lines(HeatingZone zone, DateTime now) {
    final manual = _override(zone, now);
    final next = zone.schedule.nextSwitch(now);
    final status = _warmupStatus(zone, now), warmupNext = _warmupNextLine(zone, now), learning = _warmupLearning(zone);
    return [
      if (manual != null)
        (icon: Icons.pan_tool_alt, text: heatingManualLine(now, manual, _manual), warn: false)
      else if (next != null)
        (icon: null, text: heatingNextLine(now, next), warn: false),
      if (status != null) (icon: Icons.trending_up, text: status, warn: false),
      if (warmupNext != null) (icon: null, text: warmupNext, warn: false),
      if (learning != null) (icon: null, text: learning, warn: false),
      for (final (t, level) in heatingLowBatteries(zone.thermostats, _values))
        (icon: Icons.battery_alert, text: "${t.label} battery ${level.round()} %", warn: true),
    ];
  }

  /// "Plan now", "Next" when the plan changes, and one row per thermostat.
  int _detailRows(HeatingZone zone, DateTime now) =>
      1 + (zone.schedule.nextSwitch(now) == null ? 0 : 1) + zone.thermostats.length;

  HeatingOverride? _override(HeatingZone zone, DateTime now) {
    final targets = [for (final t in zone.thermostats) ?_values[t.id]?.target];
    final o = heatingManualOverride(zone.schedule, targets, now);
    final minutes = _manual.minutes;
    if (o == null || minutes == null) return o;
    final start = heatingManualChangeStart(zone.schedule, [for (final t in zone.thermostats) ?_targetHistory[t.id]]);
    return heatingManualHold(o, minutes, start);
  }

  HeatingWarmupRow? _warmupRow(HeatingZone zone) => _warmupRows?[zone.key];

  String? _warmupStatus(HeatingZone zone, DateTime now) =>
      _warmup == null ? null : heatingWarmupStatus(_warmupRow(zone), zone.schedule.target(now));

  String? _warmupNextLine(HeatingZone zone, DateTime now) =>
      _warmup == null ? null : heatingWarmupNextLine(_warmupRow(zone), _warmup!.mode, now);

  /// Only when the export was read: without information the widget looks as before.
  String? _warmupLearning(HeatingZone zone) => _warmupRows == null ? null : heatingWarmupLearning(_warmupRow(zone));

  /// The stations are the same in every zone's row, so the first row that names them speaks for the instance.
  String? _stationLine() {
    final rows = _warmupRows;
    if (_zones == null || rows == null) return null;
    for (final zone in _zones!) {
      final row = rows[zone.key];
      if (row != null) return heatingStationLine(row.measure, row.forecast);
    }
    return null;
  }

  @override
  double get height {
    final zones = _zones;
    if (zones == null) return _plan == null ? _messageUnits : _messageUnits + 1;
    final now = DateTime.now().toUtc();
    final chart = _textScale.clamp(1.0, _chartTextScale);
    var px = _framePx + _headerPx + _legendPx * _textScale;
    for (final zone in zones) {
      var text = _sentencePx + _lines(zone, now).length * _linePx;
      if (!_plan!.legacy) text += _namePx;
      px += _zonePadPx + _stripPx;
      if (_expanded(zone)) {
        text += _detailRows(zone, now) * _detailPx;
        px += 2 * Spacing.sm + (_axisPx + 8 * _dayRowPx) * chart;
      }
      px += text * _textScale;
    }
    if (_stationLine() != null) px += _linePx * _textScale;
    return (px / heightUnit).ceilToDouble();
  }

  @override
  Widget buildInternal(BuildContext context, bool parentFlexible) {
    _dashboard = context.findAncestorStateOfType<DashboardState>();
    _textScale = MediaQuery.textScalerOf(context).scale(100) / 100;
    _ensureValuesTimer();
    final w = _HeatingBody(module: this);
    return parentFlexible ? Expanded(child: w) : w;
  }

  /// Runs while a dashboard shows the widget and stops by itself when that is gone.
  void _ensureValuesTimer() {
    if (_valuesTimer != null || _dashboard == null) return;
    _valuesTimer = Timer.periodic(heatingValuesInterval, (_) async {
      final dashboard = _dashboard;
      if (dashboard == null || !dashboard.mounted) {
        _valuesTimer?.cancel();
        _valuesTimer = null;
        return;
      }
      await _loadValues(reuseCommands: true);
      await _loadTargetHistory();
      await _loadWarmup();
      dashboard.redraw();
    });
  }

  @override
  Future<void> refreshInternal() async {
    _raw = null;
    _plan = null;
    _zones = null;
    _thermostats = const [];
    try {
      final instance = await SmartServiceService.getInstance(instance_id);
      _instance = instance;
      final params = instance.parameters ?? const <SmartServiceParameter>[];
      final schedule = params.where((p) => p.id == "schedule").firstOrNull?.value;
      final setback = params.where((p) => p.id == "setback").firstOrNull?.value;
      try {
        _plan = HeatingPlan.parse(schedule is String ? schedule : "", setback);
        _thermostats = parseHeatingThermostats(params.where((p) => p.id == "thermostats").firstOrNull?.value);
        _zones = _plan!.resolve(_thermostats);
        _error = null;
      } on HeatingScheduleException catch (e) {
        _raw = schedule?.toString();
        _error = "The stored plan cannot be used: $e";
      }
    } catch (e, s) {
      ErrorReporter.log("Could not load the heating plan", e, s);
      _error = _describe(e, "load the heating plan");
    }
    if (_zones != null) {
      await _loadValues(reuseCommands: false);
    } else {
      _values = const {};
      _commands = null;
    }
    await _loadTargetHistory();
    await _loadWarmup();
  }

  /// Reads the raw set point reports of the last N + 15 minutes, only for the thermostats of zones
  /// that show an override under a minutes stage. A failure is logged and leaves the next switch as the end.
  Future<void> _loadTargetHistory() async {
    _targetHistory = const {};
    final minutes = _manual.minutes, zones = _zones;
    if (minutes == null || zones == null) return;
    final now = DateTime.now().toUtc();
    final ids = <String>[
      for (final z in zones)
        if (heatingManualOverride(z.schedule, [for (final t in z.thermostats) ?_values[t.id]?.target], now) != null)
          for (final t in z.thermostats)
            if (_targetColumns.containsKey(t.id)) t.id
    ];
    if (ids.isEmpty) return;
    try {
      final time = QueriesRequestElementTime(
          null, now.subtract(heatingManualHistoryWindow(minutes)).toIso8601String(), now.toIso8601String());
      final results = await DbQueryService.queryAll([
        for (final id in ids)
          DbQuery(null, id, _targetColumns[id]!.serviceId, null, null, null, null, time, [
            QueriesRequestElementColumn(_targetColumns[id]!.path, null, null, null,
                _targetColumns[id]!.conceptId == null ? null : heatingCelsiusCharacteristicId, _targetColumns[id]!.conceptId)
          ], null),
      ]);
      final history = <String, List<HeatingReport>>{};
      for (var i = 0; i < ids.length && i < results.length; i++) {
        final reports = <HeatingReport>[];
        for (final row in results[i]) {
          final t = row.length == 2 ? DateTime.tryParse("${row[0]}") : null;
          final v = row.length == 2 ? heatingNumber(row[1]) : null;
          if (t != null && v != null) reports.add((time: t.toUtc(), value: v));
        }
        history[ids[i]] = reports;
      }
      _targetHistory = history;
    } catch (e, s) {
      ErrorReporter.log("Could not read the set point history", e, s);
    }
  }

  /// Reads the newest export row of every zone in one request. An export without a table yet
  /// means no rows so far; any other failure is logged and leaves the widget without warm-up information.
  Future<void> _loadWarmup() async {
    final warmup = _warmup, zones = _zones;
    if (warmup == null || zones == null) {
      _warmupRows = null;
      return;
    }
    try {
      final keys = [for (final z in zones) z.key];
      final results = await DbQueryService.queryAll([
        for (final key in keys)
          DbQuery(warmup.exportId, null, null, null, null, 1, null, null,
              [for (final c in heatingWarmupColumns) QueriesRequestElementColumn(c, null, null, null, null, null)],
              [QueriesRequestElementFilter("zone", "=", null, key)]),
      ]);
      _warmupRows = heatingWarmupRows(keys, results, (m) => ErrorReporter.log(m));
    } on DioException catch (e, s) {
      if (exportHasNoTable(e.response?.statusCode, e.response?.data)) {
        _warmupRows = const {};
      } else {
        ErrorReporter.log("Could not read the warm-up export", e, s);
        _warmupRows = null;
      }
    } catch (e, s) {
      ErrorReporter.log("Could not read the warm-up export", e, s);
      _warmupRows = null;
    }
  }

  /// Reads room temperature, set point and battery of every thermostat in one batch. Any failure
  /// is logged and leaves the widget without these values, as before they existed.
  Future<void> _loadValues({required bool reuseCommands}) async {
    try {
      if (!reuseCommands || _commands == null) await _buildCommands();
      final commands = _commands!;
      if (commands.isEmpty) {
        _values = const {};
        return;
      }
      final answers = await DeviceCommandsService.runCommands(commands, true);
      _values = heatingValuesFromAnswers(_asked, answers);
    } catch (e, s) {
      ErrorReporter.log("Could not read the thermostat values", e, s);
      _values = const {};
      _commands = null;
    }
  }

  Future<void> _buildCommands() async {
    final ids = [for (final t in _thermostats) t.id];
    final devices = ids.isEmpty ? <DeviceInstance>[] : await DevicesService.getDevicesByIds(ids);
    final typeIds = {for (final d in devices) d.device_type_id}.toList();
    final types = typeIds.isEmpty ? [] : await DeviceTypesService.getDeviceTypes(typeIds);
    final commands = <DeviceCommand>[];
    final asked = <(String, HeatingValueKind)>[];
    final columns = <String, ({String serviceId, String path, String? conceptId})>{};
    for (final device in devices) {
      final type = types.where((t) => t.id == device.device_type_id).firstOrNull;
      if (type == null) continue;
      for (final kind in HeatingValueKind.values) {
        final source = findHeatingValueSource(type, kind);
        if (source == null) continue;
        commands.add(source.toCommand(device));
        asked.add((device.id, kind));
        if (kind == HeatingValueKind.target && source.path != null) {
          final concept = AppState().platformFunctions[source.functionId]?.concept_id;
          columns[device.id] = (serviceId: source.serviceId, path: source.path!, conceptId: concept == null || concept.isEmpty ? null : concept);
        }
      }
    }
    _targetColumns = columns;
    _asked = asked;
    _commands = commands;
  }

  /// A 403 is named as such; a 404 means the instance is gone while the
  /// dashboard still holds the widget.
  String _describe(Object e, String action) {
    if (e is UnexpectedStatusCodeException && e.code == 403) return "Not allowed to $action (403 Forbidden).";
    if (e is UnexpectedStatusCodeException && e.code == 404 && action == "load the heating plan") {
      return "This smart service was deleted. Remove this widget.";
    }
    return "Could not $action: $e";
  }

  Future<void> _edit(BuildContext context) async {
    final current = _plan;
    if (current == null) return;
    final dashboard = context.findAncestorStateOfType<DashboardState>();
    final instance = _instance;
    HeatingBehaviour? behaviour;
    if (instance != null) {
      try {
        behaviour = await loadHeatingBehaviour(instance);
      } catch (e, s) {
        // Without the release's parameters the plan stays editable, only the two choices are hidden.
        ErrorReporter.log("Could not load the heating behaviour", e, s);
      }
    }
    if (!context.mounted) return;
    final edit = await Navigator.push<HeatingEdit>(context,
        MaterialPageRoute(builder: (_) => HeatingZonesEditPage(initial: current, thermostats: _thermostats, behaviour: behaviour)));
    if (edit == null || instance == null) return;
    try {
      await saveHeatingPlan(instance, edit.plan, behaviour: edit.behaviour);
      Toast.showToastNoContext("Heating plan saved. The heating control restarts.");
    } catch (e, s) {
      ErrorReporter.log("Could not save the heating plan", e, s);
      Toast.showToastNoContext(_describe(e, "save the heating plan"));
    }
    await refresh();
    dashboard?.redraw();
  }
}

class _HeatingBody extends StatefulWidget {
  const _HeatingBody({required this.module});

  final SmSeHeatingSchedule module;

  @override
  State<_HeatingBody> createState() => _HeatingBodyState();
}

class _HeatingBodyState extends State<_HeatingBody> {
  SmSeHeatingSchedule get m => widget.module;

  /// The height follows the toggle, so the dashboard has to lay out again.
  void _toggle(HeatingZone zone) {
    final dashboard = context.findAncestorStateOfType<DashboardState>();
    setState(() => m._open[zone.name] = !m._expanded(zone));
    dashboard?.redraw();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final zones = m._zones;
    final plan = m._plan;
    if (zones == null || plan == null) {
      return Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: SingleChildScrollView(
          physics: const NeverScrollableScrollPhysics(),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(m._error ?? "No heating plan loaded."),
            if (m._raw != null) Text(m._raw!, style: theme.textTheme.bodySmall),
            if (plan != null)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(icon: const Icon(Icons.edit), label: const Text("Edit plan"), onPressed: () => m._edit(context)),
              ),
          ]),
        ),
      );
    }

    final now = DateTime.now().toUtc();
    final small = theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant);
    return Padding(
      padding: const EdgeInsets.all(Spacing.md),
      child: SingleChildScrollView(
        physics: const NeverScrollableScrollPhysics(),
        child: Column(
          key: const ValueKey("heating-content"),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: SmSeHeatingSchedule._headerPx,
              child: Row(children: [
                Expanded(
                  child: Text(m._instance?.name ?? "Heating",
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleSmall),
                ),
                if (m._instance != null) Flexible(child: _status(context, m._instance!)),
                IconButton(tooltip: "Edit plan", icon: const Icon(Icons.edit), onPressed: () => m._edit(context)),
              ]),
            ),
            for (final zone in zones) _zoneBlock(context, zone, now, named: !plan.legacy),
            if (m._stationLine() != null) Text(m._stationLine()!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
            Align(alignment: Alignment.centerLeft, child: _legend(context)),
          ],
        ),
      ),
    );
  }

  Color _success(BuildContext context) =>
      Theme.of(context).extension<AppColors>()?.success ?? Theme.of(context).colorScheme.primary;

  Color _warn(BuildContext context) =>
      Theme.of(context).extension<AppColors>()?.warn ?? Theme.of(context).colorScheme.tertiary;

  /// Icon and word, so the state does not hang on the colour alone.
  Widget _status(BuildContext context, SmartServiceInstance instance) {
    final theme = Theme.of(context);
    final error = instance.error;
    final (icon, text, color) = error != null && error.isNotEmpty
        ? (Icons.error_outline, error, theme.extension<AppColors>()?.error ?? theme.colorScheme.error)
        : !instance.ready
            ? (Icons.hourglass_empty, "Starting", theme.colorScheme.onSurfaceVariant)
            : (Icons.check_circle_outline, "On", _success(context));
    return Tooltip(
      message: text,
      triggerMode: TooltipTriggerMode.tap,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(icon, size: 16, color: color),
        const SizedBox(width: Spacing.xxs),
        Flexible(
          child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.labelMedium?.copyWith(color: color)),
        ),
      ]),
    );
  }

  Widget _legend(BuildContext context) {
    final style = Theme.of(context).textTheme.labelSmall;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text(formatHeatingTemperature(heatingColdTemperature), style: style),
      const SizedBox(width: Spacing.xxs),
      Container(
        width: 40,
        height: 8,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(4),
          gradient: const LinearGradient(colors: [heatingColdColor, heatingWarmColor]),
        ),
      ),
      const SizedBox(width: Spacing.xxs),
      Text(formatHeatingTemperature(heatingWarmTemperature), style: style),
    ]);
  }

  /// A legacy plan has one unnamed zone and shows no zone name.
  Widget _zoneBlock(BuildContext context, HeatingZone zone, DateTime now, {required bool named}) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final small = theme.textTheme.bodySmall;
    final planned = zone.schedule.target(now);
    final room = heatingMeanRoom([for (final t in zone.thermostats) m._values[t.id]?.room]);
    final (state, sentence) = heatingZoneSentence(
        room: room, planned: planned, manual: m._override(zone, now), heating: heatingZoneHeating(zone.thermostats, m._values));
    final (icon, color) = switch (state) {
      HeatingZoneState.heating => (Icons.local_fire_department, _warn(context)),
      HeatingZoneState.reached => (Icons.check, _success(context)),
      HeatingZoneState.idle => (Icons.thermostat, muted),
      HeatingZoneState.unknown => (Icons.warning_amber, _warn(context)),
    };
    final expanded = m._expanded(zone);
    final today = heatingLocalTime(now);
    final hatches = m._warmup == null ? null : m._warmupRow(zone)?.windows;
    final lightHatch = m._warmup?.mode == HeatingWarmupMode.show;
    final chevron = Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 20, color: muted);
    final summary = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (named)
        Row(children: [
          Expanded(child: Text(zone.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleSmall)),
          chevron,
        ]),
      Row(children: [
        Text(room == null ? "–" : formatHeatingTemperature(room),
            style: theme.textTheme.headlineSmall?.copyWith(color: room == null ? muted : null)),
        const SizedBox(width: Spacing.sm),
        Icon(icon, size: 18, color: color),
        const SizedBox(width: Spacing.xxs),
        Expanded(child: Text(sentence, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.bodyMedium)),
        if (!named) chevron,
      ]),
      for (final line in m._lines(zone, now))
        Row(children: [
          if (line.icon != null) ...[
            Icon(line.icon, size: 14, color: line.warn ? _warn(context) : muted),
            const SizedBox(width: Spacing.xxs),
          ],
          Expanded(
            child: Text(line.text,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: line.warn ? _warn(context) : muted)),
          ),
        ]),
      if (!expanded)
        SizedBox(
          height: SmSeHeatingSchedule._stripPx,
          child: CustomPaint(
            painter: _DayBarPainter(
              segments: zone.schedule.segmentsOf(today.weekday - 1),
              hatches: heatingWarmupHatches(hatches ?? const [], now, today.weekday - 1),
              hatchAlpha: lightHatch ? 0.45 : 1,
              base: theme.colorScheme.surfaceContainerHighest,
              nowMinute: today.hour * 60 + today.minute,
              nowColor: theme.colorScheme.onSurface,
              labelColor: muted,
              barHeight: 6,
              showLabels: false,
            ),
          ),
        )
      else
        const SizedBox(height: SmSeHeatingSchedule._stripPx),
    ]);
    return Container(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: theme.colorScheme.outlineVariant))),
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Semantics(
          button: true,
          label: "${expanded ? "Hide" : "Show"} details${named ? " of ${zone.name}" : ""}",
          child: InkWell(onTap: () => _toggle(zone), child: summary),
        ),
        if (expanded) ...[
          for (final (label, value) in _details(zone, now, planned))
            Row(children: [
              Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: small?.copyWith(color: muted))),
              const SizedBox(width: Spacing.sm),
              Text(value, style: small),
            ]),
          const SizedBox(height: Spacing.sm),
          MediaQuery.withClampedTextScaling(
            maxScaleFactor: SmSeHeatingSchedule._chartTextScale,
            child: _TimeOverview(plan: zone.schedule, now: now, expanded: true, warmupWindows: hatches ?? const [], lightHatch: lightHatch),
          ),
          const SizedBox(height: Spacing.sm),
        ],
      ]),
    );
  }

  /// The plan, its next switch and what each thermostat measures and is set to; a missing value is named.
  List<(String, String)> _details(HeatingZone zone, DateTime now, double planned) {
    final next = zone.schedule.nextSwitch(now);
    return [
      ("Plan now", formatHeatingTemperature(planned)),
      if (next != null) ("Next", "${formatHeatingTemperature(next.temperature)} at ${heatingClockText(now, next.at)}"),
      for (final t in zone.thermostats)
        (
          t.label,
          [
            switch (m._values[t.id]?.room) { final r? => formatHeatingTemperature(r), null => "no temperature" },
            if (m._values[t.id]?.target case final target?) "set to ${formatHeatingTemperature(target)}",
          ].join(", ")
        ),
    ];
  }
}

/// "17 °C from 20:00, in 3 h 10 min", with the weekday when the switch is not today.
String heatingNextLine(DateTime now, HeatingSwitch next) {
  final countdown = heatingCountdown(next.at.difference(now));
  return "${formatHeatingTemperature(next.temperature)} from ${heatingClockText(now, next.at)}${countdown == null ? "" : ", $countdown"}";
}

/// The row of today and, below it when [expanded], the seven days of the week.
class _TimeOverview extends StatelessWidget {
  const _TimeOverview({
    required this.plan,
    required this.now,
    required this.expanded,
    this.warmupWindows = const [],
    this.lightHatch = false,
  });

  final HeatingSchedule plan;
  final DateTime now;
  final bool expanded;

  /// The warm-up phases to hatch, and whether they are only a hint (mode show) rather than the plan.
  final List<HeatingWarmupWindow> warmupWindows;
  final bool lightHatch;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final local = heatingLocalTime(now);
    final today = local.weekday - 1;
    final nowMinute = local.hour * 60 + local.minute;
    final base = theme.colorScheme.surfaceContainerHighest;
    final scale = MediaQuery.textScalerOf(context).scale(100) / 100;
    Widget dayRow(String label, int d, {required bool labels, bool strong = false}) => SizedBox(
          height: SmSeHeatingSchedule._dayRowPx * scale,
          child: Row(children: [
            SizedBox(
              width: _labelWidth,
              child: Text(label,
                  maxLines: 1,
                  softWrap: false,
                  style: theme.textTheme.labelMedium?.copyWith(fontWeight: strong ? FontWeight.bold : FontWeight.normal)),
            ),
            Expanded(
              child: CustomPaint(
                size: const Size.fromHeight(20),
                painter: _DayBarPainter(
                  segments: plan.segmentsOf(d),
                  hatches: heatingWarmupHatches(warmupWindows, now, d),
                  hatchAlpha: lightHatch ? 0.45 : 1,
                  base: base,
                  nowMinute: d == today ? nowMinute : null,
                  nowColor: theme.colorScheme.onSurface,
                  labelColor: theme.colorScheme.onSurfaceVariant,
                  barHeight: labels ? 20 : 14,
                  showLabels: labels,
                ),
              ),
            ),
          ]),
        );
    return Column(children: [
      Row(children: [
        const SizedBox(width: _labelWidth),
        Expanded(
          child: SizedBox(
            height: SmSeHeatingSchedule._axisPx * scale,
            child: Stack(children: [
              for (final h in const [0, 6, 12, 18, 24])
                Align(alignment: Alignment(-1 + 2 * h / 24, 0), child: Text("$h", style: theme.textTheme.labelSmall)),
            ]),
          ),
        ),
      ]),
      dayRow("Today", today, labels: true, strong: true),
      if (expanded)
        for (var d = 0; d < 7; d++) dayRow(heatingDayNames[d], d, labels: false, strong: d == today),
    ]);
  }

  static const _labelWidth = 48.0;
}

class _DayBarPainter extends CustomPainter {
  _DayBarPainter({
    required this.segments,
    this.hatches = const [],
    this.hatchAlpha = 1,
    required this.base,
    required this.nowMinute,
    required this.nowColor,
    required this.labelColor,
    required this.barHeight,
    required this.showLabels,
  });

  final List<HeatingSegment> segments;
  final List<HeatingHatch> hatches;
  final double hatchAlpha;
  final Color base;
  final int? nowMinute;
  final Color nowColor, labelColor;
  final double barHeight;
  final bool showLabels;

  /// Dark enough to read on both ends of the colour scale.
  static const _onHeat = Color(0xDD000000);

  @override
  void paint(Canvas canvas, Size size) {
    final y = (size.height - barHeight) / 2;
    final scale = size.width / heatingMinutesPerDay;
    for (final s in segments) {
      final rect = Rect.fromLTRB(s.from * scale, y, s.to * scale, y + barHeight);
      canvas.drawRect(rect, Paint()..color = s.planned ? heatingTemperatureColor(s.temperature) : base);
      if (!showLabels) continue;
      final t = s.temperature;
      final tp = TextPainter(
        text: TextSpan(
          text: t == t.roundToDouble() ? "${t.toInt()}°" : "$t°",
          style: TextStyle(fontSize: 11, color: s.planned ? _onHeat : labelColor),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      // Drawn only where it fits, so narrow segments stay unlabelled.
      if (tp.width + 4 <= rect.width) tp.paint(canvas, Offset(rect.left + (rect.width - tp.width) / 2, y + (barHeight - tp.height) / 2));
    }
    for (final h in hatches) {
      _hatch(canvas, Rect.fromLTRB(h.from * scale, y, h.to * scale, y + barHeight), heatingTemperatureColor(h.temperature));
    }
    final now = nowMinute;
    if (now != null) {
      canvas.drawRect(Rect.fromLTWH(now * scale - 1, y - 2, 2, barHeight + 4), Paint()..color = nowColor);
    }
  }

  /// Diagonal stripes in [color] over a faint fill, clipped to [rect].
  void _hatch(Canvas canvas, Rect rect, Color color) {
    canvas.save();
    canvas.clipRect(rect);
    canvas.drawRect(rect, Paint()..color = color.withValues(alpha: 0.25 * hatchAlpha));
    final stripe = Paint()
      ..color = color.withValues(alpha: hatchAlpha)
      ..strokeWidth = 1.5;
    const step = 5.0;
    for (var x = rect.left - rect.height; x < rect.right; x += step) {
      canvas.drawLine(Offset(x, rect.bottom), Offset(x + rect.height, rect.top), stripe);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DayBarPainter old) =>
      old.segments != segments ||
      old.hatches != hatches ||
      old.hatchAlpha != hatchAlpha ||
      old.base != base ||
      old.nowMinute != nowMinute ||
      old.nowColor != nowColor ||
      old.labelColor != labelColor ||
      old.barHeight != barHeight ||
      old.showLabels != showLabels;
}
