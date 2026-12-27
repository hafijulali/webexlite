import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:webexlite/core/services/account_platform_native.dart';

void main() {
  late Directory parent;

  setUp(() async {
    parent = await Directory.systemTemp.createTemp('webexlite-storage-test-');
  });

  tearDown(() async => parent.delete(recursive: true));

  test('copies known legacy stores and sidecars, preserving originals',
      () async {
    const account = 'acct_0123456789abcdef0123456789abcdef_preferences.hive';
    for (final name in [
      'settings.hive',
      account,
      'settings.hivec',
      'other.hive',
      'rooms.lock'
    ]) {
      await File(path.join(parent.path, name)).writeAsString(name);
    }
    final history = File(
        path.join(parent.path, 'history-segments-v1', 'messages', 'bank.hive'));
    await history.parent.create(recursive: true);
    await history.writeAsString('history');

    final root = await prepareMacDatabaseDirectory(parent);
    expect(path.basename(root), 'WebexLite');
    for (final name in ['settings.hive', account, 'settings.hivec']) {
      expect(await File(path.join(root, name)).readAsString(), name);
      expect(await File(path.join(parent.path, name)).readAsString(), name);
    }
    expect(await File(path.join(root, 'other.hive')).exists(), isFalse);
    expect(await File(path.join(root, 'rooms.lock')).exists(), isFalse);
    expect(
        await File(
                path.join(root, 'history-segments-v1', 'messages', 'bank.hive'))
            .readAsString(),
        'history');
    await File(path.join(root, 'settings.hive')).writeAsString('new');
    expect(await prepareMacDatabaseDirectory(parent), root);
    expect(await File(path.join(root, 'settings.hive')).readAsString(), 'new');
  });

  test('does not overwrite an existing unknown directory', () async {
    final target =
        await Directory(path.join(parent.path, 'WebexLite')).create();
    final file =
        await File(path.join(target.path, 'unrelated')).writeAsString('keep');
    await expectLater(prepareMacDatabaseDirectory(parent), throwsStateError);
    expect(await file.readAsString(), 'keep');
  });

  test('does not publish a partial migration after an invalid entry', () async {
    await Directory(path.join(parent.path, 'settings.hive')).create();
    await expectLater(prepareMacDatabaseDirectory(parent), throwsStateError);
    expect(
        await Directory(path.join(parent.path, 'WebexLite')).exists(), isFalse);
    expect(await parent.list().length, 1);
  });
}
