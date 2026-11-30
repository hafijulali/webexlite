@TestOn('vm')
library;

import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/database_restore_fence.dart';

const _uid = '11111111-1111-4111-8111-111111111111';

void main() {
  late Directory directory;
  late Box<dynamic> settings, control;
  late DatabaseRestoreFence fence;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('restore-fence-');
    Hive.init(directory.path);
    settings = await Hive.openBox<dynamic>('settings');
    control =
        await Hive.openBox<dynamic>('restore_control', crashRecovery: false);
    fence = DatabaseRestoreFence(control);
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });
  test('durable fence survives settings clear and process-equivalent reopen',
      () async {
    await fence.begin([_uid]);
    await settings.clear();
    await settings.flush();
    await control.close();
    control =
        await Hive.openBox<dynamic>('restore_control', crashRecovery: false);
    final reopened = DatabaseRestoreFence(control);
    expect(reopened.isPending, isTrue);
    expect(reopened.pendingUids, {_uid});
    expect(settings.isEmpty, isTrue);
    await reopened.clear();
    expect(reopened.isPending, isFalse);
  });
  test(
      'malformed recovery marker remains fail-closed, never trusted as namespaces',
      () async {
    for (final marker in [
      {
        'schemaVersion': 1,
        'uids': ['../foreign']
      },
      {
        'schemaVersion': 1,
        'uids': [_uid, _uid]
      },
      {
        'schemaVersion': 2,
        'uids': [_uid]
      },
      {
        'schemaVersion': 1,
        'uids': [_uid],
        'extra': true
      },
    ]) {
      await control.put('pending', marker);
      expect(fence.isPending, isTrue);
      expect(() => fence.pendingUids, throwsFormatException);
    }
  });
  test('begin rejects foreign routing IDs before writing any recovery state',
      () async {
    await expectLater(fence.begin(['../foreign']), throwsFormatException);
    expect(control.isEmpty, isTrue);
  });
}
