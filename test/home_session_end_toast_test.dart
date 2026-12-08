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
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/home.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:provider/provider.dart';

import 'golden_helper.dart';

/// An [Auth] that only tells the session ends the test sends; it is not
/// initialized, so Home shows its spinner.
class _FakeAuth extends ChangeNotifier implements Auth {
  final ends = StreamController<SessionEnd>.broadcast();

  @override
  Stream<SessionEnd> get sessionEnds => ends.stream;

  @override
  bool isInitialized = false;

  @override
  bool loggedIn = false;

  @override
  bool presumed = false;

  @override
  bool fallingBack = false;

  @override
  bool loggingIn = false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

AccountInfo _account(String key, PlatformConfig platform, String? username) =>
    AccountInfo(
        key: key,
        platform: platform,
        username: username,
        active: false,
        signedIn: false,
        lastUsed: 0);

void main() {
  late List<String> toasts;
  late _FakeAuth auth;

  setUpAll(setUpGoldenEnvironment);

  setUp(() {
    toasts = [];
    auth = _FakeAuth();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('PonnamKarthik/fluttertoast'), (call) async {
      if (call.method == "showToast") {
        toasts.add((call.arguments as Map)["msg"] as String);
      }
      return true;
    });
  });

  tearDown(() => auth.ends.close());

  Future<void> pumpHome(WidgetTester tester) async {
    await tester.pumpWidget(ChangeNotifierProvider<Auth>.value(
        value: auth, child: const MaterialApp(home: Home())));
  }

  testWidgets("a session Keycloak ended is toasted, with the account now in "
      "use or without", (tester) async {
    await pumpHome(tester);

    auth.ends.add(SessionEnd(
        ended: _account("smartador:c", PlatformConfig.smartador, "carla"),
        inUse: _account("a", PlatformConfig.optimise, "anna")));
    await tester.pump();
    auth.ends.add(SessionEnd(
        ended: _account("smartador:c", PlatformConfig.smartador, null),
        inUse: null));
    await tester.pump();

    expect(toasts, [
      "carla (smartador) was signed out, now using anna",
      "smartador:c (smartador) was signed out",
    ]);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets("the subscription ends with Home", (tester) async {
    await pumpHome(tester);
    expect(auth.ends.hasListener, isTrue);

    await tester.pumpWidget(const SizedBox());
    expect(auth.ends.hasListener, isFalse);
    await tester.pump(const Duration(milliseconds: 300)); // spinner delay
  });
}
