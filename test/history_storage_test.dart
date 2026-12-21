import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/init.dart' as app;

void main() {
  late Directory temporary;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('webexlite-history-');
    Hive.init(temporary.path);
  });
  tearDown(() async {
    await Hive.close();
    await temporary.delete(recursive: true);
  });

  test('history is deferred, lazy, and reads existing Hive room records',
      () async {
    final old = await Hive.openBox<dynamic>('messages');
    await old.put('room', [
      {'id': 'old', 'text': 'existing'}
    ]);
    await old.close();

    final stores = HistoryStorage(temporary.path);
    final cache = stores.scope('messages', isCurrent: () => true);
    expect(Hive.isBoxOpen('messages'), isFalse);
    expect(await cache.read('room'), [
      {'id': 'old', 'text': 'existing'}
    ]);
    expect(Hive.lazyBox<dynamic>('messages').lazy, isTrue);
    await cache.putAll({
      'room': [
        {'id': 'edit'}
      ],
    });
    expect(await cache.read('room'), [
      {'id': 'edit'}
    ]);
    await cache.delete('room');
    expect(await cache.read('room'), isNull);
  });

  test('oversized frame header is rejected before its file is opened',
      () async {
    final file = File('${temporary.path}/messages.hive');
    final data = ByteData(12)..setUint32(0, 0xffffffff, Endian.little);
    await file.writeAsBytes(data.buffer.asUint8List());
    final stores = HistoryStorage(temporary.path);
    final cache = stores.scope('messages', isCurrent: () => true);

    await expectLater(cache.read('room'), throwsA(isA<FormatException>()));
    expect(Hive.isBoxOpen('messages'), isFalse);
    expect(await file.readAsBytes(), data.buffer.asUint8List());
  });

  test('an expired account never reads or opens a deferred box', () async {
    final cache = HistoryStorage(temporary.path)
        .scope('messages', isCurrent: () => false);
    expect(await cache.read('room'), isNull);
    await cache.putAll({
      'room': ['unauthorized']
    });
    expect(Hive.isBoxOpen('messages'), isFalse);
  });

  test('startup and active account defer legacy and scoped history files',
      () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    final unsafeNames = {
      'messages',
      'calls',
      'meetings',
      'webexlite',
      ...AccountStorage.historyNames
          .map((logical) => AccountStorage.namespace(uid, logical)),
    };
    final oversized = ByteData(12)..setUint32(0, 0xffffffff, Endian.little);
    for (final name in unsafeNames) {
      await File('${temporary.path}/$name.hive')
          .writeAsBytes(oversized.buffer.asUint8List());
    }
    await app.openStartupDatabases(
      directory: temporary.path,
      catalogOpener: () => Hive.openBox<dynamic>('accounts'),
    );
    final stores =
        AccountStorage(historyStorage: HistoryStorage(temporary.path));
    final account = await stores.open(uid);
    expect(app.legacyDatabaseBoxes.keys, ['settings']);
    expect(account.boxes.keys, isNot(contains('messages')));
    for (final name in unsafeNames) {
      expect(Hive.isBoxOpen(name), isFalse, reason: name);
      expect(await File('${temporary.path}/$name.hive').readAsBytes(),
          oversized.buffer.asUint8List());
    }
  });

  test('oversized cumulative write keeps durable rows and cursor together',
      () async {
    final cache =
        HistoryStorage(temporary.path).scope('messages', isCurrent: () => true);
    await cache.putRows(
        'room',
        ['saved'],
        (row) => {'id': row},
        {
          'room_history_before': 'saved',
        });
    var serialized = 0;
    final big = 'x' * 65536;
    await cache.putRows('room', List.filled(1000, big), (row) {
      serialized++;
      return {'message': row};
    }, {'room_history_before': 'too large'});
    expect(serialized, lessThan(30));
    expect(await cache.read('room'), [
      {'id': 'saved'}
    ]);
    expect(await cache.read('room_history_before'), 'saved');
  });

  test('hot cache evicts whole pages beyond its 100 item working set',
      () async {
    final old = await Hive.openBox<dynamic>('messages');
    await old.put('first', List.filled(60, 'first'));
    await old.put('second', List.filled(60, 'second'));
    final cache =
        HistoryStorage(temporary.path).scope('messages', isCurrent: () => true);

    expect(await cache.read('first'), List.filled(60, 'first'));
    expect(await cache.read('second'), List.filled(60, 'second'));
    await old.put('first', ['updated']);

    expect(await cache.read('first'), ['updated']);
    expect(old.get('second'), List.filled(60, 'second'));
  });

  test('a malformed nested list count leaves the file intact', () async {
    final file = File('${temporary.path}/messages.hive');
    final ledger = ByteData(16)
      ..setUint32(0, 16, Endian.little)
      ..setUint8(4, 1)
      ..setUint8(5, 1)
      ..setUint8(6, 0x72)
      ..setUint8(7, 10)
      ..setUint32(8, 0xffffffff, Endian.little);
    await file.writeAsBytes(ledger.buffer.asUint8List());
    final cache =
        HistoryStorage(temporary.path).scope('messages', isCurrent: () => true);

    await expectLater(cache.read('r'), throwsA(isA<FormatException>()));
    expect(Hive.isBoxOpen('messages'), isFalse);
    expect(await file.readAsBytes(), ledger.buffer.asUint8List());
  });

  test('deletion past the file cap suppresses stale room data after reopen',
      () async {
    var messages = await Hive.openBox<dynamic>('messages');
    var prefs = await Hive.openBox<dynamic>('preferences');
    await messages.put('deleted-room', [
      {'text': 'old'}
    ]);
    await messages.put('other-room', [
      {'text': 'keep'}
    ]);
    final cache = HistoryCache(
      () async => messages,
      isCurrent: () => true,
      invalidations: prefs,
      reserveWrite: (_, __, ___) async {
        throw const FormatException('Synthetic history file cap');
      },
    );
    expect(await cache.read('deleted-room'), [
      {'text': 'old'}
    ]);
    await expectLater(cache.delete('deleted-room'), throwsFormatException);
    expect(await cache.read('deleted-room'), isNull);
    await Hive.close();
    messages = await Hive.openBox<dynamic>('messages');
    prefs = await Hive.openBox<dynamic>('preferences');
    final reopened = HistoryCache(() async => messages,
        isCurrent: () => true, invalidations: prefs);
    expect(messages.get('deleted-room'), [
      {'text': 'old'}
    ]);
    expect(await reopened.read('deleted-room'), isNull);
    expect(await reopened.read('other-room'), [
      {'text': 'keep'}
    ]);
    await reopened.putAll({
      'deleted-room': [
        {'text': 'new'}
      ]
    });
    expect(await reopened.read('deleted-room'), [
      {'text': 'new'}
    ]);
  });
}
