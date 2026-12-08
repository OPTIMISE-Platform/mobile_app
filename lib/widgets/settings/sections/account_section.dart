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
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/login/add_account_page.dart';
import 'package:mobile_app/widgets/settings/settings_section.dart';
import 'package:mobile_app/widgets/shared/grouped_list_tile.dart';
import 'package:mobile_app/widgets/shared/page_spinner.dart';
import 'package:mobile_app/widgets/shared/toast.dart';

/// What the account rows do, and the state they share while it runs. The
/// calls into [Auth] are parameters, so a test can answer them.
class AccountController extends ChangeNotifier {
  AccountController({
    List<AccountInfo> Function()? accounts,
    bool Function()? canAdd,
    Future<AccountSwitch> Function(String key)? switchTo,
    Future<String?> Function()? logoutActive,
  })  : accounts = accounts ?? (() => Auth().accounts),
        canAdd = canAdd ?? (() => Auth().canAddAccount),
        _switchTo = switchTo ?? ((key) => Auth().switchTo(key)),
        _logoutActive = logoutActive ?? (() => Auth().logoutActive());

  final List<AccountInfo> Function() accounts;
  final bool Function() canAdd;
  final Future<AccountSwitch> Function(String key) _switchTo;
  final Future<String?> Function() _logoutActive;

  bool _busy = false;
  String? _switching;
  bool _disposed = false;

  /// Whether a switch or the logout runs; the rows do not respond meanwhile.
  bool get busy => _busy;

  /// The key of the account a switch is waiting for.
  String? get switching => _switching;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// A late answer may come after the page is gone.
  void _set({required bool busy, String? switching}) {
    _busy = busy;
    _switching = switching;
    if (!_disposed) notifyListeners();
  }

  static String _nameOf(AccountInfo account) => account.username ?? account.key;

  AccountInfo? _find(bool Function(AccountInfo) test) {
    for (final account in accounts()) {
      if (test(account)) return account;
    }
    return null;
  }

  void add(BuildContext context) =>
      Navigator.of(context).push(AddAccountPage.route());

  void _signInAgain(NavigatorState navigator, AccountInfo account) {
    if (!navigator.mounted) return;
    navigator.push(AddAccountPage.route(
        platform: account.platform, username: account.username));
  }

  Future<void> select(BuildContext context, AccountInfo account) async {
    if (_busy || account.active) return;
    final navigator = Navigator.of(context);
    if (!account.signedIn) return _signInAgain(navigator, account);
    final inUse = _find((a) => a.active);
    _set(busy: true, switching: account.key);
    try {
      switch (await _switchTo(account.key)) {
        case AccountSwitch.switched:
          if (navigator.mounted) {
            navigator.popUntil((route) => route.isFirst);
          }
        case AccountSwitch.unreachable:
          Toast.showToastNoContext(
              "${account.platform.name} could not be reached, "
              "still using ${inUse == null ? "the current account" : _nameOf(inUse)}");
        case AccountSwitch.signedOut:
          Toast.showToastNoContext("${_nameOf(account)} is signed out");
          _signInAgain(navigator, account);
        case AccountSwitch.unreadable:
          Toast.showToastNoContext("Unlock the device and try again");
        case AccountSwitch.unknown:
          // The list rebuilds when the busy state ends below.
          break;
      }
    } catch (e, s) {
      ErrorReporter.log("Could not switch the account", e, s);
      Toast.showToastNoContext("Could not switch the account");
    } finally {
      _set(busy: false);
    }
  }

  Future<void> logout(BuildContext context) async {
    if (_busy) return;
    final navigator = Navigator.of(context);
    final leaving = _find((a) => a.active);
    final spinner = MaterialPageRoute<void>(
      builder: (context) => const PageSpinner("Logout"),
    );
    _set(busy: true);
    navigator.push(spinner);
    try {
      final fallback = await _logoutActive();
      if (fallback != null) {
        final now = _find((a) => a.key == fallback);
        Toast.showToastNoContext(
            "Signed out of ${leaving == null ? "the account" : _nameOf(leaving)}, "
            "now using ${now == null ? "another account" : _nameOf(now)}");
      }
      if (navigator.mounted) navigator.popUntil((route) => route.isFirst);
    } catch (e, s) {
      ErrorReporter.log("Logout failed", e, s);
      Toast.showToastNoContext("Can't logout");
      // Never leave the spinner on top of a page that stays.
      if (navigator.mounted && spinner.isActive) navigator.removeRoute(spinner);
    } finally {
      _set(busy: false);
    }
  }
}

