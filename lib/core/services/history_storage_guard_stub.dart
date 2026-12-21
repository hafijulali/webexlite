import 'history_storage_limits.dart';

Future<void> quarantineHistoryProjection(String directory, String name) async =>
    throw UnsupportedError('Native chat cache recovery is unavailable.');

Future<HistoryFileUsage> validateHistoryFile(String directory, String name,
        {int fileBytes = legacyHistoryReadBytes,
        int recordBytes = historyRecordBytes,
        int maxValues = 65536,
        int maxFrames = historyFrameLimit,
        bool checkChecksum = false,
        bool measureLiveBytes = false}) async =>
    (bytes: 0, frames: 0, liveBytes: measureLiveBytes ? 0 : null);
