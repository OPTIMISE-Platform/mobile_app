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
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/home.dart';
import 'package:mobile_app/widgets/tabs/dashboard/smart_service_widgets/base.dart';

import 'golden_helper.dart';

/// A widget whose data request fails with [error].
class _Failing extends SmartServiceModuleWidget {
  _Failing(this.error);

  final Object error;

  @override
  double get height => 1;

  @override
  double get width => 1;

  @override
  setPreview(bool enabled) {}

  @override
  Future<void> configure(dynamic data) async {}

  @override
  Widget buildInternal(BuildContext context, bool parentFlexible) =>
      const SizedBox();

  @override
  Future<void> refreshInternal() async => throw error;
}

void main() {
  late List<String> toasts;

  setUpAll(setUpGoldenEnvironment);

  setUp(() {
    toasts = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('PonnamKarthik/fluttertoast'), (call) async {
      if (call.method == "showToast") {
        toasts.add((call.arguments as Map)["msg"] as String);
      }
      return true;
    });
  });

  // A switch cancels the request, and the guard refuses a token for another
  // host or account with the same cancellation.
  final cancellations = {
    "a switch": AccountChangedException.cancel(RequestOptions(path: "/x")),
    "a refused token": AccountChangedException.cancel(RequestOptions(path: "/x"),
        "The token belongs to another platform than this host"),
  };

  group("a widget whose data request was cancelled by", () {
    for (final MapEntry(key: cause, value: error) in cancellations.entries) {
      test("$cause shows nothing", () async {
        await _Failing(error).refresh();
        expect(toasts, isEmpty);
      });
    }

    test("and one that failed otherwise shows that", () async {
      await _Failing(StateError("boom")).refresh();
      expect(toasts, ["Could not load widget data"]);
    });
  });

  group("the cache refresh after a login cancelled by", () {
    for (final MapEntry(key: cause, value: error) in cancellations.entries) {
      test("$cause shows nothing", () async {
        Home.cacheRefreshFailed(error);
        await pumpEventQueue();
        expect(toasts, isEmpty);
      });
    }

    test("and one that failed otherwise shows that", () async {
      Home.cacheRefreshFailed(StateError("boom"));
      await pumpEventQueue();
      expect(toasts, ["Could not refresh cache"]);
    });
  });
}