/// The accounts, adding one and logout, only while someone is signed in.
SettingsSection accountSection(
    BuildContext context, AppState state, AccountController controller) {
  if (!state.loggedIn) return const SettingsSection("Account", []);
  final accounts = controller.accounts();
  return accountRows(
    accounts: accounts,
    canAdd: controller.canAdd(),
    busy: controller.busy,
    switching: controller.switching,
    onSelect: (account) => controller.select(context, account),
    onAdd: () => controller.add(context),
    // Also without an active account: an installation from before the registry
    // is signed in without one.
    onLogout: () => controller.logout(context),
  );
}

/// The rows of the account section for [accounts]. [busy] locks them; the
/// row of [switching] shows a progress indicator. [onLogout] null leaves the
/// logout row out.
SettingsSection accountRows({
  required List<AccountInfo> accounts,
  required bool canAdd,
  required bool busy,
  String? switching,
  required ValueChanged<AccountInfo> onSelect,
  required VoidCallback onAdd,
  required VoidCallback? onLogout,
}) {
  return SettingsSection.of("Account", [
    for (final account in accounts)
      (
        _AccountTile(
          account: account,
          locked: busy,
          waiting: account.key == switching,
          onTap: () => onSelect(account),
        ),
        GroupedListTile.insetIconLeading40
      ),
    (
      Builder(builder: (context) {
        final enabled = canAdd && !busy;
        final scheme = Theme.of(context).colorScheme;
        return ListTile(
          key: const ValueKey("add-account"),
          enabled: enabled,
          horizontalTitleGap: Spacing.sm,
          leading: SizedBox.square(
            dimension: _avatarSize,
            child: Icon(Icons.person_add,
                color: enabled ? scheme.primary : null),
          ),
          title: const Text("Add account"),
          subtitle: canAdd
              ? null
              : const Text("At most ${Auth.maxSignedInAccounts} accounts"),
          onTap: onAdd,
        );
      }),
      GroupedListTile.insetIconLeading40
    ),
    if (onLogout != null)
      (
        Builder(builder: (context) {
          final scheme = Theme.of(context).colorScheme;
          final color = busy ? null : scheme.error;
          return ListTile(
            key: const ValueKey("logout"),
            enabled: !busy,
            horizontalTitleGap: Spacing.sm,
            leading: SizedBox.square(
              dimension: _avatarSize,
              child: Icon(Icons.logout, color: color),
            ),
            title: Text("Logout", style: TextStyle(color: color)),
            onTap: onLogout,
          );
        }),
        GroupedListTile.insetIconLeading40
      ),
  ]);
}

/// The leading width of every row, so the titles line up.
const double _avatarSize = 40;

class _AccountTile extends StatelessWidget {
  const _AccountTile({
    required this.account,
    required this.locked,
    required this.waiting,
    required this.onTap,
  });

  final AccountInfo account;
  final bool locked;
  final bool waiting;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final name = account.username ?? account.key;
    final active = account.active;
    final signedOut = !account.signedIn;
    final enabled = active || !locked;
    final muted = scheme.onSurfaceVariant;
    final Widget? trailing;
    if (waiting) {
      trailing = const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else if (active) {
      trailing = Icon(Icons.check, color: scheme.primary);
    } else if (signedOut) {
      trailing = TextButton(
        onPressed: enabled ? onTap : null,
        child: const Text("Sign in"),
      );
    } else {
      trailing = null;
    }
    return ListTile(
      key: ValueKey("account-${account.key}"),
      // The account in use has nothing to tap, so a lock does not grey it.
      enabled: enabled,
      horizontalTitleGap: Spacing.sm,
      leading: _Avatar(name: name, active: active, dimmed: signedOut),
      title: Text(name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: active ? FontWeight.w600 : null,
            color: signedOut ? muted : null,
          )),
      subtitle: Text(
        signedOut ? "${account.platform.name}, signed out" : account.platform.name,
        style: signedOut ? TextStyle(color: muted) : null,
      ),
      trailing: trailing,
      onTap: active ? null : onTap,
    );
  }
}

/// The initial of an account. The account in use is told apart by an ink ring
/// and ink letter, not by a fill.
class _Avatar extends StatelessWidget {
  const _Avatar({required this.name, required this.active, required this.dimmed});

  final String name;
  final bool active;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final initial = name.isEmpty ? "?" : String.fromCharCode(name.runes.first);
    return Container(
      width: _avatarSize,
      height: _avatarSize,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: scheme.surfaceContainerHigh,
        border: active ? Border.all(color: scheme.primary, width: 2) : null,
      ),
      child: Text(
        initial.toUpperCase(),
        style: Theme.of(context).textTheme.titleMedium?.copyWith(
              color: active
                  ? scheme.primary
                  : dimmed
                      ? scheme.onSurfaceVariant
                      : scheme.onSurface,
            ),
      ),
    );
  }
}
