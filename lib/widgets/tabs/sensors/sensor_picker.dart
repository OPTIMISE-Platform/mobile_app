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

import 'package:flutter/material.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/config/functions/function_config.dart';
import 'package:mobile_app/models/device_group.dart';
import 'package:mobile_app/models/device_instance.dart';
import 'package:mobile_app/models/device_search_filter.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/sensor_pin.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/services/devices.dart';
import 'package:mobile_app/shared/device_controls.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/shared/unavailability.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/delay_circular_progress_indicator.dart';
import 'package:mobile_app/widgets/shared/grouped_list_tile.dart';
import 'package:mobile_app/widgets/shared/paged_device_list.dart';
import 'package:mobile_app/widgets/shared/sectioned_list_view.dart';
import 'package:mobile_app/widgets/tabs/sensors/sensor_display.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/control_cards.dart';
import 'package:mobile_app/widgets/tabs/shared/detail_page/detail_labels.dart';
import 'package:mobile_app/widgets/tabs/sensors/switch_tile.dart';

/// Lets the user pick devices or device groups and check off as many of their
/// values as wanted.
///
/// The selection is kept while browsing from device to device, so composing a
/// tab takes one trip through the picker instead of one per value. Returns the
/// checked values as [SensorPin]s, or null if cancelled.
///
/// [existing] are the values already on the page; they show up checked and
/// can't be picked again.
Future<List<SensorPin>?> pickSensors(
  BuildContext context, {
  Iterable<SensorPin> existing = const [],
}) => Navigator.push<List<SensorPin>>(
  context,
  MaterialPageRoute(
    builder: (_) => _TargetPicker(existing: existing.toSet()),
  ),
);

/// The values checked so far, shared by the target list and the value lists so
/// the selection survives navigating between devices and groups.
class _Selection extends ChangeNotifier {
  /// Values already on the page — checked, but not part of the result.
  final Set<SensorPin> _existing;

  /// Insertion-ordered, so values arrive on the page in the order they were
  /// checked.
  final Set<SensorPin> _picked = {};

  _Selection(this._existing);

  int get count => _picked.length;

  List<SensorPin> get picked => _picked.toList();

  bool isPicked(SensorPin pin) => _picked.contains(pin);

  /// Whether [state] is already on the page, making it unpickable. [states]
  /// are all states of its device or group: a pin written before aspect lists
  /// is only recognised by resolving it among them.
  bool isExisting(DeviceState state, List<DeviceState> states) =>
      _existing.contains(SensorPin.of(state)) ||
      _existing.any(
        (pin) => pin.aspectIds == null && identical(pin.findIn(states), state),
      );

  void toggle(SensorPin pin) {
    if (!_picked.remove(pin)) _picked.add(pin);
    notifyListeners();
  }

  int countForDevice(String deviceId) =>
      _picked.where((p) => p.deviceId == deviceId).length;

  int countForGroup(String groupId) =>
      _picked.where((p) => p.groupId == groupId).length;
}

/// Device list (searchable, paged) and group list to choose from.
class _TargetPicker extends StatefulWidget {
  final Set<SensorPin> existing;

  const _TargetPicker({required this.existing});

  @override
  State<_TargetPicker> createState() => _TargetPickerState();
}

class _TargetPickerState extends State<_TargetPicker> implements PageSource {
  static const _pageSize = 50;

  final _searchController = TextEditingController();
  Timer? _debounce;

  late final _Selection _selection = _Selection(widget.existing);

  bool _showGroups = false;

  final List<DeviceInstance> _devices = [];
  // Raw devices fetched so far, before hiding inactive ones - the next
  // request's offset, since _devices.length would duplicate already-shown rows.
  int _rawFetched = 0;
  String _query = '';
  bool _initialLoadDone = false;
  // Whether a page of the current generation is in flight.
  bool _loadingPage = false;
  // Bumped by every [_reload]; a page that started under an older value is
  // dropped, so the newest query wins over one still in flight.
  int _generation = 0;
  bool _allLoaded = false;
  String? _error;
  // Advanced when a page of the current generation ends, landed or failed,
  // and by every [_reload].
  int _pageLoads = 0;

  @override
  bool get hasMore => !_allLoaded;

  // A failed page ends the list until the next search.
  @override
  bool get ended => _allLoaded || _error != null;

  @override
  Object get pageToken => _pageLoads;

  @override
  void loadNextPage() => unawaited(_loadNextPage());

