import 'package:hive_ce/hive.dart';

export 'history_segments_stub.dart'
    if (dart.library.io) 'history_segments_native.dart'
    show openSegmentedHistory;

/// The logical Hive history namespace backed by independently opened records.
/// The async accessors can enumerate legacy keys on explicit demand.
abstract interface class SegmentedHistoryBox implements LazyBox<dynamic> {
  Future<List<dynamic>> logicalKeys({bool includeLegacy = true});
  Future<bool> exists(dynamic key);
  Future<void> publish(Map<dynamic, dynamic> values,
      {bool replace = false, bool Function()? isCurrent});
  Future<void> mask(Iterable<dynamic> keys, {bool Function()? isCurrent});

  /// Capture current pointers for a restore that drains runtime writers and
  /// publishes at most one replacement for this namespace before rollback.
  Future<SegmentedHistoryCheckpoint> captureRestoreRollback();
}

/// Opaque pins held for one restore transaction.
abstract interface class SegmentedHistoryCheckpoint {
  Future<void> rollback(bool Function() isCurrent);

  /// Release pins in all cases. Reclaim only after verified completion.
  Future<void> release({required bool reclaim});
}
