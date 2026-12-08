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

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:logger/logger.dart';
import 'package:mobile_app/shared/account_epoch.dart';
import 'package:mobile_app/widgets/login/login_form.dart';
import 'package:mobile_app/widgets/shared/delay_circular_progress_indicator.dart';
import 'package:mobile_app/widgets/tabs/device_tabs.dart';
import 'package:mobile_app/widgets/shared/toast.dart';
import 'package:provider/provider.dart';

import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/widgets/shared/app_bar.dart';

class Home extends StatefulWidget {
  const Home({super.key});

  /// The toast text for a session Keycloak ended.
  @visibleForTesting
  static String sessionEndMessage(SessionEnd end) {
    String name(AccountInfo a) => a.username ?? a.key;
    final ended = "${name(end.ended)} (${end.ended.platform.name}) was signed out";
    final inUse = end.inUse;
    return inUse == null ? ended : "$ended, now using ${name(inUse)}";
  }

  /// See [LoginForm.cacheRefreshFailed].
  @visibleForTesting
  static void cacheRefreshFailed(Object e) => LoginForm.cacheRefreshFailed(e);

  @override
  State<StatefulWidget> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  static final _logger = Logger();

  _HomeState() {
    _logger.d("OPTIMISE App Homescreen loaded");
  }

  bool _imagePrecached = false;
  StreamSubscription<SessionEnd>? _sessionEnds;

  @override
  void initState() {
    super.initState();
    // Home stays mounted for the whole run, so a session Keycloak ended is
    // told wherever the user is.
    _sessionEnds = context
        .read<Auth>()
        .sessionEnds
        .listen((end) => Toast.showToastNoContext(Home.sessionEndMessage(end)));
  }

  @override
  void dispose() {
    _sessionEnds?.cancel();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_imagePrecached) {
      _imagePrecached = true;
      precacheImage(const AssetImage('assets/icon/icon.png'), context);
    }
  }

  @override
  Widget build(BuildContext context) {
    const appBar = MyAppBar("Login");
    return Consumer<Auth>(
      builder: (context, auth, child) {
        // While another account takes over from one Keycloak ended, no tabs
        // of the ended one are mounted: they would load its data again.
        if (auth.fallingBack) return _starting(context, appBar);
        // loggedIn wins over loggingIn: after the early trust in Auth.init a
        // backend call can lock the login mutex while the client setup is
        // still running — gating on loggingIn first would unmount DeviceTabs
        // and bring the login spinner back for the whole token refresh.
        // Keyed by the epoch, so an account change under mounted tabs
        // remounts them: several screens read their configuration only when
        // they mount. A presumed session shows them before the credentials
        // are read; should none be there, the login follows.
        if (auth.loggedIn || auth.presumed) {
          return DeviceTabs(key: ValueKey(AccountEpoch.current));
        }
        if (!auth.isInitialized) return _starting(context, appBar);
        // The form shows its own progress indicator while signing in, so that
        // what was typed survives a sign-in that fails.
        return Scaffold(
          appBar: appBar.getAppBar(
              context, auth.loggingIn ? [] : [MyAppBar.settings(context)]),
          body: const LoginForm(),
        );
      },
    );
  }

  static Widget _starting(BuildContext context, MyAppBar appBar) => Scaffold(
        appBar: appBar.getAppBar(context, []),
        body: const Center(child: DelayedCircularProgressIndicator()),
      );
}
