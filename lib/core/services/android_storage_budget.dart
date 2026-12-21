import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

import 'database_capacity.dart';

/// Leave room for install footprint, ART, OS files and uninstrumented platform
/// code. These limits apply to measured app-owned files and peak reservations.
const androidTotalStorageTarget = 1000000000;
AndroidStorageBudget? androidStorageBudget;

Future<AndroidStorageBudget?> androidBudgetFor(String documents) async {
  if (!Platform.isAndroid) return null;
  final cache = await getTemporaryDirectory();
  final external = await getExternalStorageDirectory();
  return AndroidStorageBudget([
    path.dirname(documents),
    path.dirname(cache.path),
    if (external != null) external.path,
  ], updateDirectory: path.join(cache.path, 'updates'));
}

typedef _UpdateFile = ({
  String path,
  DateTime modified,
  DateTime changed,
  int bytes
});

class AndroidStorageUsage {
  const AndroidStorageUsage(this.breakdown, this.stores, this._candidates,
      {required this.partial});

  final Map<String, int> breakdown;
  final Map<String, int> stores;
  final List<_UpdateFile> _candidates;
  final bool partial;

  int get total => breakdown.values.fold(0, (sum, bytes) => sum + bytes);
  int get retained => breakdown['Backups, rollback and staged data'] ?? 0;
  int get journals =>
      (breakdown['Database files'] ?? 0) +
      (breakdown['Downloaded messages and history'] ?? 0) +
      (breakdown['Downloaded media'] ?? 0);
  int get updates => breakdown['Downloaded app installers'] ?? 0;
  int get other => total - retained - journals - updates;
  int get reclaimable => _candidates.fold(0, (sum, file) => sum + file.bytes);
  int get candidateCount => _candidates.length;
  int get partialInstallerCount =>
      _candidates.where((file) => file.path.endsWith('.part')).length;

  String get diagnostic =>
      'Android app files measuredBytes=$total databaseBytes=$journals '
      'retainedAndStagedBytes=$retained updateBytes=$updates otherBytes=$other'
      '${partial ? " partialScan=true" : ""}';
}

class AndroidStorageReclaim {
  const AndroidStorageReclaim(
      this.before, this.after, this.removed, this.skipped);

  final AndroidStorageUsage before;
  final AndroidStorageUsage after;
  final int removed;
  final int skipped;

  int? get netFreed =>
      before.partial || after.partial ? null : before.total - after.total;
}

class AndroidStorageLimit implements Exception {
  const AndroidStorageLimit(this.description);
  final String description;

  @override
  String toString() => description;
}

class AndroidStorageBudget {
  AndroidStorageBudget(List<String> roots,
      {this.updateDirectory,
      this.limit = 850000000,
      this.highWater = 700000000})
      : roots = _disjointRoots(roots);

  final List<String> roots;
  final String? updateDirectory;
  final int limit;
  final int highWater;
  Future<void> _tail = Future.value();
  final _age = Stopwatch()..start();
  int _scannedAt = -60000;
  bool _hasMeasurement = false;
  int _charged = 0;
  int _pending = 0;
  int _inFlight = 0;
  AndroidStorageUsage? _usage;

  static final _updateName = RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\.apk(?:\.part)?$');

  static List<String> _disjointRoots(List<String> inputs) {
    final sorted = inputs.map(path.normalize).toSet().toList()
      ..sort((a, b) => a.length.compareTo(b.length));
    final result = <String>[];
    for (final dir in sorted) {
      if (!result.any((root) => path.isWithin(root, dir))) result.add(dir);
    }
    return result;
  }

  Future<AndroidStorageUsage> inspect() {
    final roots = this.roots;
    final updates = updateDirectory;
    return Isolate.run(() => _measure(roots, updates));
  }

  static String? _store(List<String> parts) {
    final segments = parts.indexOf('history-segments-v1');
    final name = parts.last;
    if (segments != -1 && segments + 2 < parts.length) {
      return databaseStoreLabel(parts[segments + 1]);
    }
    if (!name.endsWith('.hive')) return null;
    final logical = name.substring(0, name.length - 5);
    if (RegExp(r'^(acct_[a-f0-9]{32}_)?(preferences|settings)_unread_')
        .hasMatch(logical)) {
      return 'unread details';
    }
    return databaseStoreLabel(logical);
  }

  static _UpdateFile? _eligible(String file, FileStat stat, DateTime cutoff) =>
      stat.type == FileSystemEntityType.file &&
              _updateName.hasMatch(path.basename(file)) &&
              stat.modified.isBefore(cutoff)
          ? (
              path: file,
              bytes: stat.size,
              modified: stat.modified,
              changed: stat.changed
            )
          : null;

