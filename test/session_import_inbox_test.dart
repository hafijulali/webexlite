import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/session_import_inbox.dart';
import 'package:webexlite/core/services/session_import_inbox_io.dart'
    show
        findPendingSessionImportInDirectory,
        findPendingSessionExportInDirectory;

void main() {
  late Directory directory;
  late File staged;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webexlite-inbox-test-');
    staged = File('${directory.path}/session-import.webexsession');
  });

  tearDown(() async {
    await directory.delete(recursive: true);
  });

  test('default discovery is disabled on non-Android platforms', () async {
    if (Platform.isAndroid) return;
    expect(await findPendingSessionImport(), isNull);
  });

  test('missing fixed filename leaves unrelated files untouched', () async {
    final unrelated = await File('${directory.path}/other.webexsession')
        .writeAsBytes([1, 2, 3]);
    expect(await findPendingSessionImportInDirectory(directory), isNull);
    expect(await unrelated.readAsBytes(), [1, 2, 3]);
  });

  test('discovery rejects a directory at the fixed filename', () async {
    await Directory(staged.path).create();
    await expectLater(
        findPendingSessionImportInDirectory(directory), throwsFormatException);
  });

  test('discovery rejects a symbolic link without touching its target',
      () async {
    final target = await File('${directory.path}/target').writeAsBytes([1]);
    await Link(staged.path).create(target.path);
    await expectLater(
        findPendingSessionImportInDirectory(directory), throwsFormatException);
    expect(await target.readAsBytes(), [1]);
  });

  test('discovery rejects an empty file', () async {
    await staged.create();
    await expectLater(
        findPendingSessionImportInDirectory(directory), throwsFormatException);
  });

  test('discovery rejects files larger than 64 KiB without deleting them',
      () async {
    await staged.writeAsBytes(Uint8List(64 * 1024 + 1));
    await expectLater(
        findPendingSessionImportInDirectory(directory), throwsFormatException);
    expect(await staged.length(), 64 * 1024 + 1);
  });

  test('reads the exact bytes across multiple bounded chunks up to 64 KiB',
      () async {
    final bytes = Uint8List.fromList(
        List<int>.generate(64 * 1024, (index) => index % 251));
    await staged.writeAsBytes(bytes);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    expect(await pending.read(), bytes);
    expect(await staged.exists(), isTrue);
  });

  test('deletion before a successful read retains the staged file', () async {
    await staged.writeAsBytes([1, 2, 3]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    expect(await pending.deleteAfterImport(), isFalse);
    expect(await staged.readAsBytes(), [1, 2, 3]);
  });

  test('successful read alone never removes the staged file', () async {
    await staged.writeAsBytes([1, 2, 3]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    await pending.read();
    expect(await staged.exists(), isTrue);
  });

  test('deletes only the imported unchanged file', () async {
    await staged.writeAsBytes([1, 2, 3]);
    final unrelated =
        await File('${directory.path}/keep').writeAsBytes([4, 5, 6]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    await pending.read();
    expect(await pending.deleteAfterImport(), isTrue);
    expect(await staged.exists(), isFalse);
    expect(await unrelated.readAsBytes(), [4, 5, 6]);
  });

  test('retains a same-size replacement staged during confirmation', () async {
    await staged.writeAsBytes([1, 2, 3]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    await pending.read();
    await staged.delete();
    await staged.writeAsBytes([4, 5, 6]);
    expect(await pending.deleteAfterImport(), isFalse);
    expect(await staged.readAsBytes(), [4, 5, 6]);
  });

  test('caller mutation cannot change the deletion snapshot', () async {
    await staged.writeAsBytes([1, 2, 3]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    final bytes = await pending.read();
    bytes[0] = 99;
    expect(await pending.deleteAfterImport(), isTrue);
    expect(await staged.exists(), isFalse);
  });

  test('read rechecks the limit after discovery and retains rejected files',
      () async {
    await staged.writeAsBytes([1]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    await staged.writeAsBytes(Uint8List(64 * 1024 + 1));
    await expectLater(pending.read(), throwsFormatException);
    expect(await pending.deleteAfterImport(), isFalse);
    expect(await staged.exists(), isTrue);
  });

  test('read rejects a symbolic link swapped in after discovery', () async {
    await staged.writeAsBytes([1]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    await staged.delete();
    final target = await File('${directory.path}/target').writeAsBytes([2]);
    await Link(staged.path).create(target.path);
    await expectLater(pending.read(), throwsFormatException);
    expect(await pending.deleteAfterImport(), isFalse);
    expect(await target.readAsBytes(), [2]);
  });

  test('deletion retains a symbolic link swapped in after reading', () async {
    await staged.writeAsBytes([1]);
    final pending = (await findPendingSessionImportInDirectory(directory))!;
    await pending.read();
    await staged.delete();
    final target = await File('${directory.path}/target').writeAsBytes([1]);
    await Link(staged.path).create(target.path);
    expect(await pending.deleteAfterImport(), isFalse);
    expect(await target.readAsBytes(), [1]);
    expect(await FileSystemEntity.type(staged.path, followLinks: false),
        FileSystemEntityType.link);
  });

  group('export request', () {
    late File request;
    late File output;

    setUp(() {
      request = File('${directory.path}/session-export.request.json');
      output = File('${directory.path}/session-export.webexsession');
    });

    Future<void> stageRequest() =>
        request.writeAsString('{"version":1,"action":"export"}').then((_) {});

    test('default discovery is disabled off Android', () async {
      if (Platform.isAndroid) return;
      expect(await findPendingSessionExport(), isNull);
    });

    test('missing request does not export', () async {
      expect(await findPendingSessionExportInDirectory(directory), isNull);
    });

    test('rejects invalid requests and preserves them', () async {
      for (final invalid in [
        '',
        'not-json',
        '[]',
        '{"version":2,"action":"export"}',
        '{"version":1,"action":"import"}',
        '{"version":1,"action":"export","password":"no"}',
        '{"version":1.0,"action":"export"}',
        ' ' * 257,
      ]) {
        await request.writeAsString(invalid);
        await expectLater(findPendingSessionExportInDirectory(directory),
            throwsFormatException);
        expect(await request.readAsString(), invalid);
      }
    });

    test('rejects symlink requests without reading the target', () async {
      final target = await File('${directory.path}/request-target')
          .writeAsString('{"version":1,"action":"export"}');
      await Link(request.path).create(target.path);
      await expectLater(findPendingSessionExportInDirectory(directory),
          throwsFormatException);
      expect(await target.exists(), isTrue);
    });

    test('writes only supplied encrypted bytes then removes matching request',
        () async {
      await stageRequest();
      final pending = (await findPendingSessionExportInDirectory(directory))!;
      final bytes = Uint8List.fromList(utf8.encode('encrypted-fixture'));
      expect(await pending.write(bytes), isTrue);
      expect(await output.readAsBytes(), bytes);
      expect(await request.exists(), isFalse);
      expect(await pending.write(bytes), isFalse);
      expect(await output.readAsBytes(), bytes);
    });

    test('never overwrites an existing export artifact', () async {
      await stageRequest();
      await output.writeAsBytes([7, 8, 9]);
      final pending = (await findPendingSessionExportInDirectory(directory))!;
      expect(await pending.write(Uint8List.fromList([1, 2, 3])), isFalse);
      expect(await output.readAsBytes(), [7, 8, 9]);
      expect(await request.exists(), isTrue);
    });

    test('never writes through an existing output symlink', () async {
      await stageRequest();
      final target =
          await File('${directory.path}/output-target').writeAsBytes([7, 8, 9]);
      await Link(output.path).create(target.path);
      final pending = (await findPendingSessionExportInDirectory(directory))!;
      expect(await pending.write(Uint8List.fromList([1, 2, 3])), isFalse);
      expect(await target.readAsBytes(), [7, 8, 9]);
      expect(await request.exists(), isTrue);
    });

    test('changed request is retained without writing an artifact', () async {
      await stageRequest();
      final pending = (await findPendingSessionExportInDirectory(directory))!;
      await request.writeAsString('{ "version":1,"action":"export"}');
      expect(await pending.write(Uint8List.fromList([1, 2, 3])), isFalse);
      expect(await output.exists(), isFalse);
      expect(await request.exists(), isTrue);
    });

    test('rejects empty or oversized output before creating an artifact',
        () async {
      for (final bytes in [Uint8List(0), Uint8List(64 * 1024 + 1)]) {
        await stageRequest();
        final pending = (await findPendingSessionExportInDirectory(directory))!;
        await expectLater(pending.write(bytes), throwsFormatException);
        expect(await output.exists(), isFalse);
        expect(await request.exists(), isTrue);
      }
    });

    test('writes a 64 KiB encrypted artifact', () async {
      await stageRequest();
      final pending = (await findPendingSessionExportInDirectory(directory))!;
      final bytes = Uint8List(64 * 1024);
      expect(await pending.write(bytes), isTrue);
      expect(await output.length(), 64 * 1024);
    });
  });
}
