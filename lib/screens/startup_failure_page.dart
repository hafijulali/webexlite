import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:packer/utils/package_utils.dart'
    show getAppVersion, getAppBuildNumber;

import '../core/services/startup_failure.dart';
import 'recovery_log.dart';

class StartupFailureApp extends StatefulWidget {
  const StartupFailureApp({
    super.key,
    required this.failure,
    this.onRetry,
    this.onExit,
    this.onReset,
    this.onClearDownloadedCache,
    this.onImportBackup,
    this.onExportBackup,
    this.backupUnavailableGuidance,
    this.readOnlyRecovery = false,
    this.recoveryBuildLabel,
    this.openSettingsRepair,
    this.openManageStorage,
    this.openImportData,
    this.openExportData,
    this.initialRecoveryPage,
    this.openReadOnlyOnline,
    required this.reopenGuidance,
    this.manualRecoveryGuidance = 'Preserve a backup and capture Details before '
        'resetting local data. Reset removes saved accounts and unsent drafts.',
    this.loadBuildLabel,
  });

  final StartupFailure failure;
  final Future<void> Function()? onRetry;
  final Future<void> Function()? onExit;
  final Future<void> Function()? onReset;
  final Future<void> Function()? onClearDownloadedCache;
  final Future<void> Function(BuildContext)? onImportBackup;
  final Future<void> Function(BuildContext)? onExportBackup;
  final String? backupUnavailableGuidance;
  final bool readOnlyRecovery;
  final String? recoveryBuildLabel;
  final void Function(BuildContext, RecoveryLog)? openSettingsRepair;
  final void Function(BuildContext, RecoveryLog)? openManageStorage;
  final void Function(BuildContext)? openImportData;
  final void Function(BuildContext)? openExportData;
  final void Function(BuildContext)? initialRecoveryPage;
  final void Function(BuildContext)? openReadOnlyOnline;
  final String reopenGuidance;
  final String manualRecoveryGuidance;
  final Future<String> Function()? loadBuildLabel;

  @override
  State<StartupFailureApp> createState() => _StartupFailureAppState();
}

class _StartupFailureAppState extends State<StartupFailureApp> {
  final _repairLog = RecoveryLog();
  bool _busy = false;
  bool _didLaunchInitialRecoveryPage = false;
  String _build = 'unavailable';
  String? _notice;

  @override
  void initState() {
    super.initState();
    if (!widget.readOnlyRecovery) _loadBuild();
  }

