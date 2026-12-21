enum SettingsStep {
  authority,
  journalScan,
  admission,
  stagedWrite,
  stagedValidation,
  stagedHiveOpen,
  finalHiveOpen,
  archive,
  publish,
  writerLock,
  restoreFence,
}

enum SettingsReason {
  noPrimary,
  ambiguousCompanion,
  malformedFrame,
  truncatedFrame,
  checksum,
  journalLimit,
  liveLimit,
  recordLimit,
  valueEncoding,
  trimRequired,
  rebuildableEntry,
  hiveDecode,
  storageIo,
  writerBusy,
  pendingRestore,
  changedSinceInspection,
  noRepairRequired,
  archiveTrimRequired,
  stagingSpace,
}

/// Only fixed labels and bounded counts can cross the recovery process boundary.
class SettingsIssue extends FormatException {
  const SettingsIssue(this.step, this.reason,
      {int? offset, this.bytes, this.limit})
      : super('Settings journal recovery was blocked.', null, offset);

  final SettingsStep step;
  final SettingsReason reason;
  final int? bytes;
  final int? limit;

  String get detail => [
        reason == SettingsReason.archiveTrimRequired
            ? 'Store: retained settings backup'
            : 'Store: settings.hive',
        'Step: ${step.name}',
        'Reason: ${reason.name}',
        if (offset != null) 'Frame offset: $offset bytes',
        if (bytes != null) 'Measured: $bytes bytes',
        if (limit != null) 'Limit: $limit bytes',
        if (reason == SettingsReason.rebuildableEntry)
          'Entry: downloaded app update status',
      ].join('\n');

  String get explanation => switch (reason) {
        SettingsReason.noPrimary =>
          'The primary journal is missing. An old copy cannot establish the latest settings.',
        SettingsReason.ambiguousCompanion =>
          'Both journal files exist. Their contents alone cannot establish which represents the latest settings.',
        SettingsReason.checksum ||
        SettingsReason.truncatedFrame ||
        SettingsReason.malformedFrame =>
          'Journal integrity could not be verified. The failed frame cannot safely be assigned to an entry.',
        SettingsReason.liveLimit ||
        SettingsReason.recordLimit =>
          'Current saved data exceeds a safety limit. Removing obsolete frames alone cannot fix this.',
        SettingsReason.writerBusy =>
          'Another process holds the storage lock. Close it and retry inspection.',
        SettingsReason.pendingRestore =>
          'Backup restore is pending or its state could not be verified. Repair is blocked.',
        SettingsReason.changedSinceInspection =>
          'Settings changed after inspection. Inspect again before making changes.',
        SettingsReason.trimRequired =>
          'The journal may contain obsolete frames that can be removed without deleting saved entries. Inspect it to verify.',
        SettingsReason.rebuildableEntry =>
          'The saved status for a downloaded app update failed entry validation. Inspection verifies the other entries before offering to clear it.',
        SettingsReason.archiveTrimRequired =>
          'The retained backup can be compacted without changing the settings it contains.',
        SettingsReason.stagingSpace =>
          'Android could not allocate staging space. The journal was preserved.',
        SettingsReason.noRepairRequired =>
          'No safe trim or isolated entry repair is available for this journal.',
        _ =>
          'The saved data was preserved. This failure does not identify an entry that can safely be cleared.',
      };

  String encode() =>
      '${step.name}/${reason.name}/${offset ?? -1}/${bytes ?? -1}/${limit ?? -1}';

  static SettingsIssue? decode(List<String> parts) {
    if (parts.length != 5) return null;
    final steps = SettingsStep.values.where((s) => s.name == parts[0]);
    final reasons = SettingsReason.values.where((r) => r.name == parts[1]);
    if (steps.isEmpty || reasons.isEmpty) return null;
    final numbers = parts.skip(2).map(int.tryParse).toList();
    if (numbers.any((n) => n == null || n < -1 || n > (1 << 40))) {
      return null;
    }
    int? value(int i) => numbers[i] == -1 ? null : numbers[i];
    return SettingsIssue(steps.first, reasons.first,
        offset: value(0), bytes: value(1), limit: value(2));
  }
}
