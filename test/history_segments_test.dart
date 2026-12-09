import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as path;
import 'package:webexlite/core/services/history_segments.dart';
import 'package:webexlite/core/services/history_storage_limits.dart';

void main() {
  late Directory root;
  late int openedLegacy;

  Future<LazyBox<dynamic>> legacy() async {
    openedLegacy++;
    return Hive.openLazyBox<dynamic>('messages',
        path: root.path, crashRecovery: false);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('history-segment-test-');
    openedLegacy = 0;
  });

  tearDown(() async {
    if (Hive.isBoxOpen('messages')) await Hive.lazyBox('messages').close();
    await root.delete(recursive: true);
  });

  SegmentedHistoryBox history([String name = 'messages']) =>
      openSegmentedHistory(root.path, name, legacy);

  Future<List<File>> records() async => root
      .list(recursive: true, followLinks: false)
      .where((entry) =>
          entry is File &&
          path.extension(entry.path) == '.hive' &&
          path.dirname(entry.path) != root.path)
      .cast<File>()
      .toList();

  File manifestBeside(File bank) =>
      File(path.join(bank.parent.path, 'index.json'));

  test('targeted read leaves unrelated bad segments and legacy unopened',
      () async {
    final box = history();
    await box.put('visible', [
      {'id': 1}
    ]);
    final first = (await records()).single.path;
    await box.put('hidden', Uint8List(256));
    final hidden = (await records()).singleWhere((file) => file.path != first);
    final invalid = Uint8List(16)..[0] = 0xff;
    await hidden.writeAsBytes(invalid, flush: true);
    await box.close();

    final reopened = history();
    expect(await reopened.get('visible'), [
      {'id': 1}
    ]);
    expect(await reopened.exists('visible'), isTrue);
    expect(await reopened.logicalKeys(includeLegacy: false),
        ['visible', 'hidden']);
    expect(openedLegacy, 0);
    expect(await hidden.readAsBytes(), invalid);
    await expectLater(reopened.get('hidden'), throwsFormatException);
    expect(openedLegacy, 0);
  });

  test('repeated writes reuse banks and a failed batch retains old values',
      () async {
    final box = history();
    for (var i = 0; i < 20; i++) {
      await box.put('recent', {'revision': i});
    }
    final retained = await records();
    expect(retained.length, 1);
    expect(await Future.wait(retained.map((file) => file.length())),
        everyElement(lessThan(historyRecordBytes)));
    await expectLater(
        box.putAll({
          'recent': {'revision': 20},
          'oversized': Uint8List(historyRecordBytes),
        }),
        throwsFormatException);
    expect(await box.get('recent'), {'revision': 19});
    expect(await box.logicalKeys(includeLegacy: false), ['recent']);
    expect((await records()).length, 1);
    expect(openedLegacy, 0);
  });

  test('disk admission does not send legacy storage into the worker isolate',
      () async {
    final unsendable = ReceivePort();
    addTearDown(unsendable.close);
    final box = openSegmentedHistory(root.path, 'messages', () async {
      unsendable.sendPort.send('legacy requested');
      return null;
    });
    await box.put('scoped', 'indexed value');
    expect(await box.get('scoped'), 'indexed value');
  });

  test('namespace byte cap uses file lengths without reading unrelated values',
      () async {
    final box = history();
    await box.put('current', 'first');
    final folder = (await records()).single.parent;
    final padding = File(path.join(folder.path, 'orphan-test-bank.hive'));
    final handle = await padding.open(mode: FileMode.write);
    try {
      await handle.truncate(historyFileBytes);
    } finally {
      await handle.close();
    }

    await expectLater(box.put('current', 'second'), throwsFormatException);
    expect(await box.get('current'), 'first');
    expect(await padding.length(), historyFileBytes);
    expect(openedLegacy, 0);
  });

  test('restore rollback switches prior pointers even at the disk cap',
      () async {
    final old = await legacy();
    await old.put('legacy-only', 'still here');
    await old.close();
    final journal = File(path.join(root.path, 'messages.hive'));
    final originalJournal = await journal.readAsBytes();

    final box = history();
    await box.put('visible', 'original');
    final rollback = await box.captureRestoreRollback();
    await box.publish({
      'visible': 'replacement',
      'imported-only': 'temporary',
    }, replace: true);

    final folder = (await records()).first.parent;
    final padding = await File(path.join(folder.path, 'full.hive'))
        .open(mode: FileMode.write);
    try {
      await padding.truncate(historyFileBytes);
    } finally {
      await padding.close();
    }

    await rollback.rollback(() => false);
    expect(await box.get('visible'), 'replacement');
    await expectLater(box.put('visible', 'must fail'), throwsFormatException);
    await rollback.rollback(() => true);
    await rollback.release(reclaim: true);
    expect(await box.get('visible'), 'original');
    expect(await box.logicalKeys(includeLegacy: false), ['visible']);
    expect(await box.get('legacy-only'), 'still here');
    expect(await journal.readAsBytes(), originalJournal);
    // The only remaining data banks are the original visible row and the
    // unrelated full-cap fixture.
    expect((await records()).length, 2);
  });

  test('mask reclaims only a known committed bank and preserves legacy',
      () async {
    final old = await legacy();
    await old.put('masked', 'legacy record');
    await old.close();
    final journal = File(path.join(root.path, 'messages.hive'));
    final previous = await journal.readAsBytes();

    final box = history();
    await box.put('masked', 'new record');
    final bank = (await records()).single;
    final orphan = File(path.join(bank.parent.path, 'unrecognized.hive'));
    final companion = File(path.join(bank.parent.path, 'unrecognized.hivec'));
    await orphan.writeAsBytes([1]);
    await companion.writeAsBytes([2]);

    await box.mask(['masked']);
    expect(await box.get('masked'), isNull);
    expect(await bank.exists(), isFalse);
    expect(await orphan.readAsBytes(), [1]);
    expect(await companion.readAsBytes(), [2]);
    expect(await journal.readAsBytes(), previous);
    expect(openedLegacy, 1);
  });

  test('release after verified replacement preserves active banks only',
      () async {
    final box = history();
    await box.putAll({'replace': 'old', 'dropped': 'old'});
    final previous = await records();
    final checkpoint = await box.captureRestoreRollback();
    await box.publish({'replace': 'new'}, replace: true);
    expect((await records()).length, 3);
    await checkpoint.release(reclaim: true);
    expect(await box.get('replace'), 'new');
    expect((await records()).length, 1);
    expect(await Future.wait(previous.map((file) => file.exists())),
        everyElement(isFalse));
  });

  test('failed rollback keeps prior bytes and permits edits after reopen',
      () async {
    final owner = history();
    final other = history();
    await owner.put('shared', 'original');
    final original = (await records()).single;
    final originalBytes = await original.readAsBytes();
    final checkpoint = await owner.captureRestoreRollback();
    await other.publish({'shared': 'replacement'}, replace: true);
    await checkpoint.rollback(() => false);
    expect(await other.get('shared'), 'replacement');

    await owner.close();
    await checkpoint.release(reclaim: false);
    expect((await records()).length, 2);
    expect(await original.exists(), isTrue);
    await other.close();
    final reopened = history();
    expect(await reopened.get('shared'), 'replacement');
    await reopened.put('shared', 'continued edit');
    expect(await reopened.get('shared'), 'continued edit');
    expect(await original.readAsBytes(), originalBytes);
    expect((await records()).length, 2);
  });

  test('pre-commit crash leaves unpublished bank untouched on editing',
      () async {
    final box = history();
    await box.put('shared', 'last committed');
    final original = (await records()).single;
    final manifest = manifestBeside(original);
    final priorManifest = await manifest.readAsBytes();
    final checkpoint = await box.captureRestoreRollback();
    await box.put('shared', 'staged before crash');
    final staged =
        (await records()).singleWhere((bank) => bank.path != original.path);
    final stagedBytes = await staged.readAsBytes();
    await checkpoint.release(reclaim: false);
    await box.close();
    // Keep the staged bank while reproducing the prior atomic pointer.
    await manifest.writeAsBytes(priorManifest, flush: true);

    final reopened = history();
    expect(await reopened.get('shared'), 'last committed');
    await reopened.put('shared', 'continued edit');
    expect(await reopened.get('shared'), 'continued edit');
    expect(await staged.readAsBytes(), stagedBytes);
    expect(await original.exists(), isFalse);
    expect((await records()).length, 2);
  });

  test('post-commit crash leaves prior bank untouched on re-import', () async {
    final box = history();
    await box.put('shared', 'prior transaction');
    final original = (await records()).single;
    final originalBytes = await original.readAsBytes();
    final checkpoint = await box.captureRestoreRollback();
    await box.publish({'shared': 'committed before crash'}, replace: true);
    // A crash after manifest publication can leave the old bank on disk.
    await checkpoint.release(reclaim: false);
    await box.close();

    final reopened = history();
    expect(await reopened.get('shared'), 'committed before crash');
    final retry = await reopened.captureRestoreRollback();
    await reopened.publish({'shared': 're-imported'}, replace: true);
    await retry.release(reclaim: true);
    expect(await reopened.get('shared'), 're-imported');
    expect(await original.readAsBytes(), originalBytes);
    expect((await records()).length, 2);
  });

  test('two orphan slots stay untouched across repeated recovery writes',
      () async {
    final box = history();
    await box.publish({}, replace: true);
    await box.put('unrelated', 'current');
    final unrelated = (await records()).single;
    final manifest = manifestBeside(unrelated);
    final priorManifest = await manifest.readAsBytes();
    await box.put('shared', 'first abandoned bank');
    final checkpoint = await box.captureRestoreRollback();
    await box.put('shared', 'second abandoned bank');
    await checkpoint.release(reclaim: false);
    await box.close();
    await manifest.writeAsBytes(priorManifest, flush: true);
    final orphans =
        (await records()).where((bank) => bank.path != unrelated.path).toList();
    final orphanPaths = orphans.map((bank) => bank.path).toSet();
    final originalBytes =
        await Future.wait(orphans.map((b) => b.readAsBytes()));

    final reopened = history();
    expect(await reopened.get('shared'), isNull);
    for (var revision = 0; revision < 5; revision++) {
      await reopened.put('shared', revision);
      expect(await reopened.get('shared'), revision);
      final banks = await records();
      expect(banks.length, 4);
      final active = banks.singleWhere((bank) =>
          bank.path != unrelated.path && !orphanPaths.contains(bank.path));
      expect(path.basename(active.path),
          matches(RegExp(r'_g_[a-f0-9]{36}\.hive$')));
    }
    await reopened.close();
    final restarted = history();
    expect(await restarted.get('shared'), 4);
    final rollback = await restarted.captureRestoreRollback();
    await restarted.put('shared', 5);
    expect((await records()).length, 5);
    await rollback.rollback(() => true);
    await rollback.release(reclaim: true);
    expect(await restarted.get('shared'), 4);
    expect((await records()).length, 4);
    expect(
        await Future.wait(orphans.map((b) => b.readAsBytes())), originalBytes);
  });

  test('empty replacement at capacity reclaims only committed banks', () async {
    final box = history();
    await box.put('current', 'to clear');
    final active = (await records()).single;
    final orphan = File(path.join(active.parent.path, 'full.hive'));
    final padding = await orphan.open(mode: FileMode.write);
    try {
      await padding.truncate(historyFileBytes);
    } finally {
      await padding.close();
    }

    await box.publish({}, replace: true);
    expect(await box.logicalKeys(includeLegacy: false), isEmpty);
    expect(await active.exists(), isFalse);
    expect(await orphan.length(), historyFileBytes);
    expect(openedLegacy, 0);
  });

  test('a stale manifest cannot expose a subsequently reused bank', () async {
    final box = history();
    await box.put('current', 'first');
    final manifest = await root
        .list(recursive: true, followLinks: false)
        .singleWhere((entry) => path.basename(entry.path) == 'index.json');
    final file = File(manifest.path);
    final first = await file.readAsBytes();
    await box.put('current', 'second');
    await box.put('current', 'third');
    expect(await box.get('current'), 'third');

    // Simulate the old atomic pointer remaining after both banks were reused.
    await file.writeAsBytes(first, flush: true);
    await expectLater(box.get('current'), throwsFormatException);
    expect(openedLegacy, 0);
  });

  test('overlay and replacement preserve the original legacy journal',
      () async {
    final old = await legacy();
    await old.putAll({'old': 'retained', 'shadowed': 'old value', 3: 'index'});
    await old.close();
    final file = File(path.join(root.path, 'messages.hive'));
    final initial = await file.readAsBytes();

    final box = history();
    await box.put('shadowed', 'fresh value');
    expect(await box.get('shadowed'), 'fresh value');
    expect(openedLegacy, 1);
    expect(await box.get('old'), 'retained');
    expect(await box.get(3), 'index');
    await box.delete('old');
    expect(await box.get('old', defaultValue: 'missing'), 'missing');
    expect(await box.logicalKeys(), containsAll(['shadowed', 3]));

    await box.publish({'restored': 'portable value'}, replace: true);
    expect(await box.logicalKeys(), ['restored']);
    expect(await box.get('old'), isNull);
    expect(await box.get(3), isNull);
    expect(await file.readAsBytes(), initial);
  });

  test('account namespaces and fenced publication stay isolated', () async {
    const first = 'acct_0123456789abcdef0123456789abcdef_people';
    const other = 'acct_1123456789abcdef0123456789abcdef_people';
    final active = history(first);
    final inactive = history(other);
    await active.put('member', 'first');
    await inactive.put('member', 'other');
    var allowed = true;
    await active.publish({'member': 'later'}, isCurrent: () {
      final current = allowed;
      allowed = false;
      return current;
    });
    expect(await active.get('member'), 'first');
    expect(await inactive.get('member'), 'other');
    expect(openedLegacy, 0);
  });
}
