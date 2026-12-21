import 'database_capacity.dart';

const historyRecordBytes = 4 * 1024 * 1024;
const historyFileBytes = activeDatabaseByteLimit;
const legacyHistoryReadBytes = 256 * 1024 * 1024;
const historyFrameLimit = 100000;
typedef HistoryFileUsage = ({int bytes, int frames, int? liveBytes});
