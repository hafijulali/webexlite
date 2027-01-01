import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:packer/utils/package_utils.dart' show getAppVersion;
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/custom/widgets/staged_session_transfer.dart';
import 'package:webexlite/custom/widgets/database_backup_dialog.dart';

import 'callback_uri.dart';
import 'login_controller.dart';
import 'login_gateway.dart';
import 'account_oauth_scope.dart';
import 'app_login_button.dart';
import 'web_helper_stub.dart'
    if (dart.library.js_interop) 'web_helper_web.dart';

@visibleForTesting
bool developerBackupShortcutEnabled({
  bool debugMode = kDebugMode,
  bool featureEnabled = const bool.fromEnvironment('WEBEXLITE_DEVELOPER_BACKUP',
      defaultValue: true),
}) =>
    debugMode && featureEnabled;

class LoginPage extends StatefulWidget {
  const LoginPage({super.key, this.controller});

  /// An external controller owns its own lifecycle and callback delivery.
  final LoginController? controller;

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  late final LoginController _controller;
  late final bool _ownsController;
  StreamSubscription<Uri>? _linkSubscription;
  bool _navigated = false;
  bool _backupOpen = false;
  final _accounts = app.accountCoordinator;
  late final Future<String> _appVersion = getAppVersion();
  int _logoTaps = 0;
  Timer? _logoTapReset;

  bool get _accountBusy =>
      _accounts?.busy == true || app.databaseRestoreNeedsRecovery;

