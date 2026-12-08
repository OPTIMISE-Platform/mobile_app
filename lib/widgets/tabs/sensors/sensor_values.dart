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
import 'dart:collection';
import 'package:mobile_app/mixins/resume_refresh_mixin.dart';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/live/live_values.dart';
import 'package:mobile_app/config/functions/function_config.dart';
import 'package:mobile_app/models/device_group.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/device_search_filter.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/sensor_pin.dart';
import 'package:mobile_app/models/sensor_tab.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/services/device_connection_states.dart';
import 'package:mobile_app/services/devices.dart';
import 'package:mobile_app/services/haptic_feedback_proxy.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/delay_circular_progress_indicator.dart';
import 'package:mobile_app/widgets/shared/no_permission.dart';
import 'package:mobile_app/widgets/tabs/device_tabs.dart';
import 'package:mobile_app/widgets/tabs/sensors/name_icon_dialog.dart';
import 'package:mobile_app/widgets/tabs/sensors/reorder_page.dart';
import 'package:mobile_app/widgets/tabs/sensors/sensor_display.dart';
import 'package:mobile_app/widgets/tabs/sensors/sensor_icons.dart';
import 'package:mobile_app/widgets/tabs/sensors/sensor_picker.dart';
import 'package:mobile_app/widgets/tabs/sensors/sensor_sparkline.dart';
import 'package:mobile_app/widgets/tabs/shared/state_time.dart';
import 'package:mobile_app/widgets/tabs/shared/value_change.dart';
import 'package:mobile_app/widgets/tabs/sensors/switch_commands.dart';
import 'package:mobile_app/widgets/tabs/sensors/switch_tile.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/chart.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/control_cards.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/detail_labels.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/inline_control.dart';
import 'package:mobile_app/widgets/tabs/shared/device_state_action.dart';
import 'package:mobile_app/shared/device_controls.dart';
import 'package:mobile_app/shared/unavailability.dart';
import 'package:mobile_app/shared/error_reporter.dart';

/// Fetches the pinned devices by id. Replaceable so a test can serve them as
/// the device cache would, which needs Isar.
@visibleForTesting
Future<DeviceInstanceWithTotal> Function(List<String> deviceIds)
loadPinnedDevices = _loadPinnedDevices;

Future<DeviceInstanceWithTotal> _loadPinnedDevices(List<String> deviceIds) =>
    DevicesService.getDevices(
      deviceIds.length,
      0,
      DeviceSearchFilter('', deviceIds: deviceIds),
      null,
    );

/// A page of user-defined tabs, each showing a freely composed set of
/// individual sensor values as cards.
///
/// The configuration lives in [Settings] (see `getSensorTabs`), so it is a user
/// preference that survives cache clears. Pinned devices are fetched by id
/// rather than read from `AppState().devices`, which only holds the currently
/// filtered page of devices.
class SensorValues extends StatefulWidget {
  const SensorValues({super.key});

  @override
  State<SensorValues> createState() => _SensorValuesState();
}

