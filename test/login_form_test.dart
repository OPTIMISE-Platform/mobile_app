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
import 'package:mobile_app/exceptions/auth_exception.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/login/add_account_page.dart';
import 'package:mobile_app/widgets/login/login_form.dart';
import 'package:provider/provider.dart';

import 'golden_helper.dart';

/// An [Auth] that records the calls of the sign-in form and answers them as
/// the test says.
class _FakeAuth extends ChangeNotifier implements Auth {
  @override
  bool loggingIn = false;

  final logins = <(String, String, PlatformConfig?)>[];
  final codeLogins = <PlatformConfig?>[];
  final selected = <PlatformConfig>[];
  var cancelled = 0;

  @override
  List<AccountInfo> accounts = const [];

  @override
  bool codeSessionStarting = false;

  Future<void> Function() onLogin = () async {};
  Future<bool> Function() onCodeLogin = () async => true;

  @override
  Future<void> login(String user, String pw, {PlatformConfig? platform}) {
    logins.add((user, pw, platform));
    return onLogin();
  }

  @override
  Future<bool> loginWithCode(void Function(DeviceCode code) onCode,
      {PlatformConfig? platform}) {
    codeLogins.add(platform);
    return onCodeLogin();
  }

  @override
  Future<void> selectPlatform(PlatformConfig platform) async =>
      selected.add(platform);

  @override
  void cancelCodeLogin() => cancelled++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Mounts [first] under [auth], as the app does.
Future<void> _pump(WidgetTester tester, _FakeAuth auth, Widget first) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = goldenSurfaceSize;
  addTearDown(() {
    tester.view.resetDevicePixelRatio();
    tester.view.resetPhysicalSize();
  });
  await tester.pumpWidget(MultiProvider(
    providers: [
      ChangeNotifierProvider.value(value: AppState()),
      ChangeNotifierProvider<Auth>.value(value: auth),
    ],
    child: MaterialApp(theme: MyTheme.materialTheme, home: first),
  ));
  await tester.pump(const Duration(milliseconds: 300));
}

/// A first route with a button that opens the add-account page on top.
class _First extends StatelessWidget {
  const _First({this.platform, this.username});

  final PlatformConfig? platform;
  final String? username;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.of(context).push(
                AddAccountPage.route(platform: platform, username: username)),
            child: const Text("First route"),
          ),
        ),
      );
}

