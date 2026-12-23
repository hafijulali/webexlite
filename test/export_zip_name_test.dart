import 'package:archive/archive.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/app_logging.dart';
import 'package:webexlite/core/services/export_zip_name.dart';

class _WebLogPicker extends FilePicker {
  String? name;
  Uint8List? archive;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    name = fileName;
    archive = bytes;
    return null;
  }
}

void main() {
  for (final (platform, label) in [
    (TargetPlatform.android, 'android'),
    (TargetPlatform.iOS, 'ios'),
    (TargetPlatform.macOS, 'macos'),
    (TargetPlatform.windows, 'windows'),
    (TargetPlatform.linux, 'linux'),
    (TargetPlatform.fuchsia, 'fuchsia'),
  ]) {
    test('ZIP names use ${kIsWeb ? 'web on' : 'native'} ${platform.name}', () {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final expected = kIsWeb ? 'web' : label;
      for (final descriptor in ['logs', 'backup', 'json']) {
        expect(
          exportZipName(descriptor),
          matches(RegExp('^webexlite-$descriptor-$expected-'
              r'\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}\.\d{3}(\d{3})?Z\.zip$')),
        );
      }
    });
  }

  test('rapid exports of the same kind get distinct names', () {
    final names = List.generate(100, (_) => exportZipName('backup'));
    expect(names.toSet(), hasLength(names.length));
  });

  test('browser log export passes a named ZIP of in-memory logs to the picker',
      () async {
    final picker = _WebLogPicker();
    FilePicker.platform = picker;
    final logger = await createAppLogger(debugEnabled: () => false);
    addTearDown(logger.dispose);
    await logger.log('synthetic browser log');

    expect(await logger.exportLogs(), 'Log download started.');
    expect(picker.name, startsWith('webexlite-logs-web-'));
    expect(picker.name, endsWith('.zip'));
    final zip = ZipDecoder().decodeBytes(picker.archive!, verify: true);
    expect(zip.files.single.name, 'app.log');
    expect(String.fromCharCodes(zip.files.single.content),
        contains('synthetic browser log'));
  }, skip: !kIsWeb);
}
