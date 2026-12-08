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

import 'package:dio/dio.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/shared/dio_status.dart';
import 'package:logger/logger.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/exceptions/unexpected_status_code_exception.dart';
import 'package:mobile_app/shared/dio_factory.dart';
import 'package:mobile_app/services/api_available.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/account_permissions.dart';

class FcmTokenService {
  static final _logger = Logger(
    printer: SimplePrinter(),
  );

  static String get baseUrl => '${Settings.getApiUrl() ?? 'localhost'}/notifications-v2/fcm-tokens';

  /// Stands in for [url] wherever the address is logged or reported: the real
  /// one carries the token in its path, and the diagnostics dump is shareable.
  static String get _loggableUrl => '$baseUrl/<token>';

  static registerFcmToken(String token) async {
    final url = '$baseUrl/$token';

    var uri = Uri.parse(url);
    if (url.startsWith("https://")) {
      uri = uri.replace(scheme: "https");
    }
    final headers = await Auth().getHeaders();
    final Response resp;
    try {
      // Uncached: this used to run on a POST-caching dio to throttle repeat
      // registrations, but the cached entry outlived a deregistration, so
      // registering again after a logout was answered from the cache and never
      // reached the backend — push notifications stayed dead until the entry
      // aged out. The endpoint carries the token in its path and upserts.
      final dio = await DioFactory.create(DioConfig.standard);
      resp = await dio.post(url, options: Options(headers: headers));
    } on DioException catch (e) {
      checkReadStatus(e, _loggableUrl);
      rethrow;
    }

    if (resp.statusCode == 304) {
      _logger.d("Not updating FCM token: Recently updated");
    }
  }

  /// Skipped when the platform is known to refuse it for the account in use.
  static deregisterFcmToken(String token) async {
    if (!AccountPermissions.instance.allows(GatedAction.fcmDeregistration)) {
      _logger.d("FCM token not deregistered: not permitted for this account");
      return;
    }
    final url = '$baseUrl/$token';

    final headers = await Auth().getHeaders();
    final dio = await DioFactory.create(DioConfig.standard);
    final resp = await dio.delete(url, options: Options(headers: headers));
    if (resp.statusCode == null || (resp.statusCode! > 204 && resp.statusCode != 404)) {
      // dont have to delete what cant be found
      throw UnexpectedStatusCodeException(resp.statusCode, _loggableUrl);
    }
  }

  /// Deregisters [token] on the API of [platform] with [headers], for a
  /// session other than the one in use. Unknown there counts as done.
  static Future<void> deregisterFcmTokenOn(String token,
      {required PlatformConfig platform,
      required Map<String, String> headers,
      CancelToken? cancelToken}) async {
    final api = Settings.getApiUrl(platform);
    if (api == null) return;
    final dio = await DioFactory.create(DioConfig.standard);
    await dio.delete('$api/notifications-v2/fcm-tokens/$token',
        options: Options(
            headers: headers,
            validateStatus: (status) =>
                status != null && (status < 300 || status == 404)),
        cancelToken: cancelToken);
  }

  /// A failure of these requests, without the address, which holds the token.
  static String describe(Object e) => e is DioException
      ? "${e.type.name} ${e.response?.statusCode ?? ''}".trim()
      : "${e.runtimeType}";

  static bool isAvailable() => ApiAvailableService().isAvailable(baseUrl);

}
