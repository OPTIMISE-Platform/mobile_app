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

@Tags(['golden'])
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/widgets/login/add_account_page.dart';
import 'package:mobile_app/widgets/settings/sections/account_section.dart';
import 'package:mobile_app/widgets/shared/app_bar.dart';
import 'package:mobile_app/widgets/shared/sectioned_list_view.dart';

import 'golden_helper.dart';

void main() {
  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  tearDown(() {
    resetAppStateForGolden();
  });

  Widget accountPage({required bool canAdd}) {
    const appBar = MyAppBar("Settings");
    final section = accountRows(
      accounts: const [
        AccountInfo(
            key: "a",
            platform: PlatformConfig.optimise,
            username: "anna",
            active: true,
            signedIn: true,
            lastUsed: 3),
        AccountInfo(
            key: "smartador:b",
            platform: PlatformConfig.smartador,
            username: "ben",
            active: false,
            signedIn: true,
            lastUsed: 2),
        AccountInfo(
            key: "smartador:c",
            platform: PlatformConfig.smartador,
            username: "carla",
            active: false,
            signedIn: false,
            lastUsed: 1),
      ],
      canAdd: canAdd,
      busy: false,
      onSelect: (_) {},
      onAdd: () {},
      onLogout: () {},
    );
    return Builder(
      builder: (context) => Scaffold(
        appBar: appBar.getAppBar(context),
        body: SectionedListView(sections: [section.toListSection()]),
      ),
    );
  }

  for (final dark in [false, true]) {
    final suffix = dark ? "dark" : "light";

    testWidgets("account section ($suffix)", (tester) async {
      await pumpGolden(tester, accountPage(canAdd: true), dark: dark);
      await expectLater(find.byType(MaterialApp),
          matchesGoldenFile("goldens/account_section_$suffix.png"));
    });

    testWidgets("account section at the limit ($suffix)", (tester) async {
      await pumpGolden(tester, accountPage(canAdd: false), dark: dark);
      await expectLater(find.byType(MaterialApp),
          matchesGoldenFile("goldens/account_section_limit_$suffix.png"));
    });

    testWidgets("add account page ($suffix)", (tester) async {
      // Signing in again to an account whose session ended.
      await pumpGolden(
          tester,
          const AddAccountPage(
              platform: PlatformConfig.smartador, username: "carla"),
          dark: dark);
      await expectLater(find.byType(MaterialApp),
          matchesGoldenFile("goldens/add_account_$suffix.png"));
    });
  }
}