  static Future<AndroidStorageUsage> _measure(
      List<String> roots, String? updates) async {
    final categories = <String, int>{};
    final stores = <String, int>{};
    final candidates = <_UpdateFile>[];
    final cutoff = DateTime.now().subtract(const Duration(days: 7));
    var partial = false;
    var remaining = 200000;
    void add(Map<String, int> totals, String label, int bytes) =>
        totals.update(label, (value) => value + bytes, ifAbsent: () => bytes);

    Future<void> visit(String root, String folder, int depth) async {
      if (depth > 32 || remaining <= 0) {
        partial = true;
        return;
      }
      try {
        await for (final entity in Directory(folder).list(followLinks: false)) {
          if (remaining-- <= 0) {
            partial = true;
            break;
          }
          if (entity is Directory) {
            await visit(root, entity.path, depth + 1);
          } else if (entity is File) {
            try {
              final stat = entity.statSync();
              if (stat.type != FileSystemEntityType.file || stat.size < 0) {
                partial = true;
                continue;
              }
              final parts = path.split(path.relative(entity.path, from: root));
              final name = parts.last;
              final store = _store(parts);
              final inProfile = parts.contains('webexlite-profiles');
              final retained = inProfile ||
                  parts.any((part) =>
                      part.startsWith('.settings-repair-') ||
                      part.startsWith('.settings-recovery-')) ||
                  name.contains('.pre-recovery') ||
                  name.contains('.before-repair-') ||
                  name.contains('.hivec.interrupted-') ||
                  name.endsWith('.hivec');
              final String category;
              if (retained) {
                category = 'Backups, rollback and staged data';
              } else if (updates == folder && _updateName.hasMatch(name)) {
                category = 'Downloaded app installers';
                final candidate = _eligible(entity.path, stat, cutoff);
                if (candidate != null) candidates.add(candidate);
              } else if (store == 'webexlite') {
                category = 'Downloaded media';
              } else if (const {
                'rooms',
                'messages',
                'calls',
                'meetings',
                'teams'
              }.contains(store)) {
                category = 'Downloaded messages and history';
              } else if (store != null && store != 'local database') {
                category = 'Database files';
              } else if (parts.contains('cache') ||
                  parts.contains('code_cache') ||
                  parts.contains('file_picker')) {
                category = 'Cache and temporary files';
              } else if (parts.length >= 2 &&
                  parts[parts.length - 2] == 'logs' &&
                  name == 'app.log') {
                category = 'Application log';
              } else {
                category = 'Other and unclassified';
              }
              add(categories, category, stat.size);
              if (store != null && store != 'local database') {
                add(stores, inProfile ? '$store (profile copies)' : store,
                    stat.size);
              }
            } on FileSystemException {
              partial = true;
            }
          }
        }
      } on FileSystemException {
        partial = true;
      }
    }

    for (final root in roots) {
      try {
        final type = FileSystemEntity.typeSync(root, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type != FileSystemEntityType.directory) {
          partial = true;
          continue;
        }
        await visit(root, root, 0);
      } on FileSystemException {
        partial = true;
      }
    }
    candidates.sort((a, b) {
      final age = a.modified.compareTo(b.modified);
      return age == 0 ? a.path.compareTo(b.path) : age;
    });
    return AndroidStorageUsage(Map.unmodifiable(categories),
        Map.unmodifiable(stores), List.unmodifiable(candidates),
        partial: partial);
  }

  Future<void> _scan() async {
    try {
      _usage = await inspect();
      if (_usage!.partial) {
        throw const AndroidStorageLimit(
            'App file measurement is partial. Additional storage was blocked.');
      }
    } on FileSystemException {
      throw const AndroidStorageLimit(
          'Could not measure app files. Additional storage was blocked.');
    }
    _charged = _usage!.total;
    _scannedAt = _age.elapsedMilliseconds;
    _hasMeasurement = true;
  }

  Future<bool> _deleteUpdate(_UpdateFile item) async {
    final dir = updateDirectory;
    final cutoff = DateTime.now().subtract(const Duration(days: 7));
    try {
      if (dir == null ||
          path.dirname(item.path) != dir ||
          await FileSystemEntity.type(dir, followLinks: false) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(item.path, followLinks: false) !=
              FileSystemEntityType.file) {
        return false;
      }
      final file = File(item.path);
      if (_eligible(item.path, await file.stat(), cutoff) != item) return false;
      await file.delete();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _pruneUpdates(int incoming) async {
    for (final item in _usage!._candidates) {
      if (_charged + incoming <= highWater) break;
      if (await _deleteUpdate(item)) _charged -= item.bytes;
    }
  }

  /// Recovery calls this under the same cross-process writer lock as startup.
  Future<AndroidStorageReclaim> reclaim(AndroidStorageUsage confirmed) async {
    final work = _tail.then((_) async {
      final before = await inspect();
      var removed = 0;
      var skipped = confirmed.candidateCount;
      if (_inFlight == 0 && !before.partial && !confirmed.partial) {
        for (final item in confirmed._candidates) {
          if (await _deleteUpdate(item)) {
            removed++;
            skipped--;
          }
        }
      }
      final after = await inspect();
      _hasMeasurement = false;
      return AndroidStorageReclaim(before, after, removed, skipped);
    });
    _tail = work.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return work;
  }

  Future<void> _admit(int bytes) async {
    final overdue = _age.elapsedMilliseconds - _scannedAt > 5000;
    if (!_hasMeasurement || (_inFlight == 0 && overdue)) await _scan();
    if (_charged + _pending + bytes > highWater && _inFlight == 0) {
      await _scan();
      await _pruneUpdates(bytes);
    }
    final peak = _charged + _pending + bytes;
    if (peak > limit) {
      final problem = AndroidStorageLimit(
          '${_usage!.diagnostic} projectedPeakBytes=$peak limitBytes=$limit. '
          'Rebuildable updater files could not free enough space. '
          'Protected and unclassified files were kept.');
      onDatabaseCapacityDiagnostic?.call(problem.description);
      throw problem;
    }
    _inFlight++;
    _pending += bytes;
  }

  /// Reserve full append/staging bytes before any writer starts. Charge the full
  /// upper bound even on error, since the writer may have left a partial file.
  Future<T> run<T>(int peakBytes, Future<T> Function() work) async {
    if (peakBytes < 0) throw ArgumentError.value(peakBytes);
    final admission = _tail.then((_) => _admit(peakBytes));
    _tail = admission.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    await admission;
    try {
      return await work();
    } finally {
      _inFlight--;
      _pending -= peakBytes;
      _charged += peakBytes;
    }
  }
}

Future<T> reserveAndroidStorage<T>(int peakBytes, Future<T> Function() work) =>
    androidStorageBudget?.run(peakBytes, work) ?? work();
