import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/history_snapshot_pages.dart';
import 'package:webexlite/core/services/history_storage.dart';

class _Store implements Box<dynamic> {
  final entries = <String, dynamic>{};
  final reads = <String>[];
  final writes = <String>[];
  String? blockedWrite;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads.add(key as String);
    return entries[key] ?? defaultValue;
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> values) async {
    for (final key in values.keys.cast<String>()) {
      if (key == blockedWrite) throw StateError('simulated failure');
      writes.add(key);
    }
    entries.addAll(values.cast<String, dynamic>());
  }

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('reads one requested page, appends without rewriting earlier pages',
      () async {
    final box = _Store()..entries['calls'] = ['untouched'];
    var owner = true;
    final pages = HistorySnapshotPages(
        HistoryCache(() async => box, isCurrent: () => owner), 'calls');
    final head = await pages.write(
        List.generate(41, (i) => {'id': i}), {'cursor': 'remote'},
        isCurrent: () => owner);
    box.reads.clear();
    final previous = (await pages.readIndex())!;
    expect(previous.keys, hasLength(3));
    expect(box.reads, [pages.indexKey]);
    expect(await pages.readPage(previous, 0), hasLength(20));
    expect(box.reads, [pages.indexKey, head.keys.first]);
    expect(box.entries['calls'], ['untouched']);

    box.writes.clear();
    final appended = await pages.write([
      {'id': 42}
    ], {
      'cursor': null
    }, previous: previous, isCurrent: () => owner);
    expect(appended.keys.take(3), previous.keys);
    expect(box.writes, [appended.keys.last, pages.indexKey]);
    owner = false;
    expect(await pages.readPage(appended, 3), isNull);
    expect(box.reads, hasLength(2));
  });

  test('replacement reuses inactive keys without deleting the legacy value',
      () async {
    final box = _Store()..entries['calls'] = ['original'];
    final pages = HistorySnapshotPages(
        HistoryCache(() async => box, isCurrent: () => true), 'calls');
    for (var version = 0; version < 10; version++) {
      await pages.write([
        {'id': version}
      ], {}, isCurrent: () => true);
    }
    expect(box.entries.keys.where((key) => key.startsWith('calls.page.')),
        hasLength(2));
    final index = (await pages.readIndex())!;
    expect(await pages.readPage(index, 0), [
      {'id': 9}
    ]);
    expect(box.entries['calls'], ['original']);
  });

  test('failed index publication leaves former snapshot readable', () async {
    final box = _Store();
    final pages = HistorySnapshotPages(
        HistoryCache(() async => box, isCurrent: () => true), 'meetings');
    final before = await pages.write([
      {'id': 'safe'}
    ], {}, isCurrent: () => true);
    box.blockedWrite = pages.indexKey;
    await expectLater(
        pages.write([
          {'id': 'unpublished'}
        ], {}, isCurrent: () => true),
        throwsStateError);
    expect((await pages.readIndex())?.keys, before.keys);
    expect(await pages.readPage(before, 0), [
      {'id': 'safe'}
    ]);
  });
}
