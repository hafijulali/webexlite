import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logger/logger.dart' as lg;
import 'package:packer/logging/file_logger.dart';
import 'package:webexlite/core/services/app_logging.dart';

class _ReleaseDefault extends lg.LogFilter {
  @override
  bool shouldLog(lg.LogEvent event) => false;
}

class _LogPicker extends FilePicker {
  Uint8List? bytes;
  @override
  Future<String?> saveFile(
      {String? dialogTitle,
      String? fileName,
      String? initialDirectory,
      FileType type = FileType.any,
      List<String>? allowedExtensions,
      Uint8List? bytes,
      bool lockParentWindow = false}) async {
    this.bytes = bytes;
    return '/selected/logs.zip';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory directory;
  late lg.LogFilter Function() previousFilter;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webexlite-logs-test-');
    previousFilter = lg.Logger.defaultFilter;
    // Reproduce the package's assertion-disabled, release-mode default.
    lg.Logger.defaultFilter = () => _ReleaseDefault();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => directory.path);
  });
  tearDown(() async {
    lg.Logger.defaultFilter = previousFilter;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  test('release initialization creates a readable log before returning',
      () async {
    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    expect(await logger.logFile.exists(), isTrue);
    expect(await logger.logFile.readAsString(),
        contains('Application logging ready'));
  });

  test('release diagnostics remain available and debug is explicit opt-in',
      () async {
    var debug = false;
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    await logger.warn('notification unavailable');
    await logger.error('attachment unavailable');
    await logger.debug('hidden debug detail');
    var text = await logger.logFile.readAsString();
    expect(text, contains('notification unavailable'));
    expect(text, contains('attachment unavailable'));
    expect(text, isNot(contains('hidden debug detail')));
    debug = true;
    await logger.debug('enabled debug detail');
    text = await logger.logFile.readAsString();
    expect(text, contains('enabled debug detail'));
    debug = false;
    await logger.debug('disabled again');
    expect(
        await logger.logFile.readAsString(), isNot(contains('disabled again')));
  });

  test(
      'log export reads the logs subdirectory rather than exporting an empty ZIP',
      () async {
    lg.Logger.defaultFilter = () => lg.ProductionFilter();
    final logger = FileLogger();
    addTearDown(logger.dispose);
    await logger.log('exported diagnostic');
    final picker = _LogPicker();
    FilePicker.platform = picker;
    await logger.exportLogs();
    expect(picker.bytes, isNotNull);
    final archive = ZipDecoder().decodeBytes(picker.bytes!);
    expect(archive.map((entry) => entry.name), contains('app.log'));
    expect(String.fromCharCodes(archive.findFile('app.log')!.content),
        contains('exported diagnostic'));
  });
}