  @override
  void dispose() {
    _repairLog.dispose();
    super.dispose();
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

  String get _details {
    final mode = kReleaseMode
        ? 'release'
        : kProfileMode
            ? 'profile'
            : 'debug';
    final build = widget.readOnlyRecovery
        ? widget.recoveryBuildLabel ?? 'unavailable'
        : _build;
    return [
      if (!widget.readOnlyRecovery) widget.failure.displayDiagnostic,
      'Version: $build',
      'Mode: $mode',
    ].join('\n');
  }

  Future<void> _run(Future<void> Function() action, String notice) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _notice = null;
    });
    try {
      await action();
      if (mounted && notice.isNotEmpty) setState(() => _notice = notice);
    } catch (error) {
      if (mounted) {
        setState(() => _notice = 'Could not complete this action. '
            '${StartupFailure.capture(StartupPhase.bootstrap, error).displayDiagnostic}');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmCacheClear(BuildContext context) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear downloaded chats?'),
        content: const Text('WebexLite will reopen without this account’s '
            'downloaded spaces and messages. They will reload when connected. '
            'Saved accounts, settings and drafts are kept.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Clear downloaded chats')),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await _run(widget.onClearDownloadedCache!,
          'Reopen WebexLite to clear downloaded chats.');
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
  Widget build(BuildContext context) {
    final readOnly = widget.readOnlyRecovery;
    return MaterialApp(
      debugShowCheckedModeBanner: kDebugMode,
      home: readOnly ? null : Builder(builder: _buildScreen),
      routes: readOnly ? {'/': _buildScreen} : const {},
      // Android passes diagnostics through its entry route. Consume those in
      // main and build just one root page, even when the host specifies a path.
      onGenerateInitialRoutes: readOnly
          ? (_) => [
                MaterialPageRoute<void>(
                    settings: const RouteSettings(name: '/'),
                    builder: _buildScreen),
              ]
          : null,
    );
  }

  Widget _buildScreen(BuildContext context) {
    if (!_didLaunchInitialRecoveryPage && widget.initialRecoveryPage != null) {
      _didLaunchInitialRecoveryPage = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) widget.initialRecoveryPage!(context);
      });
    }
    return Scaffold(
        body: SafeArea(
            child: Center(
                child: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(
                widget.readOnlyRecovery
                    ? Icons.shield_outlined
                    : Icons.error_outline,
                size: 40),
            const SizedBox(height: 16),
            Text(
                widget.readOnlyRecovery
                    ? 'Read-only recovery'
                    : 'WebexLite could not start safely',
                style: Theme.of(context).textTheme.titleLarge,
                textAlign: TextAlign.center),
            const SizedBox(height: 12),
            Text(
                widget.readOnlyRecovery
                    ? 'This recovery screen has not opened or read your local '
                        'databases. Chat and sign-in are unavailable here.'
                    : widget.failure.phase == StartupPhase.bootstrap
                        ? 'An unexpected error interrupted startup.'
                        : widget.failure.message,
                textAlign: TextAlign.center),
            const SizedBox(height: 8),
            if (widget.readOnlyRecovery && widget.failure.hasDiagnostic)
              const Text(
                  'WebexLite opened recovery after a failure. '
                  'See Logs for details.',
                  textAlign: TextAlign.center),
            if (!widget.readOnlyRecovery &&
                widget.failure.settingsIssue != null)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(widget.failure.settingsIssue!.explanation,
                      textAlign: TextAlign.center)),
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
                  if (widget.openImportData != null)
                    OutlinedButton(
                      onPressed: () => widget.openImportData!(context),
                      child: const Text('Import data'),
                    ),
                  if (widget.openExportData != null)
                    OutlinedButton(
                      onPressed: () => widget.openExportData!(context),
                      child: const Text('Export data'),
                    ),
                  if (widget.openReadOnlyOnline != null)
                    OutlinedButton(
                      onPressed: () => widget.openReadOnlyOnline!(context),
                      child: const Text('Read-only online'),
                    ),
                  if (widget.openSettingsRepair != null)
                    OutlinedButton(
                        onPressed: () =>
                            widget.openSettingsRepair!(context, _repairLog),
                        child: const Text('Enter settings repair')),
                  if (widget.onRetry != null)
                    OutlinedButton(
                        onPressed:
                            _busy ? null : () => _run(widget.onRetry!, ''),
                        child: const Text('Retry')),
                  if (!widget.readOnlyRecovery || widget.onExit != null)
                    FilledButton(
                        onPressed: _busy || widget.onExit == null
                            ? null
                            : () => _run(widget.onExit!, widget.reopenGuidance),
                        child: Text(widget.readOnlyRecovery
                            ? 'Close recovery'
                            : 'Exit')),
                  if (widget.onClearDownloadedCache != null)
                    OutlinedButton(
                        onPressed:
                            _busy ? null : () => _confirmCacheClear(context),
                        child: const Text('Clear downloaded chats')),
                  if (widget.onReset != null)
                    TextButton(
                        onPressed: _busy ? null : () => _confirmReset(context),
                        child: const Text('Reset local data')),
                  if (widget.onImportBackup != null)
                    OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () =>
                                _run(() => widget.onImportBackup!(context), ''),
                        child: const Text('Import backup')),
                  if (widget.onExportBackup != null)
                    OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () =>
                                _run(() => widget.onExportBackup!(context), ''),
                        child: const Text('Export backup')),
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
            RecoveryLogSection(failure: widget.failure, repairLog: _repairLog),
            ExpansionTile(
              title: const Text('Recovery Guidance'),
              initiallyExpanded: widget.openManageStorage != null,
              children: [
                Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(widget.manualRecoveryGuidance)),
                if (widget.openManageStorage != null)
                  OutlinedButton(
                    onPressed: () =>
                        widget.openManageStorage!(context, _repairLog),
                    child: const Text('Manage storage'),
                  ),
              ],
            ),
            if (widget.backupUnavailableGuidance != null)
              Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(widget.backupUnavailableGuidance!,
                      textAlign: TextAlign.center)),
          ])),
    ))));
  }
}
