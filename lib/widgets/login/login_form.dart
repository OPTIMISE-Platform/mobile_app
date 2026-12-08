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
import 'package:logger/logger.dart';
import 'package:mobile_app/app_state.dart';
import 'package:mobile_app/config/platforms.dart';
import 'package:mobile_app/exceptions/account_changed_exception.dart';
import 'package:mobile_app/exceptions/auth_exception.dart';
import 'package:mobile_app/services/auth.dart';
import 'package:mobile_app/services/cache_helper.dart';
import 'package:mobile_app/services/favorites_migration.dart';
import 'package:mobile_app/services/settings.dart';
import 'package:mobile_app/shared/error_reporter.dart';
import 'package:mobile_app/theme.dart';
import 'package:mobile_app/widgets/shared/delay_circular_progress_indicator.dart';
import 'package:mobile_app/widgets/shared/platform_logo.dart';
import 'package:mobile_app/widgets/shared/toast.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

/// The sign-in form: platform choice, password form and sign-in with a code.
///
/// The default constructor is the first sign-in of the login screen. The
/// platform is the one the settings hold, and a choice is stored through
/// [Auth.selectPlatform]. [LoginForm.addAccount] adds an account to the
/// signed-in ones. The platform lives only in the form then, since a stored
/// choice cannot change while signed in.
class LoginForm extends StatefulWidget {
  const LoginForm({super.key})
      : adding = false,
        platform = null,
        username = null,
        onSignedIn = null;

  /// [platform] and [username] preset the form, as for signing in again to an
  /// account whose session ended; a preset platform cannot be changed.
  /// [onSignedIn] runs once the account is signed in and the form still shows.
  const LoginForm.addAccount({
    super.key,
    this.platform,
    this.username,
    this.onSignedIn,
  }) : adding = true;

  final bool adding;
  final PlatformConfig? platform;
  final String? username;
  final VoidCallback? onSignedIn;

  static final _logger = Logger();

  /// What follows every sign-in the user started. Replaced in tests, which
  /// have neither favorites to move nor a backend to refresh from.
  @visibleForTesting
  static Future<void> Function() afterLogin = _afterLogin;

  static Future<void> _afterLogin() async {
    // Before the refresh below, and here rather than only at startup: the
    // account is known for the first time now, and the refresh rewrites the
    // cached rows that still hold the favorites until this has run.
    try {
      await FavoritesMigration.run();
    } catch (e) {
      _logger.w("Moving favorites off the cache failed: $e");
    }
    // Refresh in the background: awaiting it here held the login spinner for
    // the whole multi-endpoint refresh, whose JSON parsing runs on the UI
    // isolate and stutters the spinner. The tabs fetch their first page
    // themselves right after the login transition; pushRefresh reloads them
    // once the complete cache has landed.
    unawaited(
      CacheHelper.refreshCache()
          .then((_) => AppState().pushRefresh())
          .catchError(cacheRefreshFailed),
    );
  }

  /// The end of the background cache refresh after a login that failed.
  /// Silent for a request a switch cancelled or whose token may not go to
  /// its host.
  static void cacheRefreshFailed(Object e) {
    if (AccountChangedException.isIn(e)) {
      _logger.d("Cache not refreshed: $e");
      return;
    }
    Toast.showToastNoContext("Could not refresh cache");
  }

  @override
  State<LoginForm> createState() => _LoginFormState();
}

class _LoginFormState extends State<LoginForm> {
  late final Auth _auth;

  String _user = "";
  String _pw = "";
  bool _pwHidden = true;

  /// The platform of the form while adding an account.
  PlatformConfig? _platform;

  /// Whether the platform choice shows although a platform is chosen.
  bool _choosingPlatform = false;

  /// Whether the password sign-in runs.
  bool _working = false;

  /// Whether the sign-in with a code shows instead of the password form.
  bool _withCode = false;
  DeviceCode? _code;
  String? _codeError;

  /// Advanced by every start and end of a sign-in with a code, so that a
  /// callback of an earlier one changes nothing.
  int _codeRun = 0;

  @override
  void initState() {
    super.initState();
    _auth = context.read<Auth>();
    _platform = widget.platform;
    _user = widget.username ?? "";
  }

  @override
  void dispose() {
    // Not while the session starts: the code is spent by then. Adding, only
    // the code's own start counts; loggingIn also covers refreshes.
    final starting =
        widget.adding ? _auth.codeSessionStarting : _auth.loggingIn;
    if (_withCode && !starting) _auth.cancelCodeLogin();
    super.dispose();
  }

