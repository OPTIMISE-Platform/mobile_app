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

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:logger/logger.dart';
import 'package:mobile_app/models/device_command.dart';
import 'package:mobile_app/models/function.dart';
import 'package:mobile_app/models/mgw.dart';
import 'package:mobile_app/models/mgw_deployment.dart';
import 'package:mobile_app/models/network.dart';
import 'package:mobile_app/services/mgw/core_manager.dart';
import 'package:mobile_app/services/mgw/endpoint.dart';
import 'package:mobile_app/services/mgw/error.dart';
import 'package:mobile_app/services/settings.dart';

import 'package:mobile_app/models/device_command_response.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/account_permissions.dart';
import 'package:mobile_app/shared/account_epoch.dart';


/// How long device-command waits for the devices of a batch. Both clients
/// wait a second longer, so the endpoint's own timeout answer arrives instead
/// of a client-side 502 for a slow device.
const commandTimeoutSeconds = 10;
const commandUrlPrefix =
    "/commands/batch?timeout=${commandTimeoutSeconds}s&prefer_event_value=";
const batchReceiveTimeout = Duration(seconds: commandTimeoutSeconds + 1);
const LOG_PREFIX = "DEVICE-COMMAND";

/// device-command's status for a command the gateway leaves to the platform.
const leftToPlatformStatus = 513;

/// The message of a command the platform refused (403), which the widgets toast.
const notPermittedMessage = "not permitted for this account";

class DeviceCommandPath {
  late MgwCoreService mgwCoreService;
  late MgwEndpointService mgwEndpointService;
  final _logger = Logger(
    printer: SimplePrinter(),
  );

  DeviceCommandPath(MGW gateway) {
    mgwCoreService = MgwCoreService(gateway);
    mgwEndpointService = MgwEndpointService(gateway);
  }

  static const deviceManagerModuleName =
      "github.com/SENERGY-Platform/mgw-device-command";

  Future<void> _clearCachedEndpoints() =>
      mgwCoreService.dropCachedEndpoints(deviceManagerModuleName);

  Future<List<Endpoint>> getEndpoints() {
    _logger.d("$LOG_PREFIX: Get deployment endpoint");
    return mgwCoreService.cachedEndpointsOfModule(deviceManagerModuleName);
  }

  Future<List<DeviceCommandResponse>> runCommands(
      List<DeviceCommand> commands, bool preferEventValue) async {
    _logger.d("$LOG_PREFIX: Run commands via exposed path");
    var endpoints = await getEndpoints();
    var endpoint = endpoints.first.location;
    var path = endpoint + commandUrlPrefix + preferEventValue.toString();
    final Response<dynamic> resp;
    try {
      resp = await mgwEndpointService.PostToExposedPath(path, commands,
          receiveTimeout: batchReceiveTimeout);
    } catch (e) {
      // No retry here: a command is not idempotent, and the caller already
      // falls back to the cloud. Dropping the cached location makes the next
      // command look it up again in case the module has moved.
      await _clearCachedEndpoints();
      // A receive timeout means the gateway may still run the batch. A control
      // is not idempotent, so it is answered here rather than handed to the
      // platform; a read is, so it goes on like a 513.
      if (e is Failure && e.errorCode == ErrorCode.RECEIVE_TIMEOUT) {
        return [
          for (final command in commands)
            command.function_id.startsWith(controllingFunctionPrefix)
                ? DeviceCommandResponse(
                    502, "gateway took the command but did not answer")
                : DeviceCommandResponse(
                    leftToPlatformStatus, "gateway did not answer")
        ];
      }
      rethrow;
    }
    List<DeviceCommandResponse> commandResponses = [];
    for (final response in resp.data) {
      commandResponses.add(DeviceCommandResponse.fromJson(response));
    }
    return commandResponses;
  }
}

class DeviceCommandCloud {
  static final _logger = Logger(
    printer: SimplePrinter(),
  );