void main() {
  late _FakeAuth auth;
  late List<String> toasts;
  late int afterLogins;
  final afterLogin = LoginForm.afterLogin;

  setUpAll(() async {
    await setUpGoldenEnvironment();
  });

  setUp(() {
    auth = _FakeAuth();
    toasts = [];
    afterLogins = 0;
    LoginForm.afterLogin = () async => afterLogins++;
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
    LoginForm.afterLogin = afterLogin;
  });

  /// A test whose last step toasts must pump 3 s at the end: the fluttertoast
  /// plugin leaves a 2 s timer pending.
  void formTest(String description, Future<void> Function(WidgetTester) body) =>
      testWidgets(description, (tester) async {
        await body(tester);
        await tester.pump(const Duration(seconds: 3));
      });

  Future<void> openAddPage(WidgetTester tester,
      {PlatformConfig? platform, String? username}) async {
    await _pump(tester, auth, _First(platform: platform, username: username));
    await tester.tap(find.text("First route"));
    await tester.pumpAndSettle();
    expect(find.text("Add account"), findsOneWidget);
  }

  Future<void> fillAndLogin(WidgetTester tester,
      {String user = "ben", String pw = "secret"}) async {
    final fields = find.byType(TextFormField);
    if (user.isNotEmpty) await tester.enterText(fields.at(0), user);
    await tester.enterText(fields.at(1), pw);
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, "Sign in"));
    await tester.pump();
  }

  formTest("adding: the chosen platform goes to login, the stored choice is "
      "never touched, and the first route returns", (tester) async {
    await openAddPage(tester);
    expect(find.text("Choose your platform"), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey("platform-smartador")));
    await tester.pump();
    expect(find.byKey(const ValueKey("selected-platform-smartador")), findsOneWidget);
    expect(find.text("Change"), findsOneWidget, reason: "nothing preset");

    await fillAndLogin(tester);
    await tester.pumpAndSettle();

    expect(auth.logins, hasLength(1));
    expect(auth.logins.single.$1, "ben");
    expect(auth.logins.single.$2, "secret");
    expect(auth.logins.single.$3, same(PlatformConfig.smartador));
    expect(auth.selected, isEmpty);
    expect(afterLogins, 1, reason: "the follow-up of a sign-in ran");
    expect(find.text("First route"), findsOneWidget);
    expect(find.text("Add account"), findsNothing);
  });

  formTest("adding: Change goes back to the choice, still without a stored "
      "platform", (tester) async {
    await openAddPage(tester);
    await tester.tap(find.byKey(const ValueKey("platform-optimise")));
    await tester.pump();
    await tester.tap(find.text("Change"));
    await tester.pump();
    expect(find.text("Choose your platform"), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey("platform-smartador")));
    await tester.pump();

    expect(find.byKey(const ValueKey("selected-platform-smartador")), findsOneWidget);
    expect(auth.selected, isEmpty);
  });

  formTest("adding: a preset platform and user are filled in and the platform "
      "cannot change", (tester) async {
    await openAddPage(tester,
        platform: PlatformConfig.smartador, username: "carla");

    expect(find.byKey(const ValueKey("selected-platform-smartador")), findsOneWidget);
    expect(find.text("Change"), findsNothing);
    expect(find.text("carla"), findsOneWidget);

    await fillAndLogin(tester, user: "");
    await tester.pumpAndSettle();

    expect(auth.logins.single.$1, "carla");
    expect(auth.logins.single.$3, same(PlatformConfig.smartador));
  });

  formTest("adding: the sign-in with a code uses the chosen platform and "
      "runs the follow-up", (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);

    await tester.tap(find.text("Sign in with a code"));
    await tester.pumpAndSettle();

    expect(auth.codeLogins, [PlatformConfig.smartador]);
    expect(auth.selected, isEmpty);
    expect(afterLogins, 1);
    expect(find.text("First route"), findsOneWidget);
  });

  formTest("adding: the page shows progress while signing in and keeps what "
      "was typed when it fails", (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);
    final answer = Completer<void>();
    auth.onLogin = () => answer.future;

    await fillAndLogin(tester);
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);

    answer.completeError(AuthException(Auth.tooManyAccounts));
    await tester.pumpAndSettle();

    expect(toasts, [Auth.tooManyAccounts]);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text("Add account"), findsOneWidget, reason: "stays");
    expect(find.text("ben"), findsOneWidget);
    expect(afterLogins, 0);
  });

  formTest("adding: wrong credentials and being offline are toasted",
      (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);
    auth.onLogin = () async => throw AuthException(Auth.invalidCredentials);
    await fillAndLogin(tester);
    await tester.pumpAndSettle();
    expect(toasts, [Auth.invalidCredentials]);

    auth.onLogin = () async => throw AuthException("Can't login, are you online?");
    await tester.tap(find.widgetWithText(FilledButton, "Sign in"));
    await tester.pumpAndSettle();
    expect(toasts.last, "Can't login, are you online?");
  });

  formTest("adding: leaving the page ends a running sign-in with a code",
      (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);
    final never = Completer<bool>();
    auth.onCodeLogin = () => never.future;

    await tester.tap(find.text("Sign in with a code"));
    await tester.pump();
    expect(find.text("Cancel"), findsOneWidget);

    // Back first closes the code view, a second back leaves the page.
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(auth.cancelled, 1);
    expect(find.text("Cancel"), findsNothing);
    expect(find.text("Add account"), findsOneWidget);

    await tester.tap(find.text("Sign in with a code"));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    expect(auth.cancelled, 2, reason: "disposing the page cancels it too");
  });

  formTest("first sign-in: the choice is stored through selectPlatform and "
      "login takes the stored platform", (tester) async {
    await tester.runAsync(
        () => Settings.setLoginPlatform(PlatformConfig.optimise));
    await _pump(tester, auth, const Scaffold(body: LoginForm()));

    expect(find.byKey(const ValueKey("selected-platform-optimise")), findsOneWidget);
    await tester.tap(find.text("Change"));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey("platform-smartador")));
    await tester.pump();
    expect(auth.selected, [PlatformConfig.smartador]);

    // The settings still say OPTIMISE here: the fake stores nothing.
    await fillAndLogin(tester);
    await tester.pumpAndSettle();

    expect(auth.logins.single.$3, isNull);
    expect(afterLogins, 1);
  });

  formTest("adding: a refresh of the account in use does not hide the code "
      "view behind a spinner", (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);
    final answer = Completer<bool>();
    auth.onCodeLogin = () => answer.future;

    await tester.tap(find.text("Sign in with a code"));
    await tester.pump();
    auth.loggingIn = true; // the auth service's flag also covers refreshes
    auth.notifyListeners();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text("Cancel"), findsOneWidget);
    expect(find.text("Sign in on another device"), findsOneWidget);
    answer.complete(false);
    await tester.pumpAndSettle();
  });

  formTest("adding: after a code sign-in the form stays locked until the "
      "follow-up has run", (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);
    final followUp = Completer<void>();
    LoginForm.afterLogin = () => followUp.future;

    await tester.tap(find.text("Sign in with a code"));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.byType(TextFormField), findsNothing, reason: "locked");
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text("Add account"), findsOneWidget, reason: "still here");

    followUp.complete();
    await tester.pumpAndSettle();
    expect(find.text("First route"), findsOneWidget);
  });

  formTest("adding: while the code's session starts the view is locked and "
      "Back does not cancel", (tester) async {
    await openAddPage(tester, platform: PlatformConfig.smartador);
    final answer = Completer<bool>();
    auth.onCodeLogin = () => answer.future;

    await tester.tap(find.text("Sign in with a code"));
    await tester.pump();
    expect(find.text("Cancel"), findsOneWidget);
    final cancelled = auth.cancelled;

    auth.codeSessionStarting = true;
    auth.notifyListeners();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text("Cancel"), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(auth.cancelled, cancelled, reason: "Back cancels nothing now");
    expect(find.text("Add account"), findsOneWidget, reason: "page stays");

    auth.codeSessionStarting = false;
    answer.complete(true);
    await tester.pumpAndSettle();
    expect(find.text("First route"), findsOneWidget);
  });
}