  PlatformConfig? get _chosenPlatform =>
      widget.adding ? _platform : Settings.getLoginPlatform();

  /// Whether the form gives way to the progress indicator. Signing in as the
  /// first account, the login screen is occupied for as long as the auth
  /// service says so; adding one, only for this form's own sign-in, since
  /// loggingIn also rises for refreshes of the account in use. A code whose
  /// session starts can no longer be cancelled, so its view gives way too.
  bool _busy(Auth auth) => widget.adding
      ? _working || (_withCode && auth.codeSessionStarting)
      : auth.loggingIn;

  Future<void> _login() async {
    if (_user.isEmpty || _pw.isEmpty || _working) return;
    setState(() => _working = true);
    try {
      await _auth.login(_user, _pw, platform: widget.adding ? _platform : null);
      _user = ""; // clear from memory
      _pw = ""; // clear from memory
      await LoginForm.afterLogin();
      if (mounted) widget.onSignedIn?.call();
    } catch (e, s) {
      if (e is AuthException) {
        if (e.message != Auth.invalidCredentials) {
          ErrorReporter.log("Login failed", e, s);
        }
        Toast.showToastNoContext(e.message ?? "Login failed");
      } else {
        ErrorReporter.log("Login failed", e, s);
        Toast.showToastNoContext(e.toString());
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _loginWithCode() async {
    final run = ++_codeRun;
    bool current() => mounted && run == _codeRun;
    setState(() {
      _withCode = true;
      _code = null;
      _codeError = null;
    });
    try {
      final signedIn = await _auth.loginWithCode((code) {
        if (current()) setState(() => _code = code);
      }, platform: widget.adding ? _platform : null);
      // Also when it ended without signing in, as for a session that came
      // first: the password form again after a later logout. Signed in, the
      // form stays locked until the follow-up has run, as after a password
      // sign-in.
      if (mounted) {
        setState(() {
          if (current()) _closeCodeView();
          if (signedIn) _working = true;
        });
      }
      if (signedIn) {
        try {
          await LoginForm.afterLogin();
          if (mounted) widget.onSignedIn?.call();
        } finally {
          if (mounted) setState(() => _working = false);
        }
      }
    } on AuthException catch (e) {
      if (current()) setState(() => _codeError = e.message ?? "Sign-in failed");
    } catch (e, s) {
      ErrorReporter.log("Code login failed", e, s);
      if (current()) setState(() => _codeError = "Sign-in failed");
    }
  }

  /// The settings hold the choice once the call returns; the write itself is
  /// not awaited before the form shows. Adding an account, the choice stays
  /// in the form.
  void _choosePlatform(PlatformConfig platform) {
    if (widget.adding) {
      setState(() {
        _platform = platform;
        _choosingPlatform = false;
      });
      return;
    }
    final stored = _auth.selectPlatform(platform);
    setState(() => _choosingPlatform = false);
    unawaited(stored.catchError((Object e, StackTrace s) =>
        ErrorReporter.log("Could not store the platform", e, s)));
  }

  List<Widget> _platformChoice(BuildContext context) {
    final current = _chosenPlatform;
    return [
      Padding(
        padding: const EdgeInsets.only(bottom: Spacing.lg),
        child: Text(
          "Choose your platform",
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.titleLarge,
        ),
      ),
      for (final platform in PlatformConfig.all)
        Padding(
          padding: const EdgeInsets.only(bottom: Spacing.md),
          child: _PlatformCard(
            key: ValueKey("platform-${platform.id}"),
            platform: platform,
            selected: platform.id == current?.id,
            onTap: () => _choosePlatform(platform),
          ),
        ),
    ];
  }

  /// The chosen platform inside the form: its wordmark and host, and a way
  /// back to the choice unless the platform is preset.
  Widget _platformRow(BuildContext context, PlatformConfig platform) {
    final locked = widget.adding && widget.platform != null;
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: ValueKey("selected-platform-${platform.id}"),
      padding: const EdgeInsets.only(left: Spacing.md),
      decoration: BoxDecoration(
        border: Border.all(color: scheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
      child: Row(
        children: [
          PlatformLogo(platform, height: 28),
          const SizedBox(width: Spacing.md),
          Expanded(
            child: Text(
              platform.host,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          if (locked)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
              child: Icon(Icons.lock_outline,
                  size: 18, color: scheme.onSurfaceVariant),
            )
          else
            TextButton(
              onPressed: () => setState(() => _choosingPlatform = true),
              child: const Text("Change"),
            ),
        ],
      ),
    );
  }

  /// The form's surface: [title] and [subtitle] above [children].
  Widget _card(
    BuildContext context, {
    required String title,
    String? subtitle,
    required List<Widget> children,
  }) {
    final textTheme = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(Spacing.xl),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: textTheme.titleLarge),
            if (subtitle != null)
              Padding(
                padding: const EdgeInsets.only(top: Spacing.xxs),
                child: Text(
                  subtitle,
                  style: textTheme.bodyMedium
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            const SizedBox(height: Spacing.lg),
            ...children,
          ],
        ),
      ),
    );
  }

  String get _formTitle {
    if (!widget.adding) return "Sign in to ${_chosenPlatform?.name ?? ""}";
    return widget.username != null ? "Sign in again" : "Add an account";
  }

  String? get _formSubtitle {
    if (!widget.adding) return null;
    if (widget.username != null) return "Your session has ended";
    final signedIn = _auth.accounts.where((a) => a.signedIn).length;
    return "$signedIn of ${Auth.maxSignedInAccounts} accounts signed in";
  }

  void _cancelCodeLogin() {
    _auth.cancelCodeLogin();
    setState(_closeCodeView);
  }

  void _closeCodeView() {
    _codeRun++;
    _withCode = false;
    _code = null;
    _codeError = null;
  }

  /// [button] anchors the share sheet, which an iPad requires.
  Future<void> _shareLink(DeviceCode code, BuildContext button) async {
    final box = button.findRenderObject();
    final origin = box is RenderBox && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
    try {
      await SharePlus.instance.share(
        ShareParams(
          text: code.shareUri.toString(),
          sharePositionOrigin: origin,
        ),
      );
    } catch (e, s) {
      ErrorReporter.log("Could not share the sign-in link", e, s);
    }
  }

  /// The sign-in with a code, as the children of the form's card.
  List<Widget> _codeView(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final cancel = TextButton(
      onPressed: _cancelCodeLogin,
      child: const Text("Cancel"),
    );
    final error = _codeError;
    if (error != null) {
      return [
        Icon(Icons.error_outline, color: scheme.error, size: 32),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: Spacing.md),
          child: Text(error, textAlign: TextAlign.center),
        ),
        _fullWidth(FilledButton(
          onPressed: _loginWithCode,
          child: const Text("New code"),
        )),
        const SizedBox(height: Spacing.sm),
        cancel,
      ];
    }
    final code = _code;
    if (code == null) {
      return [
        const Padding(
          padding: EdgeInsets.symmetric(vertical: Spacing.xl),
          child: Center(child: DelayedCircularProgressIndicator()),
        ),
        cancel,
      ];
    }
    return [
      const Text("Open this address on another device and enter the code."),
      const SizedBox(height: Spacing.md),
      SelectableText(
        code.verificationUri.toString(),
        style: textTheme.bodyMedium?.copyWith(color: scheme.primary),
      ),
      Container(
        margin: const EdgeInsets.symmetric(vertical: Spacing.lg),
        padding: const EdgeInsets.symmetric(vertical: Spacing.lg),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Column(
          children: [
            SelectableText(
              code.userCode,
              textAlign: TextAlign.center,
              style: textTheme.displaySmall
                  ?.copyWith(letterSpacing: 2, fontWeight: FontWeight.w600),
            ),
            _CodeExpiry(code: code),
          ],
        ),
      ),
      Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: code.userCode));
                Toast.showToastNoContext("Code copied");
              },
              icon: const Icon(Icons.copy),
              label: const Text("Copy code"),
            ),
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Builder(
              builder: (button) => OutlinedButton.icon(
                onPressed: () => _shareLink(code, button),
                icon: const Icon(Icons.share),
                label: const Text("Share link"),
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: Spacing.sm),
      cancel,
    ];
  }

  Widget _fullWidth(Widget button) =>
      SizedBox(height: 48, child: button);

  /// A boundary-drawn field with a leading icon; the label stays visible.
  InputDecoration _decoration(
    BuildContext context, {
    required String label,
    required IconData icon,
    Widget? suffix,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(8);
    return InputDecoration(
      labelText: label,
      prefixIcon: Icon(icon),
      suffixIcon: suffix,
      border: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: scheme.outline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: scheme.outline),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: radius,
        borderSide: BorderSide(color: scheme.primary, width: 2),
      ),
    );
  }

  TextFormField _passwordField(BuildContext context) {
    return TextFormField(
      decoration: _decoration(
        context,
        label: "Password",
        icon: Icons.lock_outline,
        suffix: _visibilityButton(),
      ),
      keyboardType: TextInputType.visiblePassword,
      obscureText: _pwHidden,
      onChanged: (value) => setState(() => _pw = value),
      onFieldSubmitted: (_) => _login(),
      initialValue: _pw,
      autofillHints: const [AutofillHints.password],
      // A preset user needs only the password.
      autofocus: widget.username != null,
    );
  }

  Widget _visibilityButton() {
    return IconButton(
        icon: Icon(_pwHidden ? Icons.visibility : Icons.visibility_off),
        onPressed: () => setState(() => _pwHidden = !_pwHidden));
  }

  List<Widget> _formFields(BuildContext context, PlatformConfig platform) {
    final scheme = Theme.of(context).colorScheme;
    return [
      _platformRow(context, platform),
      const SizedBox(height: Spacing.lg),
      TextFormField(
        decoration: _decoration(
          context,
          label: "Username",
          icon: Icons.person_outline,
        ),
        keyboardType: TextInputType.text,
        onChanged: (value) => setState(() => _user = value),
        onFieldSubmitted: (_) => _login(),
        initialValue: _user,
        autofocus: widget.username == null,
        autofillHints: const [AutofillHints.username],
      ),
      const SizedBox(height: Spacing.md),
      _passwordField(context),
      const SizedBox(height: Spacing.lg),
      _fullWidth(FilledButton(
        onPressed: _pw.isEmpty || _user.isEmpty ? null : () => _login(),
        child: const Text("Sign in"),
      )),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.md),
        child: Row(
          children: [
            const Expanded(child: Divider()),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
              child: Text(
                "or",
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
            const Expanded(child: Divider()),
          ],
        ),
      ),
      _fullWidth(OutlinedButton.icon(
        onPressed: _loginWithCode,
        icon: const Icon(Icons.devices_other),
        label: const Text("Sign in with a code"),
      )),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<Auth>();
    final platform = _chosenPlatform;
    final busy = _busy(auth);
    // Back leaves the sign-in with a code, not the page.
    return PopScope(
      canPop: !_withCode || busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _cancelCodeLogin();
      },
      // Offstage rather than replaced: what was typed stays for a sign-in that
      // fails.
      child: Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: busy,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final padding = Spacing.inset * 2;
                return SingleChildScrollView(
                  padding: padding,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: constraints.maxHeight - padding.vertical,
                    ),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (!widget.adding)
                              Padding(
                                padding:
                                    const EdgeInsets.only(bottom: Spacing.xl),
                                child: Image.asset(
                                  "assets/icon/icon.png",
                                  height: 120,
                                ),
                              ),
                            if (_withCode)
                              _card(
                                context,
                                title: "Sign in on another device",
                                children: _codeView(context),
                              )
                            else if (platform == null || _choosingPlatform)
                              ..._platformChoice(context)
                            else
                              _card(
                                context,
                                title: _formTitle,
                                subtitle: _formSubtitle,
                                children: _formFields(context, platform),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          if (busy) const Center(child: DelayedCircularProgressIndicator()),
        ],
      ),
    );
  }
}

