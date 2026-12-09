import 'history_storage_limits.dart';

Future<HistoryFileUsage> validateHistoryFile(String directory, String name,
        {int fileBytes = historyFileBytes,
        int recordBytes = historyRecordBytes,
        int maxValues = 65536,
        int maxFrames = historyFrameLimit,
        bool checkChecksum = false}) async =>
    (bytes: 0, frames: 0);
