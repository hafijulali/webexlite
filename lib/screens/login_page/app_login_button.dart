import 'dart:async';

import '../../core/theme/material_compat.dart';

import '../../core/services/app_login_secret.dart';
import 'login_controller.dart';
import 'web_helper_stub.dart'
    if (dart.library.js_interop) 'web_helper_web.dart';

class AppLoginButton extends StatelessWidget {
  const AppLoginButton(this.controller, {super.key, required this.enabled, this.recoveryUid});

  final LoginController controller;
  final bool enabled;
  final String? recoveryUid;

  @override
  Widget build(BuildContext context) {
    final gateway = controller.appLoginGateway;
    if (gateway?.canAppLogin != true) return const SizedBox.shrink();
    return Center(
      child: TextButton(
        onPressed: !enabled
            ? null
            : () {
                if (!gateway!.needsAppLoginSecret) {
                  _start();
                  return;
                }
                unawaited(showDialog<void>(
                  context: context,
                  builder: (_) => _AppLoginDialog(onContinue: _start),
                ));
              },
        child: const Text('App Login'),
      ),
    );
  }

  void _start([String? enteredSecret]) {
    final popup = WebHelper.openAppLoginPopup();
    unawaited(controller.beginAppLogin(popup, AppLoginSecret(enteredSecret),
        targetUid: recoveryUid));
  }
}

class _AppLoginDialog extends StatefulWidget {
  const _AppLoginDialog({required this.onContinue});

  final void Function(String) onContinue;

  @override
  State<_AppLoginDialog> createState() => _AppLoginDialogState();
}

class _AppLoginDialogState extends State<_AppLoginDialog> {
  final _input = TextEditingController();
  bool _submitted = false;

  void _submit() {
    if (_submitted || _input.text.trim().isEmpty) return;
    _submitted = true;
    final secret = _input.text;
    _input.clear();
    Navigator.of(context).pop();
    // Stay in the Continue gesture so browsers permit opening the popup.
    widget.onContinue(secret);
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 448),
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        scrollable: true,
        title: const Text('App Login'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                'This web build has no client secret configured. Enter the Webex integration’s client secret to continue App Login.'),
            const SizedBox(height: 20),
            const ExcludeSemantics(child: Text('Client secret')),
            const SizedBox(height: 6),
            Semantics(
              label: 'Client secret',
              child: TextField(
                controller: _input,
                autofocus: true,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.visiblePassword,
                autofillHints: null,
                decoration:
                    const InputDecoration(hintText: 'Enter client secret'),
                onSubmitted: (_) => _submit(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () {
                _input.clear();
                Navigator.of(context).pop();
              },
              child: const Text('Cancel')),
          ValueListenableBuilder(
              valueListenable: _input,
              builder: (context, value, _) => FilledButton(
                  onPressed: value.text.trim().isEmpty ? null : _submit,
                  child: const Text('Continue'))),
        ],
      );
}
