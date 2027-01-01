import '../../core/theme/material_compat.dart';
import '../../core/services/settings_issue.dart';
import '../../core/services/startup_failure.dart';
import 'recovery_data_platform_stub.dart'
    if (dart.library.io) 'recovery_data_platform_native.dart'
    show measureAndroidAppFiles, withAndroidRecoveryMaintenance;
import 'recovery_confirmation.dart';
import 'recovery_log.dart';
import '../../core/services/settings_journal_recovery_stub.dart'
    if (dart.library.io) '../../core/services/settings_journal_recovery.dart';

/// No normal app bootstrap, credentials, adapters, or network services.
class SettingsRepairPage extends StatefulWidget {
  const SettingsRepairPage(
      {super.key,
      required this.findDirectory,
      required this.startupFailure,
      required this.recoveryLog,
      this.usePlatformMaintenance = false});

  static Future<void> open(
    BuildContext context, {
    required Future<String> Function() findDirectory,
    required StartupFailure startupFailure,
    required RecoveryLog recoveryLog,
    required bool usePlatformMaintenance,
  }) =>
      Navigator.of(context).push<void>(MaterialPageRoute<void>(
        builder: (_) => SettingsRepairPage(
          findDirectory: findDirectory,
          startupFailure: startupFailure,
          recoveryLog: recoveryLog,
          usePlatformMaintenance: usePlatformMaintenance,
        ),
      ));

  final Future<String> Function() findDirectory;
  final StartupFailure startupFailure;
  final RecoveryLog recoveryLog;
  final bool usePlatformMaintenance;

  @override
  State<SettingsRepairPage> createState() => _SettingsRepairPageState();
}

class _SettingsRepairPageState extends State<SettingsRepairPage> {
  SettingsRepairPlan? _plan;
  SettingsIssue? _issue;
  bool _busy = false;
  bool _applied = false;
  bool _unavailable = false;
  String? _measurement;

  Future<void> _run({SettingsRepairPlan? confirmed}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _issue = null;
      _plan = null;
      _unavailable = false;
    });
    String? directory;
    try {
      final location = directory = await widget.findDirectory();
      if (confirmed == null) {
        final plan = await _withinMaintenance(() => inspectSettingsRepair(
            location,
            compactRollback: widget.usePlatformMaintenance));
        if (mounted) {
          widget.recoveryLog.record(RepairLogEvent.inspected, plan.issue);
          setState(() => _plan = plan);
        }
      } else {
        await _withinMaintenance(() => applySettingsRepair(location, confirmed,
            compactRollback: widget.usePlatformMaintenance));
        if (mounted) {
          widget.recoveryLog.record(
              confirmed.action != SettingsRepairAction.clearUpdateStatus
                  ? RepairLogEvent.journalTrimmed
                  : RepairLogEvent.updateStatusCleared);
          setState(() => _applied = true);
        }
      }
    } on StorageOwnershipFailure {
      if (mounted) {
        const issue =
            SettingsIssue(SettingsStep.writerLock, SettingsReason.writerBusy);
        widget.recoveryLog.record(
            confirmed == null
                ? RepairLogEvent.inspectionBlocked
                : RepairLogEvent.repairBlocked,
            issue);
        setState(() => _issue = issue);
      }
    } on SettingsIssue catch (issue) {
      if (mounted) {
        widget.recoveryLog.record(
            confirmed == null
                ? RepairLogEvent.inspectionBlocked
                : RepairLogEvent.repairBlocked,
            issue);
        setState(() => _issue = issue);
      }
    } catch (_) {
      if (mounted) {
        widget.recoveryLog.record(confirmed == null
            ? RepairLogEvent.inspectionUnavailable
            : RepairLogEvent.repairUnavailable);
        setState(() => _unavailable = true);
      }
    } finally {
      if (directory != null && widget.usePlatformMaintenance) {
        final report = await measureAndroidAppFiles(directory);
        if (mounted && report != null) {
          _measurement = report;
          widget.recoveryLog.recordStorageMeasurement(report);
        }
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<T> _withinMaintenance<T>(Future<T> Function() work) =>
      widget.usePlatformMaintenance
          ? withAndroidRecoveryMaintenance(work)
          : work();

  Future<void> _confirm(
      SettingsRepairPlan plan, String action, String effect) async {
    final confirmed = await confirmRecoveryAction(
      context,
      action: action,
      effect: effect,
    );
    if (confirmed && mounted) await _run(confirmed: plan);
  }

  @override
  Widget build(BuildContext context) {
    final plan = _plan;
    final issue = _issue ?? plan?.issue;
    final clear = plan?.action == SettingsRepairAction.clearUpdateStatus;
    final archive = plan?.action == SettingsRepairAction.trimRetainedArchive;
    final action = clear
        ? 'Clear downloaded update status'
        : archive
            ? 'Trim retained settings backup'
            : 'Trim settings journal';
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('Settings repair')),
        body: SelectionArea(
          child: ListView(
            padding: const EdgeInsets.all(24),
            children: [
              ExpansionTile(
                title: const Text('Details'),
                initiallyExpanded: true,
                children: [
                  if (_measurement case final usage?) Text(usage),
                  if (issue != null) ...[
                    Text(issue.detail),
                    Text(issue.explanation),
                  ] else
                    const Text(
                        'Inspect the settings journal to see repair details.'),
                ],
              ),
              RecoveryLogSection(
                  failure: widget.startupFailure,
                  repairLog: widget.recoveryLog),
              const ExpansionTile(
                title: Text('Recovery Guidance'),
                children: [
                  Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('Inspection takes the exclusive storage lock '
                        'and reads the journal. Changes require confirmation. If protected '
                        'or unclassified files still exceed the limit, use the '
                        'recovery screen to export data.'),
                  ),
                ],
              ),
              if (_busy) const LinearProgressIndicator(),
              if (_unavailable)
                const Text('Could not access the settings repair service.'),
              if (_applied)
                const Text(
                    'Repair completed. A rollback copy was retained. Close recovery and launch WebexLite normally.'),
              if (!_applied)
                OutlinedButton(
                    onPressed: _busy ? null : () => _run(),
                    child: const Text('Inspect settings journal')),
              if (plan != null && plan.action != SettingsRepairAction.none)
                FilledButton(
                  onPressed: _busy
                      ? null
                      : () => _confirm(
                          plan,
                          action,
                          clear
                              ? 'This clears only the status for a downloaded app update. '
                                  'You may need to download that update again. '
                                  'All other saved entries and the original journal are kept.'
                              : archive
                                  ? 'This removes obsolete frames from the retained backup. Every entry in that backup stays intact. Your current settings are kept.'
                                  : widget.usePlatformMaintenance
                                      ? 'This removes obsolete frames. Every live entry is kept in both the repaired journal and its rollback copy. Existing backups are kept.'
                                      : 'This removes obsolete frames. Every live entry and '
                                          'a copy of the original journal are kept.'),
                  child: Text(action),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
