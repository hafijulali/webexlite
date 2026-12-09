import 'package:hive_ce/hive.dart';

import 'history_segments.dart';

SegmentedHistoryBox openSegmentedHistory(String directory, String name,
        Future<BoxBase<dynamic>?> Function() legacy) =>
    throw UnsupportedError('Native history segments are unavailable.');
