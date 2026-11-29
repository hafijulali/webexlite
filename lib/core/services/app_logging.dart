import 'package:packer/logging/file_logger.dart';

Future<FileLogger> createAppLogger(
    {required bool Function() debugEnabled}) async {
  final logger = FileLogger(debugEnabled: debugEnabled);
  await logger.log('Application logging ready', source: 'Logging');
  return logger;
}
