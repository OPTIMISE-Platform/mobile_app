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

// The two instance-wide choices of the Heizungssteuerung next to the plan: how long a change at the
// thermostat holds (`manual`) and whether the plan heats earlier (`warmup`).

import 'package:flutter/material.dart';
import 'package:mobile_app/models/smart_service.dart';
import 'package:mobile_app/theme.dart';

const heatingManualOptions = [
  ("next", "Until the next switch"),
  ("60", "1 hour"),
  ("120", "2 hours"),
  ("240", "4 hours"),
  ("enforce", "Enforce the plan"),
];

const heatingWarmupOptions = [("show", "Show only"), ("plan", "Heat earlier")];

const heatingLocationHint = "Needs the location of the building.";

/// The values of `manual` and `warmup`; a value is null when the release has no such parameter, and
/// then the control is not shown and the parameter is not sent.
class HeatingBehaviour {
  final String? manual, warmup;

  /// Whether the instance has a location; `warmup` "plan" only takes effect with one.
  final bool hasLocation;

  const HeatingBehaviour({this.manual, this.warmup, this.hasLocation = false});

  /// Reads the values from [instance]; a missing or unknown value is the default of the parameter.
  factory HeatingBehaviour.of(Iterable<String> releaseParameterIds, List<SmartServiceParameter>? instance) {
    String? read(String id, List<(String, String)> options) {
      if (!releaseParameterIds.contains(id)) return null;
      final raw = instance?.where((p) => p.id == id).firstOrNull?.value;
      final text = raw == null ? "" : "$raw".trim();
      return options.any((o) => o.$1 == text) ? text : options.first.$1;
    }

    final location = instance?.where((p) => p.id == "location").firstOrNull?.value;
    return HeatingBehaviour(
        manual: read("manual", heatingManualOptions),
        warmup: read("warmup", heatingWarmupOptions),
        hasLocation: location is String && location.trim().isNotEmpty);
  }

  bool get isEmpty => manual == null && warmup == null;

  HeatingBehaviour copyWith({String? manual, String? warmup}) =>
      HeatingBehaviour(manual: manual ?? this.manual, warmup: warmup ?? this.warmup, hasLocation: hasLocation);

  @override
  bool operator ==(Object other) => other is HeatingBehaviour && other.manual == manual && other.warmup == warmup;

  @override
  int get hashCode => Object.hash(manual, warmup);
}

/// The "Behaviour" section: one row per choice the release has.
class HeatingBehaviourSection extends StatelessWidget {
  final HeatingBehaviour value;
  final ValueChanged<HeatingBehaviour> onChanged;

  const HeatingBehaviourSection({super.key, required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget row(String label, String current, List<(String, String)> options, ValueChanged<String> pick) => Row(children: [
          Expanded(child: Text(label)),
          DropdownButton<String>(
            value: current,
            onChanged: (v) {
              if (v != null) pick(v);
            },
            items: [for (final o in options) DropdownMenuItem(value: o.$1, child: Text(o.$2))],
          ),
        ]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text("Behaviour", style: theme.textTheme.titleSmall),
        if (value.manual != null)
          row("Manual change", value.manual!, heatingManualOptions, (v) => onChanged(value.copyWith(manual: v))),
        if (value.warmup != null) ...[
          row("Warm-up", value.warmup!, heatingWarmupOptions, (v) => onChanged(value.copyWith(warmup: v))),
          if (!value.hasLocation) Text(heatingLocationHint, style: theme.textTheme.bodySmall),
        ],
        const SizedBox(height: Spacing.md),
      ],
    );
  }
}