  @override
  void initState() {
    super.initState();
    // Keeps the per-target counts and the Done button in step with what was
    // checked on the value pages.
    _selection.addListener(_onSelectionChanged);
    _reload();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _selection.removeListener(_onSelectionChanged);
    _selection.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onSelectionChanged() {
    if (mounted) setState(() {});
  }

  void _onQueryChanged(String query) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      _query = query;
      _reload();
    });
  }

  Future<void> _reload() async {
    _generation++;
    _loadingPage = false;
    _pageLoads++;
    setState(() {
      _devices.clear();
      _rawFetched = 0;
      _initialLoadDone = false;
      _allLoaded = false;
      _error = null;
    });
    await _loadNextPage();
  }

  /// Loads the next page of devices.
  ///
  /// The list is paged rather than capped: a single 50-device request left
  /// everything beyond it unreachable by scrolling, even though searching found
  /// it.
  Future<void> _loadNextPage() async {
    if (_loadingPage || _allLoaded) return;
    final generation = _generation;
    _loadingPage = true;
    try {
      await AppState().ensureInitialized();
      final result = await DevicesService.getDevices(
        _pageSize,
        _rawFetched,
        DeviceSearchFilter(_query),
        _devices.isEmpty ? null : _devices.last,
      );
      // Raw page size, before hiding inactive devices below: an all-inactive
      // page must not read as "no more devices" and stop paginating early.
      final allLoaded = result.devices.length < _pageSize;
      final visibleDevices =
          result.devices.where((d) => !d.isInactive).toList(growable: false);
      await AppState()
          .ensureDeviceTypes(result.devices.map((d) => d.device_type_id));
      if (!mounted || generation != _generation) return;
      setState(() {
        _devices.addAll(visibleDevices);
        _rawFetched += result.devices.length;
        _allLoaded = allLoaded;
        _initialLoadDone = true;
      });
    } catch (e, s) {
      if (!mounted || generation != _generation) return;
      const message = 'Could not load devices';
      // With rows on screen the list just ends, so the toast is the only
      // sign; without rows the page shows the message itself.
      if (_devices.isEmpty) {
        ErrorReporter.log(message, e, s);
      } else {
        ErrorReporter.report(message, e, s);
      }
      setState(() {
        _error = message;
        _initialLoadDone = true;
      });
    } finally {
      if (generation == _generation) {
        _loadingPage = false;
        _pageLoads++;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Going back would throw the selection away, which is a lot to lose after
      // checking off a dozen values.
      canPop: _selection.count == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmDiscard();
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Choose Device or Group'),
          actions: [
            _buildDoneAction(
              context,
              _selection,
              () => Navigator.pop(context, _selection.picked),
            ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: Spacing.inset,
              child: SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Devices')),
                  ButtonSegment(value: true, label: Text('Groups')),
                ],
                selected: {_showGroups},
                onSelectionChanged: (s) =>
                    setState(() => _showGroups = s.first),
              ),
            ),
            if (!_showGroups)
              Padding(
                padding: Spacing.inset,
                child: TextFormField(
                  controller: _searchController,
                  decoration: const InputDecoration(hintText: 'Search devices'),
                  onChanged: _onQueryChanged,
                ),
              ),
            Expanded(child: _showGroups ? _buildGroups() : _buildDevices()),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDiscard() async {
    final discard = await showAdaptiveDialog<bool>(
      context: context,
      builder: (_) => AlertDialog.adaptive(
        title: const Text('Discard selection'),
        content: Text('Discard the ${_selection.count} value(s) you selected?'),
        actions: [
          TextButton(
            child: const Text('Keep choosing'),
            onPressed: () => Navigator.pop(context, false),
          ),
          TextButton(
            child: const Text('Discard'),
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    );
    if (discard == true && mounted) Navigator.pop(context);
  }

  Widget _buildDevices() {
    if (_error != null && _devices.isEmpty) {
      return Center(child: Text(_error!));
    }
    if (!_initialLoadDone) {
      return const Center(child: DelayedCircularProgressIndicator());
    }
    // With no rows yet while pages of only hidden devices are skipped, the
    // empty list's next-page row keeps paging.
    return PagedDeviceList(
      source: this,
      scrollbar: true,
      emptyText: 'No devices found',
      sections: [
        ListSection<DeviceInstance>(
          id: "devices",
          items: _devices,
          keyOf: (device) => device.id,
          itemBuilder: (_, device, position) {
            final picked = _selection.countForDevice(device.id);
            return GroupedListTile(
              position: position,
              hairlineInset: GroupedListTile.insetNoLeading,
              child: ListTile(
                title: Text(device.displayName),
                subtitle: picked == 0 ? null : Text('$picked selected'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _openValuePicker(_DeviceTarget(device)),
              ),
            );
          },
        ),
      ],
      // The "loading more" indicator sits outside the surface, so the last
      // real device still closes it with round corners while more load.
      trailing: [
        if (!ended)
          const Padding(
            padding: EdgeInsets.all(16),
            child: Center(child: DelayedCircularProgressIndicator()),
          ),
      ],
    );
  }

  Widget _buildGroups() {
    final groups = AppState().deviceGroups;
    if (groups.isEmpty) {
      return const Center(child: Text('No device groups'));
    }
    return Scrollbar(
      child: SectionedListView(
        sections: [
          ListSection<DeviceGroup>(
            id: "groups",
            items: groups,
            keyOf: (group) => group.id,
            itemBuilder: (_, group, position) {
              final picked = _selection.countForGroup(group.id);
              return GroupedListTile(
                position: position,
                hairlineInset: GroupedListTile.insetIconLeading,
                child: ListTile(
                  leading: const Icon(Icons.devices_other),
                  title: Text(group.name),
                  subtitle: picked == 0 ? null : Text('$picked selected'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _openValuePicker(_GroupTarget(group)),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  /// Opens one target's values. Coming back keeps whatever was checked there;
  /// only its Done button ends the whole picker.
  Future<void> _openValuePicker(_PickTarget target) async {
    final done = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => _ValuePicker(target, _selection),
      ),
    );
    if (done == true && mounted) Navigator.pop(context, _selection.picked);
  }
}

/// Confirms the selection, showing how much has piled up so far.
///
/// A plain text action was lost in the app bar, so this is a filled pill in a
/// colour the bar doesn't use — the way out of the picker has to be obvious
/// while the user is busy ticking values off.
Widget _buildDoneAction(
  BuildContext context,
  _Selection selection,
  VoidCallback onDone,
) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
    child: FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: context.appColors.app,
        foregroundColor: Colors.black,
        disabledBackgroundColor: dark ? Colors.white24 : Colors.black12,
        disabledForegroundColor: dark ? Colors.white54 : Colors.black45,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
      ),
      onPressed: selection.count == 0 ? null : onDone,
      child: Text(selection.count == 0 ? 'Done' : 'Done (${selection.count})'),
    ),
  );
}

/// What a [_ValuePicker] lists values for — a device or a device group. Both
/// expose prepared [DeviceState]s, but build them differently.
abstract class _PickTarget {
  String get title;

  List<DeviceState> prepareStates();

  /// The prepared states offered for picking.
  List<DeviceState> shownStates(List<DeviceState> prepared);

  /// Only a device can disambiguate a value by service group.
  DeviceInstance? get device;

  /// Whether the account may send commands to it; else no control is offered.
  bool get mayControl;
}

class _DeviceTarget implements _PickTarget {
  final DeviceInstance _device;

  _DeviceTarget(this._device);

  @override
  String get title => _device.displayName;

  @override
  DeviceInstance? get device => _device;

  @override
  List<DeviceState> prepareStates() {
    final deviceType = AppState().deviceTypes[_device.device_type_id];
    if (deviceType != null) _device.prepareStates(deviceType);
    return _device.states;
  }

  @override
  List<DeviceState> shownStates(List<DeviceState> prepared) => prepared;

  @override
  bool get mayControl => mayControlDevice(_device);
}

class _GroupTarget implements _PickTarget {
  final DeviceGroup _group;

  _GroupTarget(this._group);

  @override
  String get title => _group.name;

  @override
  DeviceInstance? get device => null;

  @override
  List<DeviceState> prepareStates() {
    _group.prepareStates();
    return _group.states;
  }

  @override
  List<DeviceState> shownStates(List<DeviceState> prepared) => _group.shownStates;

  @override
  bool get mayControl => mayControlGroup(_group);
}

/// Lists the values of one device or group, each one checkable.
///
/// Tapping a value only ticks it off — the page stays open so the rest of the
/// device's values can be picked in the same visit. Pops `true` when the user
/// is done choosing altogether, and nothing when they just go back to the
/// target list.
class _ValuePicker extends StatefulWidget {
  final _PickTarget target;
  final _Selection selection;

  const _ValuePicker(this.target, this.selection);

  @override
  State<_ValuePicker> createState() => _ValuePickerState();
}

class _ValuePickerState extends State<_ValuePicker> {
  late final List<DeviceState> _all = widget.target.prepareStates();

  late final List<DeviceState> _shown = widget.target.shownStates(_all);

  late final bool _isGroup = widget.target.device == null;

  /// The controls a listed value reading's card sets, as the card resolves
  /// them: they get no row of their own. On/off controls keep theirs, as the
  /// switch tile pairs them by itself.
  late final Set<DeviceState> _setOnCard = {
    for (final r in _shown)
      if (!r.isControlling && !isOnOffReading(r.functionId))
        _isGroup ? groupCardControl(r, _all) : controlOfReading(r, _all, isGroup: false),
  }.whereType<DeviceState>().toSet();

  /// Readable measurements first, then controls (switches and other inputs),
  /// then the inputs that feed a measured value to the device.
  late final List<DeviceState> _sorted = _shown.where((s) => !_setOnCard.contains(s)).toList()
    ..sort((a, b) {
      final byKind = _rank(a).compareTo(_rank(b));
      if (byKind != 0) return byKind;
      return _label(a).title.compareTo(_label(b).title);
    });

  /// [_sorted] without the controls while the account may not send them, set
  /// at each build: the permission may be answered after the picker opened.
  List<DeviceState> _selectable = const [];

  static int _rank(DeviceState state) => !state.isControlling
      ? 0
      : isReadingInput(state)
      ? 2
      : 1;

  // Each label scans all shown states, so it is computed once per state.
  final _labels = <DeviceState, ({String title, String subtitle})>{};

  ({String title, String subtitle}) _label(DeviceState state) => _labels.putIfAbsent(
      state,
      () => sensorLabel(state, _shown, widget.target.device,
          states: _all, isGroup: _isGroup));

  /// The label of a row. A control's subtitle tells it from a row of the same
  /// title, and is left out when there is none; an input with the role
  /// Reading says what it does instead.
  ({String title, String subtitle}) _rowLabel(DeviceState state) {
    final label = _label(state);
    if (!state.isControlling) return label;
    if (isReadingInput(state)) {
      return (
        title: label.title,
        subtitle: [readingInputSubtitle, label.subtitle].where((p) => p.isNotEmpty).join(', '),
      );
    }
    final namesake = _selectable.any(
      (s) => !identical(s, state) && _label(s).title == label.title,
    );
    if (!namesake) return (title: label.title, subtitle: '');
    return (
      title: label.title,
      subtitle: label.subtitle.isNotEmpty ? label.subtitle : aspectsLabel(state),
    );
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: AccountPermissions.instance, builder: (context, _) => _buildPage(context));

  Widget _buildPage(BuildContext context) {
    final selectable = _selectable =
        widget.target.mayControl ? _sorted : _sorted.where((s) => !s.isControlling).toList(growable: false);
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.target.title),
        actions: [
          _buildDoneAction(
            context,
            widget.selection,
            () => Navigator.pop(context, true),
          ),
        ],
      ),
      body: selectable.isEmpty
          ? const Center(child: Text('No values available'))
          : Scrollbar(
              child: SectionedListView(
                sections: [
                  ListSection<DeviceState>(
                    id: "values",
                    items: selectable,
                    keyOf: _valueKey,
                    itemBuilder: (_, state, position) => GroupedListTile(
                      position: position,
                      hairlineInset: GroupedListTile.insetIconLeading,
                      child: _buildTile(state),
                    ),
                  ),
                ],
              ),
            ),
    );
  }

  /// What prepareStates already keeps unique per state of one device or
  /// group, the same row identity the detail page uses.
  static String _valueKey(DeviceState state) => [
        state.functionId,
        state.serviceGroupKey,
        state.aspectKey,
        state.deviceClassId,
        state.isControlling,
      ].join("|");

  Widget _buildTile(DeviceState state) {
    final pin = SensorPin.of(state);
    final existing = widget.selection.isExisting(state, _all);
    final picked = existing || widget.selection.isPicked(pin);

    final label = _rowLabel(state);
    var subtitle = label.subtitle;
    if (existing) {
      subtitle = subtitle.isEmpty
          ? 'Already added'
          : '$subtitle · Already added';
    }
    final unit = sensorUnit(state);

    return ListTile(
      leading: state.isControlling
          ? const Icon(Icons.input)
          // The page shows an on/off reading as a switch, not a value with a
          // history.
          : isSwitchableOnOff(state, _all, isGroup: _isGroup)
          ? const Icon(Icons.toggle_on_outlined)
          : const Icon(Icons.show_chart),
      title: Text(label.title),
      subtitle: subtitle.isEmpty ? null : Text(subtitle),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (unit.isNotEmpty) ...[Text(unit), const SizedBox(width: 8)],
          Icon(
            picked ? Icons.check_box : Icons.check_box_outline_blank,
            // A value already on the page stays ticked but greyed out, so it
            // reads as "there already" rather than "just picked".
            color: existing
                ? Theme.of(context).disabledColor
                : (picked ? context.appColors.appInk : null),
          ),
        ],
      ),
      enabled: !existing,
      onTap: () => setState(() => widget.selection.toggle(pin)),
    );
  }
}