  Future<List<DeviceCommandResponse>> runCommands(
      commands, preferEventValue) async {
    var url = "${Settings.getApiUrl() ?? 'localhost'}/device-command$commandUrlPrefix$preferEventValue";
    _logger.d("$LOG_PREFIX: Run commands via platform at: $url");
    final headers = await Auth().getHeaders();

    final Response<dynamic> resp;
    final dio2H2 = await DioFactory.create(DioConfig.standard);
    resp = await dio2H2.post(url,
        options: Options(headers: headers, receiveTimeout: batchReceiveTimeout),
        data: json.encode(commands));

    List<DeviceCommandResponse> commandResponses = [];
    for (final response in resp.data) {
      commandResponses.add(DeviceCommandResponse.fromJson(response));
    }
    return commandResponses;
  }
}

/// Receives the answers that became final, by command index, as each batch
/// of [DeviceCommandsService.runCommands] returns.
typedef CommandAnswers = void Function(
    Map<int, DeviceCommandResponse> answers);

class DeviceCommandsService {
  static final _logger = Logger(
    printer: SimplePrinter(),
  );

  /// [onAnswers] gets every index exactly once, as soon as its answer is
  /// final: a gateway answer before the platform round, and the 502 for an
  /// unanswered command right before this returns. A handler that throws is
  /// logged and changes nothing that is sent.
  static Future<List<DeviceCommandResponse>> runCommands(
      List<DeviceCommand> commands,
      [bool preferEventValue = true,
      CommandAnswers? onAnswers]) async {
    // Groups hold indices into [commands], so every answer lands at the index
    // of the command it belongs to, even if the same command is listed twice.
    final Map<Network?, List<int>> map = {};
    for (int i = 0; i < commands.length; i++) {
      final e = commands[i];
      if (e.deviceInstance != null || e.device_id != null) {
        _insert(map, e.deviceInstance?.network, i, <int>[]);
      } else if (e.deviceGroup != null || e.group_id != null) {
        _insert(map, e.deviceGroup?.network, i, <int>[]);
      }
    }

    final List<Future> futures = [];
    final List<DeviceCommandResponse?> resp =
        List.generate(commands.length, (index) => null);

    // The first answer for an index is final; a later one is dropped.
    void answer(List<int> indices, List<DeviceCommandResponse> values) {
      final fresh = <int, DeviceCommandResponse>{};
      for (int i = 0; i < indices.length && i < values.length; i++) {
        if (resp[indices[i]] != null) continue;
        resp[indices[i]] = values[i];
        fresh[indices[i]] = values[i];
      }
      _announce(onAnswers, fresh);
    }

    // Indices of gateway commands the platform answers instead.
    final List<int> cloudRetries = [];

    map.entries.forEach((network) {
      final indices = network.value;
      final group = [for (final i in indices) commands[i]];
      // The entry, not its address: two pairings can share an address in
      // different networks, and the batch must carry this one's session.
      final gateway = network.key?.localGateways?.firstOrNull;
      if (gateway == null) {
        // A platform answer is final, 513 included: a command is never sent
        // twice.
        futures.add(_runOnPlatform(group, preferEventValue)
            .then((value) => answer(indices, value)));
        return;
      }
      futures.add(DeviceCommandPath(gateway)
          .runCommands(group, preferEventValue)
          .onError((_, __) {
        cloudRetries.addAll(indices);
        return <DeviceCommandResponse>[];
      }).then((value) {
        final answered = <int>[];
        final answers = <DeviceCommandResponse>[];
        for (int i = 0; i < indices.length && i < value.length; i++) {
          if (value[i].status_code != leftToPlatformStatus) {
            answered.add(indices[i]);
            answers.add(value[i]);
          } else {
            cloudRetries.add(indices[i]);
          }
        }
        answer(answered, answers);
      }));
    });
    final DateTime start = DateTime.now();
    await Future.wait(futures);
    if (cloudRetries.isNotEmpty) {
      final retryRes = await _runOnPlatform(
          [for (final i in cloudRetries) commands[i]], preferEventValue);
      answer(cloudRetries, retryRes);
    }
    _logger.d("runCommands ${DateTime.now().difference(start)}");
    final unanswered = [
      for (int i = 0; i < resp.length; i++)
        if (resp[i] == null) i
    ];
    answer(
        unanswered,
        List.generate(unanswered.length,
            (_) => DeviceCommandResponse(502, "upstream reply null")));
    return resp.map((e) => e!).toList();
  }