/// The time left until [code] expires, ticking every second.
class _CodeExpiry extends StatefulWidget {
  const _CodeExpiry({required this.code});

  final DeviceCode code;

  @override
  State<_CodeExpiry> createState() => _CodeExpiryState();
}

class _CodeExpiryState extends State<_CodeExpiry> {
  late final Timer _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _ticker.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Rounded up, so 0:00 shows only once the code has expired.
    final seconds = (widget.code.remaining.inMilliseconds + 999) ~/ 1000;
    final clock =
        "${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, "0")}";
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.xs),
      child: Text(
        "Expires in $clock",
        style: Theme.of(context).textTheme.bodySmall,
      ),
    );
  }
}

/// A platform on the choice screen: wordmark with the host below. The one in
/// use carries an ink border.
class _PlatformCard extends StatelessWidget {
  const _PlatformCard({
    super.key,
    required this.platform,
    required this.selected,
    required this.onTap,
  });

  final PlatformConfig platform;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: selected
            ? BorderSide(color: scheme.primary, width: 2)
            : BorderSide(color: scheme.outlineVariant),
      ),
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(
              horizontal: Spacing.xl, vertical: Spacing.xl),
          child: Column(
            children: [
              PlatformLogo(platform, height: 48),
              const SizedBox(height: Spacing.md),
              Text(
                platform.host,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
