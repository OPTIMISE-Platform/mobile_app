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

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:logger/logger.dart';
import 'package:mobile_app/models/content_variable.dart';
import 'package:mobile_app/services/smart_service.dart';
import 'package:mobile_app/widgets/shared/app_bar.dart';
import 'package:mobile_app/widgets/shared/multi_select_field.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_editor.dart' show heatingRestartNote;
import 'package:mobile_app/widgets/tabs/smart-services/heating_schedule_model.dart';
import 'package:mobile_app/widgets/tabs/smart-services/heating_zone_editor.dart';

import 'package:mobile_app/models/smart_service.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/delay_circular_progress_indicator.dart';
import 'package:mobile_app/widgets/shared/expandable_text.dart';
import 'package:mobile_app/widgets/shared/toast.dart';
import 'package:mobile_app/shared/error_reporter.dart';

class SmartServicesReleaseLaunch extends StatefulWidget {
  final SmartServiceRelease release;
  final SmartServiceInstance? instance;
  final List<SmartServiceExtendedParameter>? parameters;

  const SmartServicesReleaseLaunch(this.release, {this.instance, this.parameters, super.key});

  @override
  State<StatefulWidget> createState() => _SmartServicesReleaseLaunchState();
}

class _SmartServicesReleaseLaunchState extends State<SmartServicesReleaseLaunch> {
  List<SmartServiceExtendedParameter>? parameters;

  static final _format = DateFormat.yMd().add_jms();
  static final _logger = Logger(
    printer: SimplePrinter(),
  );
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  List<SmartServiceParameterOption> _filterOptions(SmartServiceExtendedParameter p) {
    return (p.options ?? []).where((o) {
      if (o.needs_same_entity_id_in_parameter == null) return true;
      final param = parameters!.firstWhere((p) => p.id == o.needs_same_entity_id_in_parameter);
      final optionIndex = param.options!.indexWhere((paramOption) => paramOption.value == param.value);
      if (optionIndex == -1) return false;
      return param.options![optionIndex].entity_id == o.entity_id;
    }).toList();
  }

  /// The option's kind, which the backend uses to tell apart equally labelled options.
  static String? _group(SmartServiceParameterOption o) => o.kind.isEmpty ? null : o.kind;

  /// The `setback` parameter as the form holds it now, which zones without their own use.
  dynamic _globalSetback() {
    final value = parameters!.where((o) => o.id == "setback").firstOrNull?.value;
    return value is num || (value is String && value.trim().isNotEmpty) ? value : 17;
  }