  static void _announce(
      CommandAnswers? onAnswers, Map<int, DeviceCommandResponse> answers) {
    if (onAnswers == null || answers.isEmpty) return;
    try {
      onAnswers(answers);
    } catch (e, s) {
      // Thrown inside a batch's future, it would keep the platform round
      // from being sent.
      ErrorReporter.log("Could not take command answers", e, s);
    }
  }

  /// Sends [commands] to the platform in one batch. A failed request answers
  /// 502 for each command rather than being repeated: a command is not
  /// idempotent. A batch the platform refuses (403) answers 403 for each.
  /// Only a batch with a control tells [AccountPermissions] what the account
  /// may do: a read may be refused for a reason of its own.
  static Future<List<DeviceCommandResponse>> _runOnPlatform(
      List<DeviceCommand> commands, bool preferEventValue) async {
    final epoch = AccountEpoch.current;
    final controls = commands.any((c) => c.function_id.startsWith(controllingFunctionPrefix));
    try {
      final answers = await DeviceCommandCloud().runCommands(commands, preferEventValue);
      if (controls) AccountPermissions.instance.noteAllowed(GatedAction.deviceCommand, epoch);
      return answers;
    } on DioException catch (e) {
      _logger.e("Cant run cloud commands :${e.message}");
      if (e.response?.statusCode == 403) {
        if (controls) AccountPermissions.instance.noteRefused(GatedAction.deviceCommand, epoch);
        return List<DeviceCommandResponse>.generate(
            commands.length, (index) => DeviceCommandResponse(403, notPermittedMessage));
      }
      final message = _platformFailureMessage(e);
      return List<DeviceCommandResponse>.generate(
          commands.length, (index) => DeviceCommandResponse(502, message));
    }
  }

  /// A short reason for the widgets' toast: the shared offline message when
  /// the platform could not be reached, else what it answered.
  static String _platformFailureMessage(DioException e) {
    if (ErrorReporter.isOffline(e)) return ErrorReporter.offlineMessage;
    final status = e.response?.statusCode;
    if (status != null) return "platform answered $status";
    return e.message ?? e.type.name;
  }

  /// Fills the responses list and returns whether that succeeded. A failure is
  /// logged and reported to the user.
  static Future<bool> runCommandsSecurely(
      List<DeviceCommand> commands, List<DeviceCommandResponse> responses,
      [bool preferEventValue = true]) async {
    try {
      responses.addAll(
          await DeviceCommandsService.runCommands(commands, preferEventValue));
    } catch (e, s) {
      // One catch: ApiUnavailableException never arrives on its own, it is
      // always wrapped in the DioException the interceptor rejects with, so a
      // clause on it never ran. ErrorReporter recognises the wrapped one and
      // names the missing connection instead of this message.
      ErrorReporter.report("Couldn't run command", e, s);
      return false;
    }
    return true;
  }

  static void _insert(Map<dynamic, List<dynamic>> m, dynamic key, dynamic value,
      List<dynamic> ifNotExisting) {
    if (!m.containsKey(key)) {
      m[key] = ifNotExisting;
    }
    m[key]!.add(value);
  }

  static bool isAvailable() {
    final uri = "${Settings.getApiUrl() ?? 'localhost'}/device-command";
    return ApiAvailableService().isAvailable(uri);
  }
}
