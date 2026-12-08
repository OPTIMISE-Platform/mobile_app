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

import 'package:isar_community/isar.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/models/attribute.dart';
import 'package:mobile_app/models/device_state.dart';
import 'package:mobile_app/models/device_type.dart';

import 'package:mobile_app/exceptions/argument_exception.dart';
import 'package:mobile_app/native_pipe.dart';
import 'package:mobile_app/shared/entity_notifier.dart';
import 'package:mobile_app/shared/isar.dart';
import 'package:mobile_app/models/device_command.dart';
import 'package:mobile_app/models/network.dart';

part 'device_instance.g.dart';

enum DeviceConnectionStatus {
  online,
  offline,
  @JsonValue('')
  unknown,
}

const attributeNickname = "$sharedOrigin/nickname";

/// Marks a device inactive; such devices are hidden from device lists by
/// default (DeviceSearchFilter.showInactive, see filter_menu_builder.dart).
const attributeInactive = "inactive";

@JsonSerializable()
@collection
class DeviceInstance {
  @Index(type: IndexType.hash)
  String id, local_id;
  String name, device_type_id, owner_id;

  @Index(caseSensitive: false)
  String? display_name;
  List<Attribute>? attributes;
  bool shared;

  @JsonKey(includeFromJson: false, includeToJson: false)
  Id isarId = -1;

  @JsonKey(includeFromJson: false, includeToJson: false)
  @ignore
  final List<DeviceState> states = [];

  // Per-device change signal: bound widgets (DeviceListItem, FavorizeButton,
  // DetailPage) listen to this so a state/connection/favorite change rebuilds
  // only that device's widgets, not every AppState consumer.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @ignore
  final EntityNotifier stateNotifier = EntityNotifier();

  void notifyStateChanged() => stateNotifier.notifyChanged();

  // Computed on demand from AppState so the constructor stays free of any
  // AppState access. That keeps DeviceInstance.fromJson pure and therefore
  // safe to run in a background isolate (see DevicesService.getDevices).
  @JsonKey(includeToJson: false)
  @ignore
  Network? get network => AppState().networkForLocalId(local_id);

  @enumerated
  DeviceConnectionStatus connection_state;

  DeviceInstance(
      this.id, this.local_id, this.name, this.attributes, this.device_type_id, this.shared, this.owner_id, this.display_name, this.connection_state) {
    isarId = fastHash(id);
  }

  factory DeviceInstance.fromJson(Map<String, dynamic> json) => _$DeviceInstanceFromJson(json);

  Map<String, dynamic> toJson() => _$DeviceInstanceToJson(this);

  prepareStates(DeviceType deviceType) {
    if (states.isNotEmpty) {
      // only once
      return;
    }
    if (deviceType.id != device_type_id) {
      throw ArgumentException("device type has wrong id");
    }
    states.addAll(StateHelper.getStates(deviceType, this));
  }

  List<CommandCallback> getStateFillFunctions([List<String>? limitToFunctionIds]) {
    final List<CommandCallback> result = [];
    for (var i = 0; i < states.length; i++) {
      if (limitToFunctionIds != null && !limitToFunctionIds.contains(states[i].functionId)) {
        continue;
      }
      if (states[i].isControlling) {
        continue;
      }
      states[i].transitioning = true;
      states[i].lastMessageTime = null;
      void fill(dynamic value) {
        states[i].value = value;
        states[i].transitioning = false;
        NativePipe.handleDeviceStateUpdate(states[i]);
      }
      result.add(CommandCallback(
          states[i].toCommand(),
          (value) => fill(value is List && value.length == 1 ? value[0] : value),
          onTime: (time) => states[i].lastMessageTime = time,
          state: states[i],
          storedCallback: fill));
    }
    return result;
  }

  // Mirror of the per-account favorite list (Settings.getFavoriteDeviceIds),
  // kept on the row only so the Isar query can filter on an index. The list is
  // the source of truth - this row is cache and may be dropped.
  @JsonKey(includeFromJson: false, includeToJson: false)
  @Index()
  bool favorite = false;

  @ignore
  String get displayName => display_name ?? name;

  /// Whether the `inactive` attribute is present and set to "true" (matched
  /// case-insensitively and trimmed); any other value or a missing attribute
  /// means active.
  @ignore
  bool get isInactive {
    final i = attributes?.indexWhere((element) => element.key == attributeInactive);
    if (i != null && i != -1) {
      return attributes![i].value.trim().toLowerCase() == 'true';
    }
    return false;
  }

  setNickname(String val) {
    final i = attributes?.indexWhere((element) => element.key == attributeNickname);
    if (i != null && i != -1) {
      attributes![i].value = val;
    } else {
      attributes ??= [];
      attributes = attributes!.toList(); // ensure growable
      attributes!.add(Attribute.New(attributeNickname, val, sharedOrigin));
    }
    display_name = val;
  }
}

class CommandCallback {
  DeviceCommand command;
  Function(dynamic value) callback;

  /// Called after [callback] with the time of the stored value the answer
  /// came from, null when it carries none.
  void Function(DateTime? time)? onTime;

  /// The reading [callback] fills, if any.
  DeviceState? state;

  /// Takes a value read from the stored last values in place of [callback].
  /// It keeps a list of one a list, where [callback] unwraps a device-command
  /// answer.
  Function(dynamic value)? storedCallback;

  CommandCallback(this.command, this.callback, {this.onTime, this.state, this.storedCallback});
}
