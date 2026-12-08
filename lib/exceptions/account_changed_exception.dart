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

import 'package:dio/dio.dart';

/// Why a request was cancelled: the session whose token it would carry is no
/// longer the one in use, or the request would take the token to another
/// platform or into another account's cache. Not a logout; nothing is shown.
class AccountChangedException implements Exception {
  const AccountChangedException([this.reason = "The account in use changed"]);

  final String reason;

  /// The cancellation a request fails with, as a cancelled request does.
  static DioException cancel(RequestOptions options, [String? reason]) =>
      DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
          error: reason == null
              ? const AccountChangedException()
              : AccountChangedException(reason));

  /// Whether [error] is such a cancellation, also wrapped in a DioException.
  static bool isIn(Object? error) =>
      error is AccountChangedException ||
      (error is DioException && error.error is AccountChangedException);

  @override
  String toString() => "AccountChangedException: $reason";
}