class _SensorValuesState extends State<SensorValues>
    with ResumeRefreshMixin {
  StreamSubscription? _fabSubscription;
  StreamSubscription? _refreshSubscription;
  DeviceTabsState? parentState;

  List<SensorTab> _tabs = [];
  int _selected = 0;

  /// Devices of the selected tab by id, carrying the prepared states whose
  /// values we show.
  final Map<String, DeviceInstance> _devices = {};

  /// Live watches of the devices in [_devices], by id, each with the device
  /// object it was made for: a load replaces the objects, and an update must
  /// reach the one on screen. See [_syncLive].
  final Map<String, (DeviceInstance, LiveHandle)> _live = {};

  /// Device groups of the selected tab by id, for pins that target a group.
  final Map<String, DeviceGroup> _groups = {};
  bool _loading = false;
  String? _error;

  /// Last two hours of history per pin, drawn behind the card. Loaded after the
  /// values so a slow history never delays the readings.
  final Map<SensorPin, SparkSeries> _sparklines = {};

  /// What the last load wrote into each state on screen, by identity, so a
  /// switch command's read-back replaces only a value nothing wrote since.
  final Map<DeviceState, Object?> _loadedValues = LinkedHashMap.identity();

  /// The load running, and whether another one was asked for meanwhile.
  Future<void>? _loadInFlight;
  bool _loadAgain = false;

  StreamSubscription<SwitchCommandEnd>? _switchSubscription;

  SensorTab? get _currentTab =>
      _selected >= 0 && _selected < _tabs.length ? _tabs[_selected] : null;

  List<SensorPin> get _pins => _currentTab?.pins ?? const [];

  @override
  void initState() {
    super.initState();
    _tabs = Settings.getSensorTabs();
    parentState =
        context.findAncestorStateOfType<State<DeviceTabs>>()
            as DeviceTabsState?;
    _fabSubscription = parentState?.fabPressed.listen((_) => _onFabPressed());
    _refreshSubscription = AppState().refreshPressed.listen(
      (_) => _loadValues(),
    );
    _switchSubscription = SwitchCommands.ended.listen(_onSwitchCommandEnded);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _loadValues();
    });
  }

  @override
  void dispose() {
    _fabSubscription?.cancel();
    _refreshSubscription?.cancel();
    _switchSubscription?.cancel();
    for (final entry in _live.values) {
      entry.$2.release();
    }
    _live.clear();
    super.dispose();
  }

  Iterable<DeviceState> _statesOf(
    Iterable<DeviceInstance> devices,
    Iterable<DeviceGroup> groups,
  ) => [
    for (final d in devices) ...d.states,
    for (final g in groups) ...g.states,
  ];

  /// Shows a command's read-back on another object of its state that a load
  /// filled while it ran, unless something wrote that state since, and ends
  /// the spinner of a tile whose command a page before this one started.
  void _onSwitchCommandEnded(SwitchCommandEnd end) {
    if (!mounted) return;
    if (end.readBack) {
      for (final state in _statesOf(_devices.values, _groups.values)) {
        if (identical(state, end.measurement) || !end.isFor(state)) continue;
        if (!_loadedValues.containsKey(state) ||
            !identical(state.value, _loadedValues[state])) {
          continue;
        }
        state.value = end.measurement.value;
      }
    }
    setState(() {});
  }

  @override
  void onResumed() => _loadValues();

  // ---------------------------------------------------------------------------
  // Loading
  // ---------------------------------------------------------------------------

  /// Loads the values of the selected tab only — switching tabs reloads.
  ///
  /// One load at a time, with one more after it when asked for meanwhile: an
  /// older load landing after a newer one would write its older values into
  /// the shared group states.
  Future<void> _loadValues() {
    final running = _loadInFlight;
    if (running != null) {
      _loadAgain = true;
      return running;
    }
    final load = _loadUntilCurrent();
    _loadInFlight = load;
    return load.whenComplete(() => _loadInFlight = null);
  }

  Future<void> _loadUntilCurrent() async {
    do {
      _loadAgain = false;
      await _loadOnce();
    } while (_loadAgain && mounted);
  }

  Future<void> _loadOnce() async {
    final tab = _currentTab;
    final pins = _pins;
    if (pins.isEmpty) {
      setState(() {
        _devices.clear();
        _groups.clear();
        _error = null;
        _loading = false;
      });
      _syncLive();
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await AppState().ensureInitialized();

      // Groups are already held by AppState (the tab shell loads them), while
      // pinned devices have to be fetched by id.
      final groupIds = pins.map((p) => p.groupId).whereType<String>().toSet();
      if (groupIds.isNotEmpty && AppState().deviceGroups.isEmpty) {
        // The tab shell normally loads them, but this page can be the start
        // page and run before that finishes.
        await AppState().loadDeviceGroups();
      }
      final groups = AppState().deviceGroups
          .where((g) => groupIds.contains(g.id))
          .toList();
      for (final group in groups) {
        group.prepareStates();
      }

      final deviceIds = pins
          .map((p) => p.deviceId)
          .whereType<String>()
          .toSet()
          .toList();
      var devices = <DeviceInstance>[];
      var local = <DeviceInstance>[];
      var remote = <DeviceInstance>[];
      Future<void> gatewayStates = Future.value();
      Future<void> platformStates = Future.value();
      if (deviceIds.isNotEmpty) {
        final result = await loadPinnedDevices(deviceIds);
        devices = result.devices;
        local = devices
            .where((d) => d.network?.localGateways?.isNotEmpty == true)
            .toList();
        remote = devices
            .where((d) => d.network?.localGateways?.isNotEmpty != true)
            .toList();
        // Before the values, as in the device list: a device the cache still
        // calls offline would get no values, and one gone offline since a
        // command. Each part waits for its own states only.
        gatewayStates = refreshGatewayConnectionStates(local);
        platformStates = refreshPlatformConnectionStates(
          remote,
          platformStatesFresh: !result.fromCache,
        );
        await AppState().ensureDeviceTypes(
          devices.map((d) => d.device_type_id),
        );
        for (final device in devices) {
          final deviceType = AppState().deviceTypes[device.device_type_id];
          if (deviceType != null) device.prepareStates(deviceType);
        }
      }
      _showNew(devices, groups);

      // Only request the functions actually pinned, not every state.
      final functionIds = pins.map((p) => p.functionId).toSet().toList();
      await Future.wait([
        gatewayStates.then((_) => _loadStates(local, groups, functionIds)),
        platformStates.then((_) => _loadStates(remote, const [], functionIds)),
      ]);
      if (!mounted) return;
      setState(() {
        _loadedValues
          ..clear()
          ..addEntries(
            _statesOf(devices, groups).map((s) => MapEntry(s, s.value)),
          );
        _devices
          ..clear()
          ..addEntries(devices.map((d) => MapEntry(d.id, d)));
        _groups
          ..clear()
          ..addEntries(groups.map((g) => MapEntry(g.id, g)));
        _loading = false;
      });
      _syncLive();
      unawaited(_loadSparklines(_upgradeLegacyPins(tab, pins)));
    } catch (e, s) {
      ErrorReporter.log('Could not load sensor values', e, s);
      if (!mounted) return;
      setState(() {
        _error = 'Could not load sensor values';
        _loading = false;
      });
    }
  }

  /// Puts devices and groups that no card shows yet on screen before their
  /// values, which then arrive as they are answered. One already shown keeps
  /// its last values until the load ends.
  void _showNew(List<DeviceInstance> devices, List<DeviceGroup> groups) {
    if (!mounted) return;
    final newDevices = devices.where((d) => !_devices.containsKey(d.id));
    final newGroups = groups.where((g) => !_groups.containsKey(g.id));
    if (newDevices.isEmpty && newGroups.isEmpty) return;
    setState(() {
      _devices.addEntries(newDevices.map((d) => MapEntry(d.id, d)));
      _groups.addEntries(newGroups.map((g) => MapEntry(g.id, g)));
    });
    _syncLive();
  }

  /// Makes the live watches match [_devices]. A reloaded object is watched
  /// before the old one is released, so a reload keeps the subscription and
  /// the connection. Groups are not watched; their values come from the group
  /// load.
  void _syncLive() {
    final released = <LiveHandle>[];
    for (final id in _live.keys.toList()) {
      if (!_devices.containsKey(id)) released.add(_live.remove(id)!.$2);
    }
    for (final device in _devices.values) {
      final current = _live[device.id];
      if (current != null && identical(current.$1, device)) continue;
      if (current != null) released.add(current.$2);
      _live[device.id] = (device, LiveValues.instance.watch(device));
    }
    for (final handle in released) {
      handle.release();
    }
  }

  Future<void> _loadStates(
    List<DeviceInstance> devices,
    List<DeviceGroup> groups,
    List<String> functionIds,
  ) async {
    if (devices.isEmpty && groups.isEmpty) return;
    final loadStartedAt = SwitchCommands.beginLoad();
    await AppState().loadStates(devices, groups, functionIds);
    // Also when unmounted: a group's states are shared with other pages.
    SwitchCommands.reapply(_statesOf(devices, groups), loadStartedAt);
  }

  /// Rewrites, in memory, the pins of [tab] written before aspect lists that
  /// now resolve to one state, so that picking the state again reads as
  /// already added; the next save of the tabs stores them. Ambiguous pins stay,
  /// and so do group pins while the group's cached criteria may be stale.
  /// Returns the pins now on the tab.
  List<SensorPin> _upgradeLegacyPins(SensorTab? tab, List<SensorPin> pins) {
    // The tab may have been switched or edited while the values loaded.
    if (tab == null || !identical(_currentTab, tab)) return pins;
    final upgraded = <SensorPin>[];
    for (final pin in pins) {
      final group = pin.isGroup ? _groups[pin.groupId] : null;
      final states = group != null
          ? (group.criteriaMayPredateAspectLists ? null : group.states)
          : _devices[pin.deviceId]?.states;
      final next = (states == null ? null : pin.upgradedIn(states)) ?? pin;
      // An old pin can turn into one that is already on the tab.
      if (!upgraded.contains(next)) upgraded.add(next);
    }
    var changed = upgraded.length != pins.length;
    for (var i = 0; !changed && i < pins.length; i++) {
      changed = !identical(upgraded[i], pins[i]);
    }
    if (!changed) return pins;
    final tabs = [..._tabs];
    tabs[_selected] = tab.copyWith(pins: upgraded);
    setState(() => _tabs = tabs);
    return upgraded;
  }

  /// Whether [a] and [b] are the same value, also when one is the old-format
  /// pin that [_upgradeLegacyPins] has replaced in the meantime.
  bool _samePin(SensorPin a, SensorPin b) {
    if (a == b) return true;
    final state = _stateFor(a);
    return state != null && identical(state, _stateFor(b));
  }

  /// Fetches each pin's 2h history in the background, showing every sparkline
  /// as soon as it arrives rather than waiting for all of them.
  Future<void> _loadSparklines(List<SensorPin> pins) async {
    await Future.wait(
      pins.map((pin) async {
        final state = _stateFor(pin);
        if (state == null || !canShowSparkline(state)) return;
        final values = await loadSparklineValues(state);
        if (values == null || !mounted) return;
        // The tab may have been switched while this was in flight.
        if (!_pins.contains(pin)) return;
        setState(() => _sparklines[pin] = values);
      }),
    );
  }

  /// The live state a pin refers to, or null while it hasn't loaded (or the
  /// device/group/value no longer exists).
  DeviceState? _stateFor(SensorPin pin) {
    final states = pin.isGroup
        ? _groups[pin.groupId]?.states
        : _devices[pin.deviceId]?.states;
    if (states == null) return null;
    return pin.findIn(states);
  }

  /// The device or group a pin belongs to, the card's subtitle by default.
  String _ownerName(SensorPin pin) {
    if (pin.isGroup) {
      return _groups[pin.groupId]?.name ?? 'Unknown group';
    }
    return _devices[pin.deviceId]?.displayName ?? 'Unknown device';
  }

  /// The title of a pin's card: its alias, else the detail page's label of the
  /// value, with what tells it from its siblings appended.
  String _titleOf(SensorPin pin, DeviceState? state) => pin.alias ?? _defaultTitleOf(pin, state);

  String _defaultTitleOf(SensorPin pin, DeviceState? state) {
    if (state == null) return 'Unavailable';
    final device = pin.isGroup ? null : _devices[pin.deviceId];
    final group = pin.isGroup ? _groups[pin.groupId] : null;
    final states = device?.states ?? group?.states;
    if (states == null) return sensorTitle(state);
    final shown = device?.states ?? group!.shownStates;
    return joinedLabel(sensorLabel(state, shown, device, states: states, isGroup: group != null));
  }

  /// The card's small top line: what the user typed, or the owner's name.
  String _subtitleOf(SensorPin pin) => pin.subtitle ?? _ownerName(pin);

  /// What a card listens to for value changes.
  Listenable _notifierFor(SensorPin pin) =>
      (pin.isGroup
          ? _groups[pin.groupId]?.stateNotifier
          : _devices[pin.deviceId]?.stateNotifier) ??
      _neverNotifies;

  // ---------------------------------------------------------------------------
  // Persistence helpers
  // ---------------------------------------------------------------------------

  Future<void> _saveTabs(List<SensorTab> tabs, {int? select}) async {
    await Settings.setSensorTabs(tabs);
    if (!mounted) return;
    setState(() {
      _tabs = tabs;
      if (select != null) _selected = select;
      if (_selected >= _tabs.length) _selected = _tabs.length - 1;
      if (_selected < 0) _selected = 0;
    });
  }

  /// Replaces the selected tab's pins.
  Future<void> _updateCurrentPins(List<SensorPin> pins) async {
    final current = _currentTab;
    if (current == null) return;
    final tabs = [..._tabs];
    tabs[_selected] = current.copyWith(pins: pins);
    await _saveTabs(tabs);
  }

  // ---------------------------------------------------------------------------
  // Tab actions
  // ---------------------------------------------------------------------------

  Future<void> _addTab() async {
    final result = await showNameIconDialog(
      context,
      title: 'New tab',
      nameHint: 'Tab name',
      confirmLabel: 'Create',
    );
    if (result == null || !mounted) return;
    final tabs = [
      ..._tabs,
      SensorTab.create(name: result.name, iconName: result.iconName),
    ];
    await _saveTabs(tabs, select: tabs.length - 1);
    await _loadValues();
  }

  Future<void> _editTab(int index) async {
    final tab = _tabs[index];
    final result = await showNameIconDialog(
      context,
      title: 'Edit tab',
      initialName: tab.name,
      initialIconName: tab.iconName,
      nameHint: 'Tab name',
    );
    if (result == null || !mounted) return;
    final tabs = [..._tabs];
    tabs[index] = tab.copyWith(
      name: result.name,
      iconName: result.iconName ?? '', // empty clears
    );
    await _saveTabs(tabs);
  }

  Future<void> _deleteTab(int index) async {
    final tab = _tabs[index];
    final confirmed = await showAdaptiveDialog<bool>(
      context: context,
      builder: (_) => AlertDialog.adaptive(
        title: const Text('Delete tab'),
        content: Text(
          tab.pins.isEmpty
              ? 'Delete "${tab.name}"?'
              : 'Delete "${tab.name}" and its ${tab.pins.length} value(s)?',
        ),
        actions: [
          TextButton(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(context, false),
          ),
          TextButton(
            child: const Text('Delete'),
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final tabs = [..._tabs]..removeAt(index);
    await _saveTabs(tabs, select: index > 0 ? index - 1 : 0);
    await _loadValues();
  }

  Future<void> _showTabMenu(int index) async {
    HapticFeedbackProxy.lightImpact();
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (_) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('Rename / change icon'),
              onTap: () => Navigator.pop(context, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.swap_vert),
              title: const Text('Reorder values'),
              onTap: () => Navigator.pop(context, 'reorderValues'),
            ),
            ListTile(
              leading: const Icon(Icons.reorder),
              title: const Text('Reorder tabs'),
              onTap: () => Navigator.pop(context, 'reorderTabs'),
            ),
            ListTile(
              leading: const Icon(Icons.delete),
              title: const Text('Delete tab'),
              onTap: () => Navigator.pop(context, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == 'edit') await _editTab(index);
    if (action == 'reorderValues') await _reorderValues();
    if (action == 'reorderTabs') await _reorderTabs();
    if (action == 'delete') await _deleteTab(index);
  }

  Future<void> _reorderTabs() async {
    final reordered = await reorderItems<SensorTab>(
      context,
      title: 'Reorder tabs',
      items: _tabs,
      label: (t) => t.name,
      icon: (t) => sensorIcon(t.iconName),
      subtitle: (t) => '${t.pins.length} value(s)',
    );
    if (reordered == null || !mounted) return;
    // Keep showing the same tab after the move.
    final currentId = _currentTab?.id;
    final newIndex = currentId == null
        ? 0
        : reordered
              .indexWhere((t) => t.id == currentId)
              .clamp(0, reordered.length - 1);
    await _saveTabs(reordered, select: newIndex);
  }

  Future<void> _reorderValues() async {
    final current = _currentTab;
    if (current == null) return;
    final reordered = await reorderItems<SensorPin>(
      context,
      title: 'Reorder values',
      items: current.pins,
      label: (p) {
        final state = _stateFor(p);
        return _titleOf(p, state);
      },
      icon: (p) => sensorIcon(p.iconName),
      // The card's own subtitle even when hidden there — this list needs
      // something to tell two values of one device apart.
      subtitle: _subtitleOf,
    );
    if (reordered == null || !mounted) return;
    await _updateCurrentPins(reordered);
  }

  // ---------------------------------------------------------------------------
  // Value actions
  // ---------------------------------------------------------------------------

  /// The FAB creates the first tab when there is none, otherwise adds values.
  Future<void> _onFabPressed() async {
    if (_tabs.isEmpty) {
      await _addTab();
      return;
    }
    await _addSensors();
  }

  /// Adds every value the user checked in one trip through the picker.
  Future<void> _addSensors() async {
    if (_currentTab == null) return;
    // The picker shows the values already here as taken, so nothing it returns
    // should be a duplicate — filtered anyway, since a duplicate would make two
    // cards that can't be told apart.
    final picked = await pickSensors(context, existing: _pins);
    if (picked == null || !mounted) return;
    final added = picked.where((p) => !_pins.any((e) => _samePin(e, p))).toList();
    if (added.isEmpty) return;
    await _updateCurrentPins([..._pins, ...added]);
    await _loadValues();
  }

  Future<void> _editPin(SensorPin pin) async {
    final state = _stateFor(pin);
    final result = await showNameIconDialog(
      context,
      title: 'Edit value',
      initialName: pin.alias ?? '',
      initialIconName: pin.iconName,
      // Both fields fall back to what the card would show on its own, so the
      // hints double as a preview of leaving them empty.
      nameHint: state != null ? _defaultTitleOf(pin, state) : 'Title',
      nameRequired: false,
      withSubtitle: true,
      initialSubtitle: pin.subtitle ?? '',
      subtitleHint: _ownerName(pin),
      initialSubtitleHidden: pin.hideSubtitle,
    );
    if (result == null || !mounted) return;
    final index = _pins.indexWhere((p) => _samePin(p, pin));
    if (index < 0) return;
    final pins = [..._pins];
    pins[index] = pins[index].copyWith(
      alias: result.name, // empty clears
      iconName: result.iconName ?? '',
      subtitle: result.subtitle, // empty falls back to the device/group name
      hideSubtitle: result.subtitleHidden,
    );
    await _updateCurrentPins(pins);
  }

  Future<void> _removePin(SensorPin pin, String label) async {
    final confirmed = await showAdaptiveDialog<bool>(
      context: context,
      builder: (_) => AlertDialog.adaptive(
        title: const Text('Remove value'),
        content: Text('Remove "$label" from this tab?'),
        actions: [
          TextButton(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(context, false),
          ),
          TextButton(
            child: const Text('Remove'),
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _updateCurrentPins(_pins.where((p) => !_samePin(p, pin)).toList());
  }

  Future<void> _showPinMenu(SensorPin pin, String label) async {
    HapticFeedbackProxy.lightImpact();
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (_) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.edit),
              title: const Text('Edit title / subtitle / icon'),
              onTap: () => Navigator.pop(context, 'edit'),
            ),
            ListTile(
              leading: const Icon(Icons.delete),
              title: const Text('Remove value'),
              onTap: () => Navigator.pop(context, 'remove'),
            ),
          ],
        ),
      ),
    );
    if (action == 'edit') await _editPin(pin);
    if (action == 'remove') await _removePin(pin, label);
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // Rebuilds the tiles when a gateway is paired, found or lost, which
    // decides whether a device counts as local; values are not reloaded.
    context.select<AppState, int>(
      (state) => Object.hashAll([
        for (final n in state.networks) ...[
          n.id,
          identityHashCode(n.localGateways),
          n.localGateways?.length,
        ],
      ]),
    );
    if (_tabs.isEmpty) return _buildNoTabsState();

    return Column(
      children: [
        _buildTabStrip(),
        // Reloads keep the current values on screen (on resume, for instance),
        // so without this the page would refresh with no sign of it. Same
        // height as the divider it replaces, to avoid shifting the grid.
        // When nothing is loaded yet the body shows a full spinner instead.
        if (_loading && (_devices.isNotEmpty || _groups.isNotEmpty))
          const _RefreshingBar()
        else
          const Divider(height: 2),
        Expanded(
          child: RefreshIndicator(
            onRefresh: () async {
              HapticFeedbackProxy.lightImpact();
              await _loadValues();
            },
            child: Scrollbar(child: _buildTabBody()),
          ),
        ),
      ],
    );
  }

  Widget _buildTabStrip() {
    // This strip is body content, not an AppBar.bottom, so it does not pick
    // up AppBarTheme on its own - width: double.infinity so the card tone
    // fills the row instead of just the (possibly narrower) scrollable
    // content, which would leave a patchy edge.
    return Container(
      width: double.infinity,
      color: Theme.of(context).appBarTheme.backgroundColor,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: [
              for (var i = 0; i < _tabs.length; i++) _buildTabChip(i),
              IconButton(
                tooltip: 'New tab',
                icon: const Icon(Icons.add),
                onPressed: _addTab,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTabChip(int index) {
    final tab = _tabs[index];
    final selected = index == _selected;
    final icon = sensorIcon(tab.iconName);
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () {
          if (selected) return;
          setState(() => _selected = index);
          _loadValues();
        },
        onLongPress: () => _showTabMenu(index),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: selected ? context.appColors.app : Colors.transparent,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: selected
                  ? context.appColors.app
                  // Not dividerColor: that now equals colorScheme.outline,
                  // which is deliberately more visible than a chip outline
                  // should be.
                  : Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 18,
                  color: selected ? Theme.of(context).colorScheme.onPrimaryContainer : null,
                ),
                const SizedBox(width: 6),
              ],
              Text(
                tab.name,
                style: TextStyle(
                  color: selected ? Theme.of(context).colorScheme.onPrimaryContainer : null,
                  fontWeight: selected ? FontWeight.bold : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTabBody() {
    if (_pins.isEmpty) return _buildEmptyTabState();
    // A tab holding only group values never fills _devices, so both checks have
    // to look at either kind — otherwise such a tab would keep showing the
    // full-page spinner while the refresh bar was already up, and would swallow
    // load errors.
    final loadedAnything = _devices.isNotEmpty || _groups.isNotEmpty;
    if (_error != null && !loadedAnything) {
      return _buildFullHeightMessage(Text(_error!));
    }
    if (_loading && !loadedAnything) {
      return _buildFullHeightMessage(const DelayedCircularProgressIndicator());
    }
    // mainAxisExtent instead of a fixed childAspectRatio: the ratio alone
    // does not grow with the text scale, so the subtitle and the two-line
    // title overflowed the card at larger scales. The extent below adds
    // exactly that growth on top of the original width/1.05 height, so
    // scale 1.0 renders unchanged and larger scales get the extra room the
    // labels actually need; the value itself may still shrink further via
    // its own FittedBox.
    return LayoutBuilder(
      builder: (context, constraints) {
        const horizontalPadding = Spacing.md;
        const crossAxisSpacing = 8.0;
        final cellWidth =
            (constraints.maxWidth - horizontalPadding * 2 - crossAxisSpacing) /
                2;
        final cellHeight = cellWidth / 1.05 + _cardLabelGrowth(context);
        return GridView.builder(
          padding: Spacing.listPadding(context, horizontal: horizontalPadding),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 2,
            mainAxisExtent: cellHeight,
            crossAxisSpacing: crossAxisSpacing,
            mainAxisSpacing: 8,
          ),
          itemCount: _pins.length,
          itemBuilder: (_, i) => _buildCard(_pins[i]),
        );
      },
    );
  }

  /// How much taller a card's label area (subtitle plus the two-line title)
  /// grew at the current text scale compared to scale 1.0.
  ///
  /// Measures one line of each style directly rather than assuming a line
  /// height factor, so it stays correct if the ambient text style changes.
  double _cardLabelGrowth(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final ambient = DefaultTextStyle.of(context).style;
    final subtitleStyle = ambient.merge(const TextStyle(fontSize: 12));
    final titleStyle = ambient.merge(const TextStyle(fontWeight: FontWeight.bold));

    double labelHeight(TextScaler s) =>
        _lineHeight(context, subtitleStyle, s) +
        2 * _lineHeight(context, titleStyle, s);

    final grown = labelHeight(scaler) - labelHeight(TextScaler.noScaling);
    return grown > 0 ? grown : 0;
  }

  double _lineHeight(BuildContext context, TextStyle style, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(text: 'Ag', style: style),
      textDirection: Directionality.of(context),
      textScaler: scaler,
    )..layout();
    return painter.height;
  }

  Widget _buildNoTabsState() {
    return Center(
      child: Padding(
        padding: Spacing.inset,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Text(
              'No tabs yet',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            const Text(
              'Create a tab to group the sensor values you want to see.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: _addTab,
              child: const Text('Create tab'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyTabState() {
    return LayoutBuilder(
      builder: (context, constraint) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraint.maxHeight),
          child: Center(
            child: Padding(
              padding: Spacing.inset,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Text(
                    'No values yet',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Add sensor values with the + button to show them here.',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 16),
                  ElevatedButton(
                    onPressed: _addSensors,
                    child: const Text('Add values'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFullHeightMessage(Widget child) {
    return LayoutBuilder(
      builder: (context, constraint) => SingleChildScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraint.maxHeight),
          child: Center(child: child),
        ),
      ),
    );
  }

  Widget _buildCard(SensorPin pin) {
    final device = pin.isGroup ? null : _devices[pin.deviceId];
    final group = pin.isGroup ? _groups[pin.groupId] : null;
    final state = _stateFor(pin);

    // Rebuild just this card when its device's or group's values change, so
    // values that arrive progressively show up without rebuilding the grid.
    return ListenableBuilder(
      listenable: Listenable.merge([_notifierFor(pin), AccountPermissions.instance]),
      builder: (context, _) {
        final title = _titleOf(pin, state);
        final icon = sensorIcon(pin.iconName);
        final states = device?.states ?? group?.states;
        // Without a state yet the pin's function is all there is to go by. An
        // account that may not switch it gets the plain reading card.
        final switchTile = !pin.isControlling &&
            _mayControl(device, group) &&
            isOnOffReading(pin.functionId) &&
            (state == null ||
                states == null ||
                isSwitchableOnOff(state, states, isGroup: group != null));
        final reading = onOffReadingOf(state?.value);
        final unavailability = device != null
            ? deviceUnavailability(device)
            : group != null
            ? groupUnavailability(group)
            : null;
        final toggle = switchTile
            ? _switchActionFor(pin, state, device, group)
            : null;
        final setpoint = switchTile ? null : _setpointOf(state, device, group);

        // The chart queries by device and service, which a group value has
        // neither of — the detail page disables it for groups too.
        final openChart = !switchTile &&
                state != null &&
                state.value is num &&
                device != null
            ? () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => Chart(state),
                ),
              )
            : null;

        return Card(
          color: switchTile &&
                  reading == OnOffReading.on &&
                  unavailability == null
              ? switchTileOnColor(Theme.of(context))
              : null,
          // One node for TalkBack: the title, the state and the toggle.
          child: _mergeSemanticsIf(
            switchTile,
            InkWell(
              // Without a chart the card had no tap action of its own, so a tap
              // that missed the small value button rippled the whole card and did
              // nothing — which is every switch, and every group value. Let the
              // card trigger the action in that case.
              onTap: switchTile
                  ? toggle
                  : openChart ?? _actionFor(state, device, group),
              onLongPress: () => _showPinMenu(pin, title),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (_sparklines[pin] != null)
                    Sparkline(_sparklines[pin]!, color: context.appColors.appInk),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (!pin.hideSubtitle) ...[
                          Row(
                            children: [
                              if (pin.isGroup) ...[
                                Icon(
                                  Icons.devices_other,
                                  size: 12,
                                  color: Theme.of(
                                    context,
                                  ).textTheme.bodySmall?.color,
                                ),
                                const SizedBox(width: 3),
                              ],
                              Expanded(
                                child: Text(
                                  _subtitleOf(pin),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  // Not textTheme.bodySmall: its M3 height (16px
                                  // line) is taller than this literal's natural
                                  // one and, stacked with the figure role below,
                                  // overflowed the card at a large text scale.
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(context).textTheme.bodySmall?.color,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                        ],
                        Row(
                          children: [
                            if (icon != null) ...[
                              Icon(icon, size: 18),
                              const SizedBox(width: 4),
                            ],
                            Expanded(
                              child: Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                        // Expanded, not a Spacer plus a plain Align: that gave
                        // the value its natural, unbounded height, which grew
                        // with the text scale same as the title and could
                        // overflow the card before its own FittedBox ever got
                        // a chance to shrink it.
                        Expanded(
                          child: Align(
                            alignment: switchTile
                                ? Alignment.bottomLeft
                                : Alignment.bottomRight,
                            child: _withTime(
                              state,
                              device,
                              leftAligned: switchTile,
                              stable: setpoint != null,
                              child: switchTile
                                  ? SwitchTileFooter(
                                      reading: reading,
                                      refused: state?.readRefused ?? false,
                                      unavailable: unavailability,
                                      busy: state != null &&
                                          (state.transitioning ||
                                              SwitchCommands.isRunning(state)),
                                      onToggle: toggle,
                                    )
                                  : _buildValue(state, device, group, setpoint),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// [child] with the time of the reading's last message below it. Groups
  /// show nothing: their members' times differ.
  ///
  /// A [stable] child keeps its place in the tree while the time comes and
  /// goes, so a stepper in it keeps the value it has not sent yet.
  Widget _withTime(
    DeviceState? state,
    DeviceInstance? device, {
    required bool leftAligned,
    bool stable = false,
    required Widget child,
  }) {
    if (device == null || state == null) return child;
    final time = state.lastMessageTime;
    final showTime = time != null &&
        !state.transitioning &&
        !SwitchCommands.isRunning(state);
    if (!showTime && !stable) return child;
    // Flexible keeps the value inside the height left by the caption, so its
    // FittedBox still shrinks at a large text scale.
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment:
          leftAligned ? CrossAxisAlignment.start : CrossAxisAlignment.end,
      children: [
        Flexible(child: child),
        if (showTime)
          StateTimeCaption(
            time,
            textAlign: leftAligned ? TextAlign.start : TextAlign.end,
          ),
      ],
    );
  }

  Widget _mergeSemanticsIf(bool merge, Widget child) =>
      merge ? MergeSemantics(child: child) : child;

  /// Whether a control for this value exists at all — either it is itself a
  /// control, or it is a measurement with a matching controlling state (the
  /// pairing the device detail page uses to make a reading tappable).
  ///
  /// Deliberately independent of the current value: [loadStates] nulls every
  /// value of an offline device, and the card still has to explain *why* it
  /// can't be controlled.
  bool _hasControls(
    DeviceState state,
    List<DeviceState> allStates,
    bool isGroup,
  ) {
    if (state.isControlling) return true;
    final config =
        functionConfigs[state.functionId] ??
        FunctionConfigDefault(state.functionId);
    final controllingFunctions = config.getAllRelatedControllingFunctions();
    if (controllingFunctions == null || controllingFunctions.isEmpty) {
      return false;
    }
    // A group's criteria share neither service group nor aspects: they pair by
    // device class, and a controlling criterion typically carries no aspect at
    // all, so pairing them like a device's would leave every group value
    // unswitchable.
    if (isGroup) {
      return allStates.any(
        (s) =>
            s.isControlling &&
            controllingFunctions.contains(s.functionId) &&
            !isReadingInput(s),
      );
    }
    // The same pairing the shared action applies to a device's measurement.
    return controllingFunctions.any(
      (f) => state.controlsFor(allStates, f).isNotEmpty,
    );
  }

  /// Whether the control can actually be triggered for the current value.
  bool _isControllable(
    DeviceState state,
    List<DeviceState> allStates,
    bool isGroup,
  ) {
    if (!_hasControls(state, allStates, isGroup)) return false;
    if (state.isControlling) return true;
    final config =
        functionConfigs[state.functionId] ??
        FunctionConfigDefault(state.functionId);
    return config.getRelatedControllingFunction(state.value) != null;
  }

  /// Whether the device can't be reached right now — the same two cases the
  /// device list distinguishes.
  bool _isUnavailable(DeviceInstance device) => deviceUnavailability(device) != null;

  /// Whether the account may send commands to the card's device or group.
  bool _mayControl(DeviceInstance? device, DeviceGroup? group) => device != null
      ? mayControlDevice(device)
      : group != null
          ? mayControlGroup(group)
          : true;

  /// What toggling an on/off tile does, or null when the tile is passive.
  ///
  /// An unknown state never switches: its controlling function would be
  /// guessed, and the config's guess for null is "on".
  VoidCallback? _switchActionFor(
    SensorPin pin,
    DeviceState? state,
    DeviceInstance? device,
    DeviceGroup? group,
  ) {
    if (state == null ||
        state.transitioning ||
        SwitchCommands.isRunning(state) ||
        !_mayControl(device, group)) {
      return null;
    }
    final target = onOffTargetFunction(onOffReadingOf(state.value));
    if (target == null) return null;
    if (device != null) {
      if (_isUnavailable(device)) return null;
      // The pairing toggleDeviceState resolves; without exactly one control
      // the tile stays passive instead of toasting on every tap.
      if (state.controlsFor(device.states, target).length != 1) return null;
      return () => SwitchCommands.run(
        state,
        () => toggleDeviceState(
          connectionStatus: device.connection_state,
          measurement: state,
          states: device.states,
          notifyEntity: device.notifyStateChanged,
          controllingFunction: target,
        ),
      );
    }
    if (group == null || groupUnavailability(group) != null) return null;
    final control = resolveGroupControl(state, group.states, target);
    if (control == null) return null;
    return () => SwitchCommands.run(
      state,
      () => toggleThroughControl(
        measurement: state,
        control: control,
        notifyEntity: group.notifyStateChanged,
      ),
    );
  }

  /// What triggering this value does, or null when there is nothing to trigger.
  ///
  /// Shared by the value button and the card itself, so both stay in step.
  VoidCallback? _actionFor(
    DeviceState? state,
    DeviceInstance? device,
    DeviceGroup? group,
  ) {
    if (state == null || state.transitioning) return null;
    final states = device?.states ?? group?.states;
    if (states == null || !_mayControl(device, group)) return null;
    if (device != null && _isUnavailable(device)) return null;

    // Act on the control itself. A device's measurement is handed over as it is,
    // because the shared action pairs it up the same way the detail page does; a
    // group's measurement has to be resolved here ([groupCardControl]).
    final DeviceState element;
    if (group != null && !state.isControlling) {
      final control = groupCardControl(state, states);
      if (control == null) return null;
      element = control;
    } else {
      if (!_isControllable(state, states, group != null)) return null;
      element = state;
    }
    if (element.transitioning) return null;

    return () => performDeviceStateAction(
      context: context,
      connectionStatus: device?.connection_state,
      element: element,
      states: states,
      isGroup: group != null,
      setState: setState,
      notifyEntity: device?.notifyStateChanged ?? group!.notifyStateChanged,
    );
  }

  // Same slot as the value it stands in for (_buildValueDisplay's Text), so
  // it uses the same figure role - a fixed size here would visibly mismatch
  // the value that replaces it once one arrives.
  Widget get _placeholder => Text('—', style: Theme.of(context).textTheme.headlineMedium);

  /// The setpoint a card of [state] sets with minus and plus: for a reading
  /// with the role Target itself, for one with the role Reading the setpoint of
  /// its device or group ([setpointOfMeasured]). Null when the setpoint has no
  /// numeric control, no value to step from, or the device or group cannot be
  /// reached.
  _CardSetpoint? _setpointOf(
    DeviceState? state,
    DeviceInstance? device,
    DeviceGroup? group,
  ) {
    final states = device?.states ?? group?.states;
    if (state == null || states == null || state.isControlling) return null;
    if (!_mayControl(device, group)) return null;
    if (device != null && _isUnavailable(device)) return null;
    if (group != null && groupUnavailability(group) != null) return null;
    final own = hasTargetRole(state);
    final setpoint = own ? state : setpointOfMeasured(state, states);
    if (setpoint == null) return null;
    final isGroup = group != null;
    final control = isGroup
        ? groupSetpointControl(setpoint, states)
        : controlOfReading(setpoint, states, isGroup: false);
    if (control == null) return null;
    final spec = climateSetpointSpec(control,
        thermostat: device != null ? deviceIsThermostat(device) : groupIsThermostats(group!));
    final start = inlineStartValue(control, states, isGroup: isGroup);
    if (spec == null || start == null) return null;
    // While it is being set the value may be gone; the stepper stays.
    if (start.value is! num && !setpoint.transitioning) return null;
    return _CardSetpoint(setpoint, control, spec, start.value, own: own);
  }

  Widget _buildValue(
    DeviceState? state,
    DeviceInstance? device,
    DeviceGroup? group,
    _CardSetpoint? setpoint,
  ) {
    if (state == null) return _placeholder;
    if (setpoint == null) return _buildReadingValue(state, device, group);
    final states = device?.states ?? group!.states;
    final stepper = InlineControl(
      spec: setpoint.spec,
      value: setpoint.start,
      unit: controlUnit(setpoint.control),
      busy: setpoint.reading.transitioning,
      enabled: setpoint.start is num,
      compact: true,
      label: setpoint.own ? null : 'Target',
      valueStyle: setpoint.own ? Theme.of(context).textTheme.headlineMedium : null,
      onSend: (value) => performDeviceStateAction(
        context: context,
        connectionStatus: device?.connection_state,
        element: setpoint.control,
        states: states,
        isGroup: group != null,
        setState: setState,
        notifyEntity: device?.notifyStateChanged ?? group!.notifyStateChanged,
        value: value,
      ),
    );
    if (setpoint.own) return stepper;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Flexible(child: _buildReadingValue(state, device, group)),
        stepper,
      ],
    );
  }

  Widget _buildReadingValue(
    DeviceState state,
    DeviceInstance? device,
    DeviceGroup? group,
  ) {
    if (state.transitioning) return const DelayedCircularProgressIndicator();
    if (state.readRefused) return const NoPermissionValue();

    // A group has no connection state of its own, so it never shows the
    // unavailability icons — its members' reachability isn't known here.
    final states = device?.states ?? group?.states;
    final role = states == null ? null : binaryRoleOf(state, states, isGroup: group != null);
    if (states == null || !_hasControls(state, states, group != null)) {
      return _buildValueDisplay(state, role) ?? _placeholder;
    }

    // Unreachable device: show why it can't be controlled, using the same icons
    // the device list uses. Checked before the value, which is null for an
    // offline device and would otherwise fall through to the placeholder.
    if (device != null && _isUnavailable(device)) {
      return _buildUnavailableValue(state, device.connection_state, role);
    }

    final display = _buildValueDisplay(state, role);
    if (display == null) return _placeholder;
    final action = _actionFor(state, device, group);
    if (action == null) return display;

    return IconButton(
      splashRadius: 25,
      icon: display,
      onPressed: action,
    );
  }

  /// The device list's unavailability icons, keeping the last reading visible
  /// when there is one.
  Widget _buildUnavailableValue(
    DeviceState state,
    DeviceConnectionStatus? connectionStatus,
    BinaryRole? role,
  ) {
    final offline = connectionStatus == DeviceConnectionStatus.offline;
    final warning = Icon(
      offline ? Icons.error : Icons.lan_outlined,
      color: context.appColors.warnInk,
    );
    if (state.isControlling || state.value == null) return warning;
    final display = _buildValueDisplay(state, role);
    if (display == null) return warning;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        warning,
        const SizedBox(width: 4),
        Flexible(child: display),
      ],
    );
  }

  /// The value itself, or null when there is nothing to show yet.
  Widget? _buildValueDisplay(DeviceState state, BinaryRole? role) {
    // A read-only on/off reading is text: the power icon is for the switch
    // that acts on it, which has its own tile.
    final readOnlyOnOff = !state.isControlling && state.value != null && isOnOffReading(state.functionId);
    // Some functions render as an icon/custom widget rather than a bare
    // number — prefer that, as the detail page does.
    final custom = readOnlyOnOff
        ? null
        : functionConfigs[state.functionId]?.displayValue(
            state.value,
            context,
          );
    if (custom != null) return custom;

    // A control without its own reading has nothing to display but its action.
    if (state.isControlling) return const Icon(Icons.input);

    if (state.value == null) {
      return _loading ? const DelayedCircularProgressIndicator() : null;
    }

    final unit = sensorUnit(state);
    return ValueChange(
      value: state.value,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerRight,
        child: Text(
          readOnlyOnOff ? binaryValueText(role, state.value) : formatValueWithUnit(state.value, unit),
          maxLines: 1,
          style: Theme.of(context).textTheme.headlineMedium,
        ),
      ),
    );
  }
}

/// The setpoint a sensor card steps: [reading] set by [control], starting
/// from [start] in the control's characteristic. [own] when the card is that
/// of the setpoint itself rather than of the measured value.
class _CardSetpoint {
  final DeviceState reading, control;
  final InlineControlSpec spec;
  final dynamic start;
  final bool own;

  const _CardSetpoint(this.reading, this.control, this.spec, this.start, {required this.own});
}

/// Placeholder listenable for cards whose device hasn't loaded yet.
final ChangeNotifier _neverNotifies = ChangeNotifier();

/// A slim progress bar signalling a refresh that keeps the current values on
/// screen.
///
/// Appears only once loading has lasted long enough to be worth showing, so a
/// reload served from the cache doesn't flash it. Occupies its height either
/// way, so nothing below it moves.
class _RefreshingBar extends StatefulWidget {
  const _RefreshingBar();

  @override
  State<_RefreshingBar> createState() => _RefreshingBarState();
}

class _RefreshingBarState extends State<_RefreshingBar> {
  static const _height = 2.0;

  bool _show = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 200), () {
      if (mounted) setState(() => _show = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _show
      ? const LinearProgressIndicator(minHeight: _height)
      : const SizedBox(height: _height);
}
