import 'package:flutter/foundation.dart';
import '../../core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:packer/utils/package_utils.dart'
    show getAppVersion, getAppBuildNumber;

import '../../core/services/startup_failure.dart';
import '../../core/theme/app_theme.dart';
import '../../core/services/app_file_logger.dart';
import 'recovery_confirmation.dart';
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
    final confirmed = await confirmRecoveryAction(
      context,
      action: 'Reset local data',
      effect: 'This removes saved accounts, credentials, drafts, cached '
          'messages, and settings from this device. You will need to sign in '
          'again. Messages stored on Webex are kept.',
      requiredText: 'RESET',
    );
    if (confirmed && mounted && widget.onReset != null) {
      await _run(widget.onReset!,
          'Reset requested. Reopen WebexLite and sign in again.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final readOnly = widget.readOnlyRecovery;
    return MaterialApp(
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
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
    final colors = Theme.of(context).colorScheme;
    final signIn = widget.openReadOnlyOnline;
    final import = widget.openImportData;
    final export = widget.openExportData;
    final reset = widget.onReset;
    Widget action(String label, VoidCallback? onPressed, {Color? color}) =>
        OutlinedButton(
          style: color == null
              ? null
              : OutlinedButton.styleFrom(foregroundColor: color),
          onPressed: _busy ? null : onPressed,
          child: Text(label),
        );
    return Scaffold(
      backgroundColor: colors.scrim.withValues(alpha: .75),
      body: SafeArea(
        child: Center(
          child: Dialog(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(Icons.error_outline,
                              color: colors.primary, size: 32),
                          const SizedBox(width: 12),
                          Expanded(
                              child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                Text(
                                    widget.readOnlyRecovery
                                        ? 'Read-only recovery'
                                        : 'WebexLite could not start safely',
                                    style:
                                        Theme.of(context).textTheme.titleLarge),
                                const SizedBox(height: 4),
                                Text(widget.failure.message),
                              ])),
                        ]),
                    const SizedBox(height: 20),
                    LayoutBuilder(builder: (context, constraints) {
                      final width = constraints.maxWidth;
                      final buttonWidth =
                          width < 330 ? width : (width - 12) / 2;
                      return Wrap(spacing: 12, runSpacing: 12, children: [
                        SizedBox(
                            width: buttonWidth,
                            child: action(
                                'Import database',
                                import != null
                                    ? () => import(context)
                                    : widget.onImportBackup == null
                                        ? null
                                        : () => _run(
                                            () =>
                                                widget.onImportBackup!(context),
                                            ''))),
                        SizedBox(
                            width: buttonWidth,
                            child: action(
                                'Export database',
                                export != null
                                    ? () => export(context)
                                    : widget.onExportBackup == null
                                        ? null
                                        : () => _run(
                                            () =>
                                                widget.onExportBackup!(context),
                                            ''))),
                        SizedBox(
                            width: buttonWidth,
                            child: action(
                                'Reset local data',
                                reset == null
                                    ? null
                                    : () => _confirmReset(context),
                                color: colors.error)),
                        SizedBox(
                            width: buttonWidth,
                            child: action(
                                'Export logs',
                                () => _run(() async {
                                      final result = await AppFileLogger(
                                              debugEnabled: () => false)
                                          .exportLogs();
                                      if (mounted) {
                                        setState(() => _notice = result);
                                      }
                                    }, ''))),
                      ]);
                    }),
                    if (_busy) const LinearProgressIndicator(),
                    if (_notice case final notice?)
                      Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(notice)),
                    const SizedBox(height: 12),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      shape: const Border(
                          top: BorderSide(color: Colors.transparent)),
                      collapsedShape: const Border(),
                      title: const Text('Details and logs'),
                      expandedCrossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ValueListenableBuilder<List<String>>(
                          valueListenable: _repairLog,
                          builder: (context, repairs, _) {
                            final details = [
                              _details,
                              if (widget.readOnlyRecovery &&
                                  widget.failure.hasDiagnostic)
                                widget.failure.displayDiagnostic,
                              ...widget.failure.breadcrumbs
                                  .map((item) => item.label),
                              if (widget.failure.observedSettingsBytes
                                  case final bytes?)
                                'Observed settings journal size: $bytes bytes.',
                              if (widget.failure.settingsIssue
                                  case final issue?)
                                issue.explanation,
                              ...repairs,
                            ].join('\n\n');
                            return Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SelectableText(details),
                                  TextButton(
                                      onPressed: _busy
                                          ? null
                                          : () => _run(
                                              () => Clipboard.setData(
                                                  ClipboardData(text: details)),
                                              'Diagnostics copied.'),
                                      child: const Text('Copy diagnostics')),
                                ]);
                          },
                        ),
                        Text(widget.reopenGuidance),
                        Text(widget.manualRecoveryGuidance),
                        if (widget.backupUnavailableGuidance
                            case final guidance?)
                          Text(guidance),
                        if (widget.openManageStorage != null)
                          action(
                              'Manage storage',
                              () => widget.openManageStorage!(
                                  context, _repairLog)),
                        if (widget.openSettingsRepair != null)
                          action(
                              'Enter settings repair',
                              () => widget.openSettingsRepair!(
                                  context, _repairLog)),
                        if (widget.onClearDownloadedCache != null)
                          action('Clear downloaded chats',
                              () => _confirmCacheClear(context)),
                      ],
                    ),
                    const Divider(),
                    LayoutBuilder(builder: (context, constraints) {
                      final filledStyle = FilledButtonTheme.of(context).style;
                      final outlineStyle = OutlinedButton.styleFrom(
                        minimumSize: const Size(44, 48),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10)),
                      ).copyWith(padding: filledStyle?.padding);
                      final exitLabel =
                          widget.readOnlyRecovery ? 'Close recovery' : 'Exit';
                      final onExit = _busy || widget.onExit == null
                          ? null
                          : () => _run(widget.onExit!, widget.reopenGuidance);
                      final exit = signIn == null && widget.onRetry == null
                          ? FilledButton(
                              onPressed: onExit, child: Text(exitLabel))
                          : OutlinedButton(
                              style: outlineStyle,
                              onPressed: onExit,
                              child: Text(exitLabel),
                            );
                      final trailing = Wrap(
                        alignment: WrapAlignment.end,
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          OutlinedButton(
                            style: outlineStyle,
                            onPressed: _busy || widget.onRetry == null
                                ? null
                                : () => _run(widget.onRetry!, ''),
                            child: const Text('Retry'),
                          ),
                          FilledButton(
                            onPressed: _busy || signIn == null
                                ? null
                                : () => signIn(context),
                            child: const Text('Sign in again'),
                          ),
                        ],
                      );
                      if (constraints.maxWidth < 340 ||
                          MediaQuery.textScalerOf(context).scale(16) > 20) {
                        return Column(children: [
                          Align(alignment: Alignment.centerLeft, child: exit),
                          const SizedBox(height: 8),
                          Align(
                              alignment: Alignment.centerRight,
                              child: trailing),
                        ]);
                      }
                      return Row(children: [
                        exit,
                        const SizedBox(width: 12),
                        Expanded(
                          child: Align(
                              alignment: Alignment.centerRight,
                              child: trailing),
                        ),
                      ]);
                    }),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
