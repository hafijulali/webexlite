import 'settings_issue.dart';

Future<void> recoverSettingsJournal(String directory,
    {int compactAboveBytes = 32 * 1024 * 1024,
    int minReclaimableBytes = 8 * 1024 * 1024,
    bool allowRoutineCompaction = true,
    bool requireExplicitRepair = false}) async {}

enum SettingsRepairAction { trim, trimRetainedArchive, clearUpdateStatus, none }

abstract class SettingsRepairPlan {
  SettingsRepairAction get action;
  SettingsIssue get issue;
}

Future<SettingsRepairPlan> inspectSettingsRepair(String directory,
        {bool compactRollback = false}) async =>
    throw UnsupportedError('Settings repair is unavailable.');

Future<void> applySettingsRepair(String directory, SettingsRepairPlan plan,
        {bool compactRollback = false}) async =>
    throw UnsupportedError('Settings repair is unavailable.');