  /// The zone editor in place of the text field; the thermostats are those the form holds right now. A stored plan it cannot
  /// read is shown with its raw text and left untouched.
  Widget _heatingEditor(SmartServiceExtendedParameter p) {
    // Only a new launch falls back to the default; an existing instance's
    // empty or non-string value is shown as it is.
    final stored = p.value;
    final raw = stored is String && stored.isNotEmpty ? stored : (widget.instance == null ? p.default_value?.toString() : null);
    final HeatingPlan plan;
    try {
      plan = HeatingPlan.parse(raw ?? "", _globalSetback());
    } on HeatingScheduleException catch (e) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(p.label),
        Text("The stored plan cannot be read: $e", style: TextStyle(color: Theme.of(context).colorScheme.error)),
        SelectableText(raw ?? stored?.toString() ?? ""),
      ]);
    }
    List<HeatingThermostat> thermostats;
    try {
      thermostats = parseHeatingThermostats(parameters!.where((o) => o.id == "thermostats").firstOrNull?.value);
    } on HeatingScheduleException {
      thermostats = const [];
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(p.label),
      if (widget.instance != null) Text(heatingRestartNote, style: Theme.of(context).textTheme.bodySmall),
      HeatingZoneEditor(
        key: ValueKey("heating-${p.id}"),
        initial: plan,
        thermostats: thermostats,
        showSetback: false,
        onChanged: (changed) {
          if (changed != null) p.value = changed.serialise();
          setState(() {});
        },
      ),
    ]);
  }

  Widget _getEditWidget(int i, {int? sub}) {
    final p = parameters![i];
    final dynamic subValue = sub != null ? (p.value as List)[sub] : null;

    if (widget.release.name == heatingReleaseName && p.id == "schedule") return _heatingEditor(p);

    if (p.characteristic_id != null && p.characteristic != null) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(p.label), p.characteristic!.build(context, setState)]);
    }

    if (p.multiple && p.options != null) {
      final options = _filterOptions(p);
      final List values = p.value ?? [];
      return ConstrainedBox(
          // minHeight, not tight: the field must be able to grow when the user
          // scales up the system font, otherwise its text is clipped.
          constraints: const BoxConstraints(minHeight: 48),
          child: MultiSelectField(
            key: ValueKey(i.toString()),
            options: options.map((e) => MultiSelectOption(e.label, group: _group(e))).toList(growable: false),
            selected: [for (var j = 0; j < options.length; j++) if (values.contains(options[j].value)) j],
            emptyLabel: p.label,
            onChanged: (x) {
              setState(() {
                // Values of options hidden by _filterOptions stay selected, as before.
                final hidden = values.where((v) => !options.any((o) => o.value == v));
                p.value = [...hidden, ...x.map((j) => options[j].value)];
              });
            },
          ));
    } else if (p.options != null) {
      final options = _filterOptions(p);
      final List<DropdownMenuItem> items = [];
      for (final MapEntry(key: group, value: indices)
          in groupOptionIndices(options.map((e) => MultiSelectOption(e.label, group: _group(e))).toList()).entries) {
        if (group != null) {
          // A null value never matches a selection, so the header cannot be selected or shown as selected.
          items.add(DropdownMenuItem(enabled: false, child: Text(group, style: Theme.of(context).textTheme.titleSmall)));
        }
        items.addAll(indices.map((j) => DropdownMenuItem(
              value: options[j].value,
              child: Text(options[j].label),
            )));
      }
      return DropdownButtonFormField<dynamic>(
        key: ValueKey(i.toString()),
        items: items,
        initialValue: p.value,
        onChanged: (value) => setState(() => p.value = value),
        hint: Text(p.label),
        isExpanded: true,
        validator: (value) {
          if (value == null && !p.optional) return "Missing value";
          return null;
        },
      );
    }

    switch (p.type) {
      case ContentVariable.integer:
        return TextFormField(
          key: ValueKey(i.toString() + sub.toString()),
          decoration: InputDecoration(hintText: p.label),
          initialValue: sub != null
              ? (subValue ?? 0).toString()
              : p.value != null && p.value is! List
                  ? p.value.toString()
                  : p.default_value != null
                      ? p.default_value.toString()
                      : "",
          keyboardType: const TextInputType.numberWithOptions(signed: true, decimal: true),
          autovalidateMode: AutovalidateMode.always,
          validator: (value) {
            if (value == null) {
              if (!p.optional) {
                return "Missing value";
              }
              return null;
            }
            if (value.contains(".") || value.contains(",")) {
              return "No decimal numbers";
            }
            try {
              int.parse(value);
            } catch (e) {
              return "Invalid number";
            }
            return null;
          },
          onChanged: (value) {
            final old = p.value;
            try {
              p.value = int.parse(value);
            } catch (e) {
              _logger.d("error parsing user input");
            }
            if (old == null) setState(() {});
          },
        );
      case ContentVariable.float:
        return TextFormField(
          key: ValueKey(i.toString() + sub.toString()),
          decoration: InputDecoration(hintText: p.label),
          initialValue: sub != null
              ? (subValue ?? 0.0).toString()
              : p.value != null && p.value is! List
                  ? p.value.toString()
                  : p.default_value != null
                      ? p.default_value.toString()
                      : "",
          keyboardType: const TextInputType.numberWithOptions(signed: true, decimal: true),
          autovalidateMode: AutovalidateMode.always,
          validator: (value) {
            if (value == null) {
              if (!p.optional) {
                return "Missing value";
              }
              return null;
            }
            try {
              double.parse(value);
            } catch (e) {
              return "No decimal value";
            }
            return null;
          },
          onChanged: (value) {
            final old = p.value;
            try {
              p.value = double.parse(value);
            } catch (e) {
              _logger.d("error parsing user input");
            }
            if (old == null) setState(() {});
          },
        );
      case ContentVariable.string:
        return TextFormField(
          key: ValueKey(i.toString() + sub.toString()),
          decoration: InputDecoration(hintText: p.label),
          initialValue: (sub == null ? null : subValue ?? "") ?? (p.value != null && p.value is! List ? p.value : null) ?? p.default_value ?? "",
          onChanged: (newValue) {
            final old = p.value;
            if (sub != null) {
              (p.value as List)[sub] = newValue;
            } else {
              p.value = newValue = newValue;
            }
            if (old == null || (old is String && old.isEmpty) || newValue.isEmpty) setState(() {});
          },
          validator: p.optional ? null : (value) => value == null || value.isEmpty ? "Missing value" : null,
        );
      case ContentVariable.boolean:
        return Row(children: [
          Container(padding: const EdgeInsets.only(right: Spacing.md), child: Text(p.label)),
          Switch.adaptive(
            key: ValueKey(i.toString() + sub.toString()),
            onChanged: (bool newValue) {
              setState(() {
                final old = p.value;
                if (sub != null) {
                  (p.value as List)[sub] = newValue;
                } else {
                  p.value = newValue = newValue;
                }
                if (old == null) setState(() {});
              });
            },
            value: (sub == null ? null : subValue ?? false) ?? (p.value != null && p.value is! List ? p.value : null) ?? p.default_value ?? false,
          )
        ]);
    }

    return const Text("not implemented");
  }

  @override
  void dispose() {
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (widget.parameters == null) {
        try {
          parameters =
          await SmartServiceService.getReleaseParameters(widget.release.id);
        } catch (e, s) {
          ErrorReporter.log("Could not load release parameters", e, s);
          if (mounted) Navigator.pop(context);
          Toast.showToastNoContext("Could not load smart service release");
        }
      } else {
        parameters = widget.parameters;
      }
      setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> configs = [
      ListTile(
        // header
        leading: Container(
          height: MediaQuery.textScalerOf(context).scale(48),
          width: MediaQuery.textScalerOf(context).scale(48),
          decoration: BoxDecoration(color: const Color(0xFF6c6c6c), borderRadius: BorderRadius.circular(50)),
          child: Padding(
            padding: EdgeInsets.all(MediaQuery.textScalerOf(context).scale(8)),
            child: const Icon(Icons.auto_fix_high, color: Colors.white),
          ),
        ),
        title: Text(widget.release.name),
        subtitle: ExpandableText("${widget.release.description}\n\nReleased: ${_format.format(widget.release.createdAt())}", 3),
      )
    ];
    for (int i = 0; i < (parameters?.length ?? 0); i++) {
      final p = parameters![i];
      configs.addAll([
        const SizedBox(height: 5),
        const Divider(thickness: 5),
        const SizedBox(height: 5),
        ListTile(
            title: p.multiple && p.options == null ? Text(p.label) : _getEditWidget(i),
            subtitle: ExpandableText(p.description, 2),
            trailing: p.multiple && p.options == null
                ? IconButton(
                    icon: const Icon(Icons.add),
                    onPressed: () {
                      setState(() {
                        if (p.value is List) {
                          (p.value as List).add(null);
                        } else {
                          p.value = <dynamic>[null];
                        }
                      });
                    },
                  )
                : null)
      ]);
      if (p.multiple && p.options == null && p.value is List) {
        for (int j = 0; j < (p.value as List).length; j++) {
          configs.add(ListTile(
            dense: true,
            title: _getEditWidget(i, sub: j),
            trailing: IconButton(
              icon: const Icon(Icons.delete),
              onPressed: () {
                setState(() {
                  (p.value as List).removeAt(j);
                });
              },
            ),
          ));
        }
      }
    }
    configs.add(const SizedBox(height: 100)); // prevent FAB overlap
    final appBar = MyAppBar("${widget.instance != null ? "Edit" : "Launch"} Release");
    final valid = _formKey.currentState?.validate() ?? false;
    if (_formKey.currentState == null) {
      // redraw until able to validate form
      WidgetsBinding.instance.addPostFrameCallback((_) => setState(() {}));
    }
    return Scaffold(
        floatingActionButton: _formKey.currentState == null ? null : FloatingActionButton.extended(
          onPressed: !valid
              ? null
              : () async {
                  if (widget.instance == null) {
                    final nameDescription = await showAdaptiveDialog(
                        context: context,
                        builder: (_) {
                          final result = {"name": widget.release.name, "description": widget.release.description};
                          return AlertDialog.adaptive(
                            title: const Text("Set Name and Description"),
                            content: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                TextFormField(
                                  decoration: const InputDecoration(hintText: "Name"),
                                  initialValue: widget.release.name,
                                  onChanged: (newValue) => result["name"] = newValue,
                                ),
                                TextFormField(
                                  decoration: const InputDecoration(hintText: "Description"),
                                  maxLines: 8,
                                  minLines: 8,
                                  initialValue: widget.release.description,
                                  onChanged: (newValue) => result["description"] = newValue,
                                ),
                              ],
                            ),
                            actions: <Widget>[
                              TextButton(child: const Text('Cancel'), onPressed: () => Navigator.pop(context)),
                              TextButton(child: const Text('OK'), onPressed: () => Navigator.pop(context, result)),
                            ],
                          );
                        });
                    if (nameDescription == null) return;

                    try {
                      await SmartServiceService.createInstance(widget.release.id, parameters!.map((e) => e.toSmartServiceParameter()).toList(),
                        nameDescription["name"], nameDescription["description"]);
                    } catch (e, s) {
                      ErrorReporter.log(
                          "Could not create a smart service instance", e, s);
                      Toast.showToastNoContext("Could not start smart service");
                    }
                    if (!context.mounted) return;
                    Navigator.pop(context);
                  } else {
                    try {
                      await SmartServiceService.updateInstanceParameters(
                          widget.instance!.id,
                          parameters!.map((e) => e.toSmartServiceParameter())
                              .toList(),
                          releaseId: widget.release.id);
                    } catch (e, s) {
                      ErrorReporter.log(
                          "Could not update a smart service instance", e, s);
                      Toast.showToastNoContext("Could not update smart service");
                    }
                  }
                  if (!mounted) return;
                  Navigator.pop(this.context);
                },
          backgroundColor: valid ? context.appColors.app : Colors.grey,
          label: Text(widget.instance != null ? "Save" : "Launch"),
          icon: Icon(widget.instance != null ? Icons.save : Icons.play_arrow),
        ),
        body: Scaffold(
            appBar: appBar.getAppBar(context, MyAppBar.getDefaultActions(context)),
            body: Scrollbar(
                child: parameters == null
                    ? const Center(child: DelayedCircularProgressIndicator())
                    : Form(key: _formKey, child: ListView.builder(itemCount: configs.length, itemBuilder: (_, i) => configs[i])))));
  }
}

