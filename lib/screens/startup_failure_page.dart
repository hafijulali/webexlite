import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:packer/utils/package_utils.dart'
    show getAppVersion, getAppBuildNumber;

import '../core/services/startup_failure.dart';

class StartupFailureApp extends StatefulWidget {
  const StartupFailureApp({
    super.key,
    required this.failure,
    this.onRetry,
    this.onExit,
    this.onReset,
    required this.reopenGuidance,
    this.manualRecoveryGuidance = 'Preserve a backup and capture Details before '
        'resetting local data. Reset removes saved accounts and unsent drafts.',
    this.loadBuildLabel,
  });

  final StartupFailure failure;
  final Future<void> Function()? onRetry;
  final Future<void> Function()? onExit;
  final Future<void> Function()? onReset;
  final String reopenGuidance;
  final String manualRecoveryGuidance;
  final Future<String> Function()? loadBuildLabel;

  @override
  State<StartupFailureApp> createState() => _StartupFailureAppState();
}

class _StartupFailureAppState extends State<StartupFailureApp> {
  bool _busy = false;
  String _build = 'unavailable';
  String? _notice;

  @override
  void initState() {
    super.initState();
    _loadBuild();
  }

  Future<void> _loadBuild() async {
    try {
      final String label;
      if (widget.loadBuildLabel != null) {
        label = await widget.loadBuildLabel!();
      } else {
        label = '${await getAppVersion()}+${await getAppBuildNumber()}';
      }
      if (mounted && RegExp(r'^[a-zA-Z0-9.+_-]{1,80}$').hasMatch(label)) {
        setState(() => _build = label);
      }
    } catch (_) {
      // Missing platform/build metadata must not hide recovery controls.
    }
  }

  String get _details => '${widget.failure.diagnostic}\nVersion: $_build\n'
      'Mode: ${kReleaseMode ? "release" : kProfileMode ? "profile" : "debug"}';

  Future<void> _run(Future<void> Function() action, String notice) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
      if (mounted) setState(() => _notice = notice);
    } catch (error) {
      if (mounted) {
        setState(() => _notice = 'Could not complete this action. '
            '${StartupFailure.capture(StartupPhase.bootstrap, error).diagnostic}');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmReset(BuildContext context) async {
    var typed = '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
                title: const Text('Reset local data?'),
                content: SingleChildScrollView(
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                      const Text(
                          'This removes all saved accounts and credentials, '
                          'unsent drafts, sections, cached messages and settings from '
                          'this Android app. You must sign in again. Unsaved local '
                          'data cannot be recovered without a separate backup. '
                          'Messages stored on Webex are not deleted.\n\n'
                          'Type RESET to confirm.'),
                      const SizedBox(height: 12),
                      TextField(
                          autofocus: true,
                          decoration:
                              const InputDecoration(labelText: 'Confirmation'),
                          onChanged: (value) => update(() => typed = value)),
                    ])),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: const Text('Cancel')),
                  FilledButton(
                      onPressed: typed == 'RESET'
                          ? () => Navigator.pop(context, true)
                          : null,
                      child: const Text('Reset local data')),
                ],
              )),
    );
    if (confirmed == true && mounted && widget.onReset != null) {
      await _run(widget.onReset!,
          'Reset requested. Reopen WebexLite and sign in again.');
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: kDebugMode,
        home: Builder(
          builder: (context) => Scaffold(
              body: SafeArea(
                  child: Center(
                      child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.error_outline, size: 40),
                  const SizedBox(height: 16),
                  Text('WebexLite could not start safely',
                      style: Theme.of(context).textTheme.titleLarge,
                      textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                  Text(
                      widget.failure.phase == StartupPhase.bootstrap
                          ? 'An unexpected error interrupted startup.'
                          : widget.failure.message,
                      textAlign: TextAlign.center),
                  const SizedBox(height: 8),
                  const Text('Your local data has not been reset.',
                      textAlign: TextAlign.center),
                  const SizedBox(height: 8),
                  Text(widget.reopenGuidance, textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  Wrap(
                      spacing: 12,
                      runSpacing: 12,
                      alignment: WrapAlignment.center,
                      children: [
                        if (widget.onRetry != null)
                          OutlinedButton(
                              onPressed: _busy
                                  ? null
                                  : () => _run(widget.onRetry!, ''),
                              child: const Text('Retry')),
                        FilledButton(
                            onPressed: _busy || widget.onExit == null
                                ? null
                                : () =>
                                    _run(widget.onExit!, widget.reopenGuidance),
                            child: const Text('Exit')),
                        if (widget.onReset != null)
                          TextButton(
                              onPressed:
                                  _busy ? null : () => _confirmReset(context),
                              child: const Text('Reset local data')),
                      ]),
                  if (_busy)
                    const Padding(
                        padding: EdgeInsets.all(16),
                        child: CircularProgressIndicator()),
                  if (_notice != null)
                    Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(_notice!, textAlign: TextAlign.center)),
                  ExpansionTile(title: const Text('Details'), children: [
                    Padding(
                        padding: const EdgeInsets.all(12),
                        child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: SelectableText(_details)),
                              IconButton(
                                  tooltip: 'Copy details',
                                  icon: const Icon(Icons.copy),
                                  onPressed: () => _run(
                                      () => Clipboard.setData(
                                          ClipboardData(text: _details)),
                                      'Details copied.')),
                            ])),
                  ]),
                  ExpansionTile(
                    title: const Text('Recovery guidance'),
                    children: [
                      Padding(
                          padding: const EdgeInsets.all(12),
                          child: Text(widget.manualRecoveryGuidance))
                    ],
                  ),
                ])),
          )))),
        ),
      );
}
