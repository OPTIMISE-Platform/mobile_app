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

import 'package:flutter/material.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/widgets/settings/sections/account_section.dart';
import 'package:mobile_app/widgets/settings/sections/appearance_section.dart';
import 'package:mobile_app/widgets/settings/sections/behaviour_section.dart';
import 'package:mobile_app/widgets/settings/sections/diagnostics_section.dart';
import 'package:mobile_app/widgets/settings/sections/updates_section.dart';
import 'package:mobile_app/widgets/shared/app_bar.dart';
import 'package:mobile_app/widgets/shared/sectioned_list_view.dart';
import 'package:provider/provider.dart';

/// The settings page is a flat list of rows, so it is assembled from sections
/// rather than built in one place: it used to be a single 430-line build
/// method. Each section builds its own rows and wraps them into one grouped
/// surface; a section with nothing to show (no update check, logged out)
/// contributes neither a header nor a surface.
class Settings extends StatefulWidget {
  const Settings({super.key});

  @override
  State<Settings> createState() => _SettingsState();
}

class _SettingsState extends State<Settings> {
  final _accounts = AccountController();

  @override
  void dispose() {
    _accounts.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const appBar = MyAppBar("Settings");

    return Consumer<AppState>(builder: (context, state, _) {
      // The account list follows sign-ins, switches and sessions that ended
      // in the background.
      context.watch<Auth>();
      return ListenableBuilder(
        listenable: _accounts,
        builder: (context, _) {
          final sections = [
            appearanceSection(context, state),
            updatesSection(context, state),
            behaviourSection(context, state),
            diagnosticsSection(context, state),
            accountSection(context, state, _accounts),
          ];
          return Scaffold(
            appBar: appBar.getAppBar(context),
            body: SectionedListView(
              sections: [
                for (final section in sections) section.toListSection()
              ],
            ),
          );
        },
      );
    });
  }
}
