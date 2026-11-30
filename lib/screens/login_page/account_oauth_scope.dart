import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:webexlite/init.dart' as app;

import 'login_controller.dart';
import 'login_gateway.dart';
import 'web_helper_stub.dart' if (dart.library.html) 'web_helper_web.dart';

/// Stays above the selected Navigator, including during additional sign-in.
class AccountOAuthScope extends StatefulWidget {
  const AccountOAuthScope({super.key, required this.child, this.controller});
  final Widget child;
  final LoginController? controller;

  static LoginController? maybeControllerOf(BuildContext context) => context
      .getInheritedWidgetOfExactType<_AccountOAuthController>()
      ?.notifier;

  @override
  State<AccountOAuthScope> createState() => _AccountOAuthScopeState();
}

class _AccountOAuthScopeState extends State<AccountOAuthScope> {
  late final LoginController _controller;
  late final Future<void> Function() _cancel;
  Future<void> Function()? _previousCancel;
  StreamSubscription<Uri>? _links;
  bool _errorDismissed = false;

  @override
  void initState() {
    super.initState();
    _controller =
        widget.controller ?? LoginController(gateway: WebexLoginGateway());
    _controller.addListener(_changed);
    _previousCancel = app.cancelPendingAccountOAuth;
    _cancel = () => _controller.cancel(includeStored: true);
    app.cancelPendingAccountOAuth = _cancel;
    if (widget.controller == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        if (kIsWeb) {
          unawaited(_receive(WebHelper.getCurrentUri()));
        } else {
          unawaited(_listen());
        }
      });
    }
  }

  Future<void> _receive(Uri uri) async {
    if (!mounted) {
      return;
    }
    if (!uri.queryParameters.containsKey('code') &&
        !uri.queryParameters.containsKey('error')) {
      return;
    }
    if (kIsWeb) {
      WebHelper.clearOAuthCallback();
    }
    if (app.databaseRestoreNeedsRecovery) {
      return;
    }
    await _controller.handleCallback(uri);
  }

  Future<void> _listen() async {
    final links = AppLinks();
    _links = links.uriLinkStream.listen((uri) => unawaited(_receive(uri)),
        onError: (_) {/* A fresh sign-in remains available. */});
    try {
      final initial = await links.getInitialLink();
      if (initial != null && mounted) {
        await _receive(initial);
      }
    } catch (_) {/* No initial callback is normal. */}
  }

  void _changed() {
    if (!mounted) {
      return;
    }
    setState(() {
      if (_controller.phase != LoginPhase.error) {
        _errorDismissed = false;
      }
    });
  }

  @override
  void dispose() {
    _links?.cancel();
    if (identical(app.cancelPendingAccountOAuth, _cancel)) {
      app.cancelPendingAccountOAuth = _previousCancel;
    }
    _controller.removeListener(_changed);
    if (widget.controller == null) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _AccountOAuthController(
      notifier: _controller,
      child: ValueListenableBuilder(
          valueListenable: app.activeWebexApi,
          builder: (context, api, _) {
            final pending = _controller.canCancel;
            final error = _controller.phase == LoginPhase.error &&
                _controller.message != null &&
                !_errorDismissed;
            // Signed-out Login/Accounts pages already present these states.
            final showStatus = api != null && (pending || error);
            return Stack(fit: StackFit.expand, children: [
              widget.child,
              if (showStatus)
                Positioned(
                    left: 12,
                    right: 12,
                    top: 12,
                    child: SafeArea(
                        child: Center(
                            child: ConstrainedBox(
                                constraints:
                                    const BoxConstraints(maxWidth: 640),
                                child: Material(
                                    elevation: 6,
                                    borderRadius: BorderRadius.circular(12),
                                    child: Padding(
                                        padding: const EdgeInsets.all(12),
                                        child: Row(children: [
                                          Expanded(
                                              child: Text(error
                                                  ? _controller.message!
                                                  : _controller.phase ==
                                                          LoginPhase.exchanging
                                                      ? 'Verifying account…'
                                                      : 'Complete sign-in in Webex.')),
                                          if (pending)
                                            TextButton(
                                                onPressed: _controller.cancel,
                                                child: const Text(
                                                    'Cancel sign-in')),
                                          if (error)
                                            IconButton(
                                                tooltip:
                                                    'Dismiss sign-in error',
                                                onPressed: () => setState(() =>
                                                    _errorDismissed = true),
                                                icon: const Icon(Icons.close)),
                                        ]))))))),
            ]);
          }));
}

class _AccountOAuthController extends InheritedNotifier<LoginController> {
  const _AccountOAuthController(
      {required super.notifier, required super.child});
}
