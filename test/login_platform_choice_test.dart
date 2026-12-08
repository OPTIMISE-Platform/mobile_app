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

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/home.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';

import 'golden_helper.dart';

void main() {
  setUpAll(() async {
    await setUpGoldenEnvironment();
    // A fresh installation: no account, so no platform either.
    await Settings.clear();
  });

  tearDown(() async {
    resetAppStateForGolden();
    await Auth().resetForTest();
  });

  /// Calls the button's handler outside the fake zone, where the settings
  /// write it starts can complete.
  Future<void> press(WidgetTester tester, String key) async {
    final card = tester.widget<InkWell>(
        find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(InkWell)));
    await tester.runAsync(() async {
      card.onTap!();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
  }

  testWidgets("without a platform the choice comes first; choosing shows the "
      "form with it, and Change goes back to the choice", (tester) async {
    expect(Settings.getLoginPlatform(), isNull);
    Auth().isInitialized = true;
    Auth().loggedIn = false;
    // The icon decodes only outside the fake zone; see golden_login_test.dart.
    await pumpGolden(tester, const Scaffold(body: SizedBox()), dark: false);
    final warmupContext = tester.element(find.byType(Scaffold));
    await tester.runAsync(() =>
        precacheImage(const AssetImage("assets/icon/icon.png"), warmupContext));
    await pumpGolden(tester, const Home(), dark: false);

    expect(find.text("Choose your platform"), findsOneWidget);
    expect(find.byKey(const ValueKey("platform-optimise")), findsOneWidget);
    expect(find.byKey(const ValueKey("platform-smartador")), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);
    expect(find.text("Sign in with a code"), findsNothing);

    await press(tester, "platform-smartador");

    expect(Settings.getLoginPlatform(), same(PlatformConfig.smartador));
    expect(find.text("Choose your platform"), findsNothing);
    expect(find.byKey(const ValueKey("selected-platform-smartador")), findsOneWidget);
    expect(find.byType(TextFormField), findsNWidgets(2));
    expect(find.text("Sign in with a code"), findsOneWidget);

    await tester.tap(find.text("Change"));
    await tester.pump();

    expect(find.text("Choose your platform"), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);

    await press(tester, "platform-optimise");

    expect(Settings.getLoginPlatform(), same(PlatformConfig.optimise));
    expect(find.byKey(const ValueKey("selected-platform-optimise")), findsOneWidget);
    expect(find.byType(TextFormField), findsNWidgets(2));
  });
}
