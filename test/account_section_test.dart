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
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/widgets/login/login_form.dart';
import 'package:mobile_app/widgets/settings/sections/account_section.dart';
import 'package:mobile_app/widgets/shared/page_spinner.dart';
import 'package:mobile_app/widgets/shared/sectioned_list_view.dart';

import 'golden_helper.dart';

AccountInfo _account(String key, PlatformConfig platform,
        {String? username,
        bool active = false,
        bool signedIn = true,
        int lastUsed = 0}) =>
    AccountInfo(
        key: key,
        platform: platform,
        username: username,
        active: active,
        signedIn: signedIn,
        lastUsed: lastUsed);

/// The first route, from which a button opens the account section on a route
/// of its own, as the settings page is opened.
class _Harness extends StatelessWidget {
  const _Harness(this.controller);

  final AccountController controller;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => ListenableBuilder(
                listenable: controller,
                builder: (context, _) => Scaffold(
                  appBar: AppBar(title: const Text("Settings page")),
                  body: SectionedListView(sections: [
                    accountSection(context, AppState(), controller)
                        .toListSection()
                  ]),
                ),
              ),
            )),
            child: const Text("Open settings"),
          ),
        ),
      );
}

/// A test whose last step toasts must pump 3 s at the end: the fluttertoast
/// plugin leaves a 2 s timer pending.
void accountTest(String description, Future<void> Function(WidgetTester) body) =>
    testWidgets(description, (tester) async {
      await body(tester);
      await tester.pump(const Duration(seconds: 3));
    });

