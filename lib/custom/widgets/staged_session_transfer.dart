import '../../core/theme/material_compat.dart';
import 'package:packer/widgets/scaffold_key.dart';

import '../../core/services/session_import_inbox.dart';
import '../../core/services/session_transfer.dart';
import '../../core/services/session_transfer_platform.dart';
import '../../init.dart' as app;

/// No menu, gesture, or persisted unlock. Only a staged Android file triggers UI.
class StagedSessionTransfer extends StatefulWidget {
  const StagedSessionTransfer(
      {super.key,
      required this.signedIn,
      required this.child,
      this.enabled = true,
      this.findImport = findPendingSessionImport,
      this.findExport = findPendingSessionExport,
      this.serviceFactory = createSessionTransferService});
  final bool signedIn;
  final bool enabled;
  final Widget child;
  final Future<PendingSessionImport?> Function() findImport;
  final Future<PendingSessionExport?> Function() findExport;
  final SessionTransferService Function() serviceFactory;

  @override
  State<StagedSessionTransfer> createState() => _StagedSessionTransferState();
}

class _StagedSessionTransferState extends State<StagedSessionTransfer>
    with WidgetsBindingObserver {
  bool _checking = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void didUpdateWidget(StagedSessionTransfer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((!oldWidget.enabled && widget.enabled) ||
        oldWidget.signedIn != widget.signedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _check());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    if (!mounted || _checking || !widget.enabled) return;
    _checking = true;
    final wasSignedIn = widget.signedIn;
    SessionTransferService? service;
    try {
      final pendingImport = wasSignedIn ? null : await widget.findImport();
      final pendingExport = wasSignedIn ? await widget.findExport() : null;
      if (!mounted ||
          !widget.enabled ||
          widget.signedIn != wasSignedIn ||
          (pendingImport == null && pendingExport == null)) {
        return;
      }
      service = widget.serviceFactory();
      await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => SessionTransferPrompt(
              service: service!,
              pendingImport: pendingImport,
              pendingExport: pendingExport));
    } catch (_) {
      // Bad or inaccessible staging files must not break ordinary sign-in.
      // No path, credential or file content is logged.
    } finally {
      service?.close();
      _checking = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class SessionTransferPrompt extends StatefulWidget {
  const SessionTransferPrompt(
      {super.key,
      required this.service,
      this.pendingImport,
      this.pendingExport})
      : assert((pendingImport == null) != (pendingExport == null));
  final SessionTransferService service;
  final PendingSessionImport? pendingImport;
  final PendingSessionExport? pendingExport;

  @override
  State<SessionTransferPrompt> createState() => _SessionTransferPromptState();
}

class _SessionTransferPromptState extends State<SessionTransferPrompt> {
  final _secret = TextEditingController();
  final _password = TextEditingController();
  final _confirmation = TextEditingController();
  SessionImport? _candidate;
  bool _busy = false;
  bool _finished = false;
  bool _failed = false;
  String? _message;
  bool get _exporting => widget.pendingExport != null;

  Future<void> _prepare() async {
    if (_busy || _finished) return;
    if (!widget.service.acceptsSecret(_secret.text)) {
      setState(() {
        _failed = true;
        _message =
            'Client secret did not match, or app configuration is unavailable.';
        _secret.clear();
      });
      return;
    }
    if (_password.text.runes.length < 12 ||
        _password.text.length > 1024 ||
        (_exporting &&
            (_password.text != _confirmation.text ||
                _password.text == _secret.text))) {
      setState(() {
        _failed = true;
        _message = _exporting
            ? 'Use a separate password of 12–1024 characters, different from the client secret, and enter it identically twice.'
            : 'Enter the file password (12–1024 characters).';
      });
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _message = null;
      _failed = false;
    });
    try {
      if (_exporting) {
        final token = app.token;
        if (token == null) throw StateError('No active session.');
        final bytes = await widget.service.exportSession(
            token: token, password: _password.text, clientSecret: _secret.text);
        if (!mounted) return;
        final complete = await widget.pendingExport!.write(bytes);
        if (!mounted) return;
        _finished = true;
        _failed = !complete;
        _message = complete
            ? 'Encrypted session saved. Pull session-export.webexsession with ADB, then remove the device copy.'
            : 'Export could not finish safely. Check the request and output files before retrying.';
        _secret.clear();
      } else {
        final bytes = await widget.pendingImport!.read();
        if (!mounted) return;
        _candidate = await widget.service.prepareImport(bytes,
            password: _password.text, clientSecret: _secret.text);
      }
    } catch (_) {
      if (!mounted) return;
      _failed = true;
      _message =
          'Could not verify the transfer. Check the password, staged file, app configuration and connection. Expired or revoked sessions require Webex sign-in.';
      _secret.clear();
    } finally {
      if (mounted) {
        _password.clear();
        _confirmation.clear();
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _activate() async {
    final candidate = _candidate;
    if (_busy || candidate == null) return;
    setState(() => _busy = true);
    try {
      await widget.service.activate(candidate, clientSecret: _secret.text);
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _failed = true;
          _candidate = null;
          _secret.clear();
          _message =
              'Could not save this session. The staged file was kept. Verify again or use Webex sign-in.';
        });
      }
      return;
    }
    // Persistence can replace the login subtree and dispose this dialog. Finish
    // successful-import cleanup regardless; cancellation never reaches here.
    var removed = false;
    try {
      removed = await widget.pendingImport!.deleteAfterImport();
    } catch (_) {/* Warn below. */}
    if (!removed) {
      rootScaffoldMessengerKey.currentState?.showSnackBar(const SnackBar(
          content: Text(
              'Session imported, but the staged file could not be removed or was replaced. Remove it manually after checking.')));
    }
    if (mounted) {
      setState(() => _busy = false);
      Navigator.of(context).pop();
    }
  }

  @override
  void dispose() {
    widget.service.close();
    _secret.dispose();
    _password.dispose();
    _confirmation.dispose();
    super.dispose();
  }

  Widget _field(TextEditingController controller, String label) => Padding(
      padding: const EdgeInsets.only(top: 16),
      child: TextField(
          controller: controller,
          decoration: InputDecoration(labelText: label),
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          enableIMEPersonalizedLearning: false,
          readOnly: _busy,
          maxLength: label == 'Client secret' ? 4096 : 1024));

  @override
  Widget build(BuildContext context) => PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text(_exporting
            ? 'ADB session export request'
            : 'ADB staged session import'),
        content: SizedBox(
            width: 440,
            child: SingleChildScrollView(
                child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_candidate case final candidate?) ...[
                  const Text(
                      'Webex verified this account. Import its session on this device?'),
                  const SizedBox(height: 16),
                  SelectableText(candidate.account.label,
                      style: Theme.of(context).textTheme.titleMedium),
                ] else if (!_finished) ...[
                  Text(_exporting
                      ? 'An ADB request file asked to export this account. Anyone with the encrypted file and its password can access your account.'
                      : 'An encrypted session file was staged on this device. It will be deleted only after a verified import is saved successfully.'),
                  _field(_secret, 'Client secret'),
                  _field(_password, 'File password'),
                  if (_exporting)
                    _field(_confirmation, 'Confirm file password'),
                ],
                if (_busy)
                  const Padding(
                      padding: EdgeInsets.only(top: 16),
                      child: LinearProgressIndicator()),
                if (_message != null)
                  Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: Semantics(
                          liveRegion: true,
                          child: Text(_message!,
                              style: TextStyle(
                                  color: _failed
                                      ? Theme.of(context).colorScheme.error
                                      : null)))),
              ],
            ))),
        actions: [
          TextButton(
              onPressed: _busy ? null : () => Navigator.of(context).pop(),
              child: const Text('Close')),
          if (!_finished)
            FilledButton(
                onPressed:
                    _busy ? null : (_candidate == null ? _prepare : _activate),
                child: Text(_candidate != null
                    ? 'Import this account'
                    : _exporting
                        ? 'Export encrypted file'
                        : 'Verify session')),
        ],
      ));
}
