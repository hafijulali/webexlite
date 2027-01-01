import '../../core/theme/material_compat.dart';

import '../../core/services/android_storage_budget.dart';
import '../../core/services/startup_failure.dart';
import 'recovery_log.dart';

typedef RecoveryStorageOperations = ({
  Future<AndroidStorageUsage> Function() inspect,
  Future<AndroidStorageReclaim> Function(AndroidStorageUsage) reclaim,
});

class RecoveryStoragePage extends StatefulWidget {
  const RecoveryStoragePage({
    super.key,
    required this.operations,
    required this.log,
    this.openRepair,
  });

  final RecoveryStorageOperations operations;
  final RecoveryLog log;
  final Future<void> Function()? openRepair;

  @override
  State<RecoveryStoragePage> createState() => _RecoveryStoragePageState();
}

class _RecoveryStoragePageState extends State<RecoveryStoragePage> {
  AndroidStorageUsage? _usage;
  String? _outcome;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _measure({bool afterRepair = false}) async {
    final before = _usage;
    try {
      final after = await widget.operations.inspect();
      if (!mounted) return;
      _usage = after;
      if (afterRepair && before != null) {
        _record(_comparison(before, after));
      }
    } catch (_) {
      if (!mounted) return;
      _usage = null;
      _record('Could not measure app files. Storage may be inaccessible.');
    }
  }

  Future<void> _refresh() async {
    setState(() => _busy = true);
    await _measure();
    if (mounted) setState(() => _busy = false);
  }

  void _record(String outcome) {
    _outcome = outcome;
    widget.log.recordStorageMeasurement(outcome);
  }

  String _comparison(AndroidStorageUsage before, AndroidStorageUsage after) {
    final measured =
        'Before: ${before.total} bytes. After: ${after.total} bytes. '
        'Backups, rollback and staged data: ${after.retained} bytes.';
    if (before.partial || after.partial) {
      return '$measured Net change is unavailable because a scan was partial.';
    }
    final net = before.total - after.total;
    return net < 0
        ? '$measured App files grew by ${-net} bytes.'
        : '$measured Net bytes freed: $net.';
  }

  Future<void> _reclaim(AndroidStorageUsage usage) async {
    final partial = usage.partialInstallerCount;
    final completed = usage.candidateCount - partial;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Remove old app update files?'),
        content: Text([
          if (completed > 0) 'Downloaded installers: $completed.',
          if (partial > 0) 'Incomplete installer downloads: $partial.',
          'Estimated reclaimable: ${usage.reclaimable} bytes. '
              'WebexLite can download these again. Saved data and backups are kept.',
        ].join('\n')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Remove update files')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final result = await widget.operations.reclaim(usage);
      if (!mounted) return;
      _usage = result.after;
      _record('${_comparison(result.before, result.after)} '
          'Files removed: ${result.removed}. Skipped: ${result.skipped}.'
          '${result.skipped > 0 ? " Some update files had changed or could not be removed." : ""}');
    } on StorageOwnershipFailure catch (error) {
      if (!mounted) return;
      await _measure();
      if (!mounted) return;
      final after = _usage;
      _record([
        error.conflict
            ? 'Storage is busy. Close the other WebexLite instance and retry.'
            : 'The storage lock was unavailable.',
        'No files were removed. Skipped: ${usage.candidateCount}.',
        if (after != null && !usage.partial && !after.partial)
          'Measured before: ${usage.total} bytes. After: ${after.total} bytes.',
      ].join(' '));
    } catch (_) {
      if (!mounted) return;
      _record('Storage cleanup stopped. Refresh to check the current total.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _repair() async {
    setState(() => _busy = true);
    try {
      await _measure();
      if (!mounted) return;
      await widget.openRepair!();
      if (mounted) await _measure(afterRepair: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final usage = _usage;
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(title: const Text('Storage')),
        body: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (_busy) const LinearProgressIndicator(),
            if (usage != null) ...[
              Text(
                  '${usage.partial ? "Partially measured app files" : "Measured app files"}: '
                  '${usage.total} bytes',
                  style: Theme.of(context).textTheme.titleLarge),
              const Text('File sizes across accounts. Android’s total also '
                  'includes installed app and runtime overhead.'),
              if (usage.partial)
                const Text('Some locations could not be scanned or the scan '
                    'limit was reached. This total is incomplete and cleanup is unavailable.'),
              for (final item in usage.breakdown.entries)
                Text('${item.key}: ${item.value} bytes'),
              if (usage.stores.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text('Database sizes across accounts'),
                const Text('Profile folders are grouped together. This scan '
                    'cannot tell which profile is active.'),
                for (final item in usage.stores.entries)
                  Text('${item.key}: ${item.value} bytes'),
              ],
              const SizedBox(height: 12),
              Text('Estimated reclaimable: ${usage.reclaimable} bytes'),
              if (usage.candidateCount > 0)
                Text('Old app update files: ${usage.candidateCount}'),
              Text(
                  'Kept by this cleanup: ${usage.total - usage.reclaimable} bytes'),
            ],
            if (_outcome != null) ...[
              const SizedBox(height: 12),
              SelectableText(_outcome!),
            ],
            OutlinedButton(
              onPressed: _busy ? null : _refresh,
              child: const Text('Refresh measurement'),
            ),
            OutlinedButton(
              onPressed: _busy ||
                      usage == null ||
                      usage.partial ||
                      usage.candidateCount == 0
                  ? null
                  : () => _reclaim(usage),
              child: const Text('Free up space'),
            ),
            if (widget.openRepair != null)
              OutlinedButton(
                onPressed: _busy ? null : _repair,
                child: const Text('Enter settings repair'),
              ),
          ],
        ),
      ),
    );
  }
}