void main() {
  late List<AccountInfo> accounts;
  late List<String> toasts;
  late int accountReads;
  late AccountController controller;
  var canAdd = true;
  Future<AccountSwitch> Function(String key) switchTo =
      (_) async => AccountSwitch.switched;
  Future<String?> Function() logoutActive = () async => null;

  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  setUp(() {
    accounts = [
      _account("a", PlatformConfig.optimise,
          username: "anna", active: true, lastUsed: 3),
      _account("b", PlatformConfig.smartador, username: "ben", lastUsed: 2),
      _account("c", PlatformConfig.smartador,
          username: "carla", signedIn: false, lastUsed: 1),
    ];
    toasts = [];
    accountReads = 0;
    canAdd = true;
    switchTo = (_) async => AccountSwitch.switched;
    logoutActive = () async => null;
    controller = AccountController(
      accounts: () {
        accountReads++;
        return accounts;
      },
      canAdd: () => canAdd,
      switchTo: (key) => switchTo(key),
      logoutActive: () => logoutActive(),
    );
    Auth().loggedIn = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('PonnamKarthik/fluttertoast'), (call) async {
      if (call.method == "showToast") {
        toasts.add((call.arguments as Map)["msg"] as String);
      }
      return true;
    });
  });

  tearDown(() {
    Auth().loggedIn = false;
    controller.dispose();
  });

  Future<void> openSettings(WidgetTester tester) async {
    await pumpGolden(tester, _Harness(controller), dark: false);
    await tester.tap(find.text("Open settings"));
    await tester.pumpAndSettle();
    expect(find.text("Settings page"), findsOneWidget);
  }

  Finder row(String key) => find.byKey(ValueKey("account-$key"));

  bool onSettingsPage() => find.text("Settings page").evaluate().isNotEmpty;

  accountTest("a switch pops to the first route", (tester) async {
    accounts.add(_account("d", PlatformConfig.optimise, username: "dora"));
    await openSettings(tester);
    final answer = Completer<AccountSwitch>();
    switchTo = (key) {
      expect(key, "b");
      return answer.future;
    };

    await tester.tap(row("b"));
    await tester.pump();

    expect(controller.busy, isTrue);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    // Locked: a second tap switches nothing, and neither does Add account.
    var calls = 0;
    switchTo = (_) {
      calls++;
      return answer.future;
    };
    await tester.tap(row("d"));
    await tester.tap(row("c"));
    await tester.tap(find.byKey(const ValueKey("add-account")));
    await tester.tap(find.byKey(const ValueKey("logout")));
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, 0);
    expect(find.text("Add account"), findsOneWidget, reason: "no page opened");
    expect(find.byType(PageSpinner), findsNothing);

    answer.complete(AccountSwitch.switched);
    await tester.pumpAndSettle();

    expect(onSettingsPage(), isFalse);
    expect(find.text("Open settings"), findsOneWidget);
    expect(controller.busy, isFalse);
    expect(toasts, isEmpty);
  });

  accountTest("an unreachable platform keeps the account and says so",
      (tester) async {
    await openSettings(tester);
    switchTo = (_) async => AccountSwitch.unreachable;

    await tester.tap(row("b"));
    await tester.pumpAndSettle();

    expect(toasts, ["smartador could not be reached, still using anna"]);
    expect(onSettingsPage(), isTrue);
    expect(controller.busy, isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  accountTest("an unreadable account asks to unlock the device",
      (tester) async {
    await openSettings(tester);
    switchTo = (_) async => AccountSwitch.unreadable;

    await tester.tap(row("b"));
    await tester.pumpAndSettle();

    expect(toasts, ["Unlock the device and try again"]);
    expect(controller.busy, isFalse);
  });

  accountTest("an unknown account rebuilds the list and ends the lock",
      (tester) async {
    await openSettings(tester);
    switchTo = (_) async => AccountSwitch.unknown;
    final before = accountReads;

    await tester.tap(row("b"));
    await tester.pumpAndSettle();

    expect(accountReads, greaterThan(before));
    expect(toasts, isEmpty);
    expect(controller.busy, isFalse);
  });

  accountTest("a session that ended in the meantime opens the sign-in with "
      "platform and user", (tester) async {
    await openSettings(tester);
    switchTo = (_) async => AccountSwitch.signedOut;

    await tester.tap(row("b"));
    await tester.pumpAndSettle();

    expect(toasts, ["ben is signed out"]);
    expect(find.byKey(const ValueKey("selected-platform-smartador")), findsOneWidget);
    expect(find.text("ben"), findsOneWidget,
        reason: "the user field is filled in");
    expect(controller.busy, isFalse);
  });

  accountTest("a signed-out account opens the sign-in without a switch",
      (tester) async {
    await openSettings(tester);
    var calls = 0;
    switchTo = (_) async {
      calls++;
      return AccountSwitch.switched;
    };

    expect(find.widgetWithText(TextButton, "Sign in"), findsOneWidget);
    await tester.tap(row("c"));
    await tester.pumpAndSettle();

    expect(calls, 0);
    expect(find.byKey(const ValueKey("selected-platform-smartador")), findsOneWidget);
    expect(find.text("carla"), findsOneWidget);
  });

  accountTest("a switch that throws toasts and leaves no spinner",
      (tester) async {
    await openSettings(tester);
    switchTo = (_) async => throw StateError("boom");

    await tester.tap(row("b"));
    await tester.pumpAndSettle();

    expect(toasts, ["Could not switch the account"]);
    expect(controller.busy, isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    // The rows respond again.
    switchTo = (_) async => AccountSwitch.switched;
    await tester.tap(row("b"));
    await tester.pumpAndSettle();
    expect(onSettingsPage(), isFalse);
  });

  accountTest("an answer after the page is gone changes nothing and throws "
      "nothing", (tester) async {
    final answer = Completer<AccountSwitch>();
    final page = AccountController(
        accounts: () => accounts,
        canAdd: () => true,
        switchTo: (_) => answer.future,
        logoutActive: () async => null);
    await pumpGolden(tester, _Harness(page), dark: false);
    await tester.tap(find.text("Open settings"));
    await tester.pumpAndSettle();

    await tester.tap(row("b"));
    await tester.pump();
    expect(page.busy, isTrue);
    await tester.pumpWidget(const SizedBox());
    page.dispose();
    answer.complete(AccountSwitch.unreachable);
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(page.busy, isFalse);
  });

  accountTest("Add account is disabled at five accounts", (tester) async {
    canAdd = false;
    await openSettings(tester);

    expect(find.text("At most 5 accounts"), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey("add-account")));
    await tester.pumpAndSettle();
    expect(onSettingsPage(), isTrue, reason: "no page opened");

    canAdd = true;
    controller.notifyListeners();
    await tester.pump();
    expect(find.text("At most 5 accounts"), findsNothing);
    await tester.tap(find.byKey(const ValueKey("add-account")));
    await tester.pumpAndSettle();
    expect(find.text("Choose your platform"), findsOneWidget);
  });

  accountTest("a logout that falls back names both accounts and returns",
      (tester) async {
    await openSettings(tester);
    final answer = Completer<String?>();
    logoutActive = () => answer.future;

    await tester.tap(find.byKey(const ValueKey("logout")));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(PageSpinner), findsOneWidget);

    answer.complete("b");
    await tester.pumpAndSettle();

    expect(toasts, ["Signed out of anna, now using ben"]);
    expect(find.text("Open settings"), findsOneWidget);
    expect(find.byType(PageSpinner), findsNothing);
    expect(controller.busy, isFalse);
  });

  accountTest("a logout with no account left returns without a toast",
      (tester) async {
    await openSettings(tester);
    logoutActive = () async => null;

    await tester.tap(find.byKey(const ValueKey("logout")));
    await tester.pumpAndSettle();

    expect(toasts, isEmpty);
    expect(find.text("Open settings"), findsOneWidget);
    expect(controller.busy, isFalse);
  });

  accountTest("a logout that throws removes the spinner and keeps the page",
      (tester) async {
    await openSettings(tester);
    logoutActive = () async => throw StateError("boom");

    await tester.tap(find.byKey(const ValueKey("logout")));
    await tester.pumpAndSettle();

    expect(toasts, ["Can't logout"]);
    expect(find.byType(PageSpinner), findsNothing);
    expect(onSettingsPage(), isTrue);
    expect(controller.busy, isFalse);
  });

  accountTest("the page opened for a signed-out account is the add form",
      (tester) async {
    await openSettings(tester);
    await tester.tap(row("c"));
    await tester.pumpAndSettle();

    expect(find.byType(LoginForm), findsOneWidget);
    expect(find.text("Add account"), findsOneWidget,
        reason: "the app bar of the page");
  });

  accountTest("logout stays when no account is marked active", (tester) async {
    // An installation from before the registry is signed in without one.
    accounts = [for (final a in accounts) _account(a.key, a.platform,
        username: a.username, signedIn: a.signedIn, lastUsed: a.lastUsed)];
    await openSettings(tester);

    expect(find.byKey(const ValueKey("logout")), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey("logout")));
    await tester.pumpAndSettle();
    expect(find.text("Open settings"), findsOneWidget);
  });
}