  void _accountChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    final shared =
        widget.controller ?? AccountOAuthScope.maybeControllerOf(context);
    _ownsController = shared == null;
    _controller = shared ??
        LoginController(
          gateway: WebexLoginGateway(),
        );
    _controller.addListener(_onChanged);
    _accounts?.addListener(_accountChanged);
    if (_ownsController) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (kIsWeb) {
          final uri = WebHelper.getCurrentUri();
          // Do not leave even a stale/unverified authorization code in browser
          // history. Validation still uses this captured URI and persisted state.
          if (hasOAuthResponse(uri)) {
            WebHelper.clearOAuthCallback();
          }
          unawaited(_receiveCallback(uri));
        } else {
          unawaited(_listenForDeepLinks());
        }
      });
    }
  }

  Future<void> _listenForDeepLinks() async {
    final links = AppLinks();
    _linkSubscription = links.uriLinkStream.listen(
      (uri) => unawaited(_receiveCallback(uri)),
      onError: (_) {/* A fresh sign-in remains available. */},
    );
    try {
      final initial = await links.getInitialLink();
      if (mounted && initial != null) await _receiveCallback(initial);
    } catch (_) {/* A missing initial link is normal. */}
  }

  Future<void> _receiveCallback(Uri uri) async {
    // A restore and a fresh OAuth exchange must not publish competing accounts.
    if (_backupOpen || _accountBusy) return;
    await _controller.handleCallback(uri);
  }

  void _tapLogo() {
    if (!developerBackupShortcutEnabled() ||
        _backupOpen ||
        _accountBusy ||
        !_controller.canBegin) {
      return;
    }
    _logoTapReset?.cancel();
    if (++_logoTaps < 7) {
      _logoTapReset = Timer(const Duration(seconds: 3), () => _logoTaps = 0);
      return;
    }
    _logoTaps = 0;
    unawaited(_openBackup());
  }

  Future<void> _openBackup() async {
    if (!developerBackupShortcutEnabled() || _accountBusy) return;
    setState(() => _backupOpen = true);
    try {
      await showDatabaseBackupDialog(context);
    } finally {
      if (mounted) setState(() => _backupOpen = false);
    }
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    if (_controller.phase == LoginPhase.success &&
        !_navigated &&
        _ownsController) {
      _navigated = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (kIsWeb && !_controller.completedAppLogin) {
          WebHelper.reload();
        } else {
          Navigator.of(context)
              .pushNamedAndRemoveUntil(Constants().homePageRoute, (_) => false);
        }
      });
    }
  }

  @override
  void dispose() {
    _logoTapReset?.cancel();
    _linkSubscription?.cancel();
    _controller.removeListener(_onChanged);
    _accounts?.removeListener(_accountChanged);
    if (_ownsController) _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return StagedSessionTransfer(
        signedIn: false,
        enabled: _controller.canBegin && !_backupOpen && !_accountBusy,
        child: AbsorbPointer(
            absorbing: _backupOpen,
            child: Scaffold(
              backgroundColor: colors.surfaceContainerLowest,
              body: SafeArea(
                child: LayoutBuilder(builder: (context, constraints) {
                  final wide = constraints.maxWidth >= 900;
                  return SingleChildScrollView(
                    padding: EdgeInsets.all(wide ? 48 : 24),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                          minHeight: (constraints.maxHeight - (wide ? 96 : 48))
                              .clamp(0, double.infinity)),
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1080),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colors.surface,
                              borderRadius: BorderRadius.circular(28),
                              border: Border.all(
                                  color: colors.outlineVariant
                                      .withValues(alpha: .7)),
                            ),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(27),
                              child: wide
                                  ? IntrinsicHeight(
                                      child: Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                          Expanded(child: _story(context)),
                                          Expanded(
                                              child: Padding(
                                                  padding:
                                                      const EdgeInsets.all(48),
                                                  child: _signIn(context))),
                                        ]))
                                  : Padding(
                                      padding: const EdgeInsets.all(24),
                                      child: _signIn(context)),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                }),
              ),
            )));
  }

  Widget _brand(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return GestureDetector(
        onTap: developerBackupShortcutEnabled() ? _tapLogo : null,
        behavior: HitTestBehavior.opaque,
        child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 48),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                    color: colors.primary,
                    borderRadius: BorderRadius.circular(13)),
                child: Icon(Icons.forum_rounded,
                    size: 23, color: colors.onPrimary),
              ),
              const SizedBox(width: 11),
              Flexible(
                  child: Text('WebexLite',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700, letterSpacing: -.5))),
            ])));
  }

  Widget _story(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(48),
      color: colors.primaryContainer.withValues(alpha: .45),
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _brand(context),
            const SizedBox(height: 64),
            Text('Your conversations.\nA lighter workspace.',
                style: theme.textTheme.displaySmall?.copyWith(
                    fontWeight: FontWeight.w700,
                    height: 1.15,
                    letterSpacing: -1.3)),
            const SizedBox(height: 22),
            Text(
                'Messages, spaces, and the people you work with. A focused home for your Webex conversations.',
                style: theme.textTheme.bodyLarge
                    ?.copyWith(color: colors.onSurfaceVariant, height: 1.7)),
            const SizedBox(height: 48),
            Wrap(spacing: 10, runSpacing: 10, children: [
              _feature(
                  context, Icons.chat_bubble_outline_rounded, 'Stay connected'),
              _feature(context, Icons.bolt_rounded, 'Keep it simple'),
            ]),
          ]),
    );
  }

  Widget _feature(BuildContext context, IconData icon, String label) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
          color: colors.surface.withValues(alpha: .65),
          borderRadius: BorderRadius.circular(20)),
      child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 16, color: colors.primary),
            const SizedBox(width: 7),
            Text(label, style: Theme.of(context).textTheme.labelMedium),
          ])),
    );
  }

  Widget _signIn(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final phase = _controller.phase;
    final pending = phase == LoginPhase.signingIn ||
        phase == LoginPhase.exchanging ||
        phase == LoginPhase.success;
    final heading = switch (phase) {
      LoginPhase.signingIn => 'Waiting for Webex…',
      LoginPhase.exchanging => 'Completing sign-in…',
      LoginPhase.success => 'Loading your workspace…',
      _ => 'Welcome to WebexLite',
    };
    final detail = switch (phase) {
      LoginPhase.signingIn =>
        'Complete sign-in with Webex. Your workspace will be ready when you return.',
      LoginPhase.exchanging =>
        'Finishing your Webex sign-in. This can take a moment.',
      LoginPhase.success =>
        'You’re signed in. Bringing your conversations together.',
      _ => 'Sign in with your Webex account to get started.',
    };
    return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (MediaQuery.sizeOf(context).width < 900) ...[
            _brand(context),
            const SizedBox(height: 48)
          ],
          Text('A LITTLE LESS NOISE',
              style: theme.textTheme.labelSmall?.copyWith(
                  color: colors.primary,
                  letterSpacing: 1.8,
                  fontWeight: FontWeight.w700)),
          const SizedBox(height: 14),
          Text(heading,
              style: theme.textTheme.headlineMedium
                  ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -.8)),
          const SizedBox(height: 14),
          Text(detail,
              style: theme.textTheme.bodyLarge
                  ?.copyWith(color: colors.onSurfaceVariant, height: 1.6)),
          const SizedBox(height: 32),
          if (_controller.message != null) ...[
            Semantics(
                liveRegion: true,
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                      color: colors.errorContainer,
                      borderRadius: BorderRadius.circular(14)),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.info_outline_rounded,
                            color: colors.onErrorContainer, size: 22),
                        const SizedBox(height: 8),
                        Text(_controller.message!,
                            style: theme.textTheme.bodyMedium?.copyWith(
                                color: colors.onErrorContainer, height: 1.5)),
                      ]),
                )),
            const SizedBox(height: 20),
          ],
          SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _controller.canBegin && !_accountBusy
                    ? () => unawaited(_controller.begin())
                    : null,
                style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 20, vertical: 18),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12))),
                child:
                    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  if (pending) ...[
                    SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: colors.onSurfaceVariant)),
                    const SizedBox(width: 12)
                  ],
                  Flexible(
                      child: Text(
                          phase == LoginPhase.error
                              ? 'Start a fresh sign-in'
                              : pending
                                  ? 'Signing in…'
                                  : 'Continue with Webex',
                          textAlign: TextAlign.center)),
                  if (!pending) ...[
                    const SizedBox(width: 12),
                    const Icon(Icons.arrow_forward_rounded, size: 19)
                  ],
                ]),
              )),
          AppLoginButton(_controller,
              enabled: _controller.canBegin && !_accountBusy),
          if (_controller.canCancel) ...[
            const SizedBox(height: 8),
            Center(
                child: TextButton(
                    onPressed: _controller.canCancel
                        ? () => unawaited(_controller.cancel())
                        : null,
                    child: const Text('Cancel sign-in'))),
          ],
          const SizedBox(height: 32),
          Divider(color: colors.outlineVariant),
          const SizedBox(height: 16),
          FutureBuilder<String>(
            future: _appVersion,
            builder: (context, snapshot) {
              final version = snapshot.data
                  ?.split('+')
                  .first
                  .trim()
                  .replaceFirst(RegExp(r'^[vV]+'), '');
              final style = theme.textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Expanded(
                    child: Text('Your conversations, with room to focus.',
                        style: style),
                  ),
                  if (version != null && version.isNotEmpty) ...[
                    const SizedBox(width: 12),
                    Text('v$version', style: style, softWrap: false),
                  ],
                ],
              );
            },
          ),
        ]);
  }
}
