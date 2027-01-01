import '../../core/theme/material_compat.dart';

import '../../core/services/settings_issue.dart';
import '../../core/services/startup_failure.dart';

enum RepairLogEvent {
  inspected('Settings repair inspection completed.'),
  inspectionBlocked('Settings repair inspection was blocked.'),
  inspectionUnavailable('Settings repair inspection is unavailable.'),
  repairBlocked('Settings repair was blocked.'),
  repairUnavailable('Settings repair could not be completed.'),
  journalTrimmed('Settings journal trimmed. A rollback copy was retained.'),
  updateStatusCleared(
      'Downloaded update status cleared. The original was retained.');

  const RepairLogEvent(this.label);
  final String label;
}

/// Only typed repair results enter this short session-local log.
class RecoveryLog extends ValueNotifier<List<String>> {
  RecoveryLog() : super(const []);

  static const _limit = 6;

  void record(RepairLogEvent event, [SettingsIssue? issue]) {
    final entry =
        issue == null ? event.label : '${event.label}\n${issue.detail}';
    _append(entry);
  }

  void recordStorageMeasurement(String measurement) => _append(measurement);

  void _append(String entry) {
    value = List.unmodifiable([
      ...value.skip(value.length >= _limit ? 1 : 0),
      entry,
    ]);
  }
}

class RecoveryLogSection extends StatelessWidget {
  const RecoveryLogSection(
      {super.key, required this.failure, required this.repairLog});

  final StartupFailure failure;
  final RecoveryLog repairLog;

  @override
  Widget build(BuildContext context) => ExpansionTile(
        title: const Text('Logs'),
        initiallyExpanded: true,
        expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: ValueListenableBuilder<List<String>>(
              valueListenable: repairLog,
              builder: (context, repairs, child) {
                final logs = [
                  ...failure.breadcrumbs.map((item) => item.label),
                  if (failure.observedSettingsBytes case final bytes?)
                    'Observed settings journal size: $bytes bytes.',
                  if (failure.hasDiagnostic) failure.displayDiagnostic,
                  if (failure.settingsIssue case final issue?)
                    issue.explanation,
                  ...repairs,
                ];
                if (logs.isEmpty) return const Text('No diagnostics recorded.');
                return SelectableText(logs.join('\n\n'));
              },
            ),
          ),
        ],
      );
}
