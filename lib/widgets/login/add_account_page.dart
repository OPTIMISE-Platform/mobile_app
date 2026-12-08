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
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/widgets/login/login_form.dart';
import 'package:mobile_app/widgets/shared/app_bar.dart';

/// Signs in another account. Once it is signed in it is the one in use, and
/// the page gives way to the first route.
class AddAccountPage extends StatelessWidget {
  const AddAccountPage({super.key, this.platform, this.username});

  /// Preset for signing in again to an account whose session ended.
  final PlatformConfig? platform;
  final String? username;

  static Route<void> route({PlatformConfig? platform, String? username}) =>
      MaterialPageRoute(
        builder: (_) => AddAccountPage(platform: platform, username: username),
      );

  @override
  Widget build(BuildContext context) {
    const appBar = MyAppBar("Add account");
    return Scaffold(
      appBar: appBar.getAppBar(context),
      body: LoginForm.addAccount(
        platform: platform,
        username: username,
        onSignedIn: () =>
            Navigator.of(context).popUntil((route) => route.isFirst),
      ),
    );
  }
}
