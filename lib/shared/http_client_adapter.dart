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

import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:mobile_app/shared/token_guard.dart';

class AppHttpClientAdapter implements HttpClientAdapter {
  /// Set only by golden/unit tests. Checked on every fetch, not cached at
  /// construction, because DioFactory memoizes Dio instances (and
  /// DevicesService/SmSeProcessToggle cache their own) for the app's whole
  /// lifetime, so a test setting this after those instances exist still has
  /// to reach them.
  @visibleForTesting
  static HttpClientAdapter? testOverride;

  late final HttpClientAdapter _adapter;

  AppHttpClientAdapter() {
    _adapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.maxConnectionsPerHost = 8;
        client.idleTimeout = const Duration(seconds: 30);
        client.connectionTimeout = const Duration(seconds: 10);
        client.autoUncompress = true;
        return client;
      },
    );
  }

  /// dio's own client settings (3 s idle timeout, no per-host limit), for the
  /// hand-built Dio instances that only need the test seam.
  AppHttpClientAdapter.plain() {
    _adapter = IOHttpClientAdapter();
  }

  @override
  void close({bool force = false}) {
    _adapter.close(force: force);
  }

  /// Every Dio request passes here, also those of the hand-built clients and
  /// those a test answers, so [TokenGuard] is checked here.
  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future? cancelFuture) {
    final refusal = TokenGuard.refusal(options);
    if (refusal != null) return Future.error(refusal);
    return (testOverride ?? _adapter).fetch(options, requestStream, cancelFuture);
  }
}