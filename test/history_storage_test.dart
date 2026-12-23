import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/services/history_segments.dart';
import 'package:webexlite/core/services/database_capacity.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';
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

  test('failed inbox open can be retried and concurrent callers join',
      () async {
    final file = File('${temporary.path}/rooms_inbox.hive');
    await file.writeAsBytes([1, 2, 3, 4, 5]);
    final storage = HistoryStorage(temporary.path);
    await expectLater(
        storage.open('rooms_inbox'), throwsA(isA<HistoryProjectionRejected>()));
    await file.delete();
    final opened = await Future.wait([
      storage.open('rooms_inbox'),
      storage.open('rooms_inbox'),
    ]);
    expect(opened.first, same(opened.last));
    await opened.first.close();
    final reopened = await storage.open('rooms_inbox');
    expect(reopened.isOpen, isTrue);
    expect(reopened, isNot(same(opened.first)));
  });

  test('cache reads join, clear failures and discard old account results',
      () async {
    final box = await Hive.openBox<dynamic>('read_fixture');
    await box.put('head', [1, 2, 3]);
    var current = true;
    var attempts = 0;
    var opening = Completer<Box<dynamic>>();
    final cache = HistoryCache(() {
      attempts++;
      return opening.future;
    }, isCurrent: () => current);
    final first = cache.read('head');
    final second = cache.read('head');
    final failures = Future.wait([
      expectLater(first, throwsStateError),
      expectLater(second, throwsStateError),
    ]);
    opening.completeError(StateError('temporary failure'));
    await failures;
    expect(attempts, 1);

    opening = Completer<Box<dynamic>>();
    final retry = cache.read('head');
    final joinedRetry = cache.read('head');
    current = false;
    opening.complete(box);
    expect(await Future.wait([retry, joinedRetry]), [null, null]);
    expect(attempts, 2);
    final newCache = HistoryCache(() async => box, isCurrent: () => true);
    expect(await newCache.read('head'), [1, 2, 3]);
  });

  test('startup chat clear masks one account’s downloads and preserves data',
      () async {
    const account = '11111111-1111-4111-8111-111111111111';
    const other = '22222222-2222-4222-8222-222222222222';
    String name(String logical) => AccountStorage.namespace(account, logical);

    final legacy = await Hive.openBox<dynamic>(name('messages'));
    await legacy.putAll({
      'room': ['downloaded message'],
      'room_cached_at': 1,
      'unknown-local-value': 'keep',
    });
    await legacy.close();
    final storage = HistoryStorage(temporary.path, segmentRecords: true);
    await storage.scope(name('messages'), isCurrent: () => true).putAll({
      'message-head-v1:room': 'cached head',
      'message-page-v1:next': 'cached page',
    });
    await storage.scope(name('rooms'), isCurrent: () => true).putAll({
      'rooms': ['downloaded room'],
      'inbox.v1.room:room': 'cached room detail',
      'unknown-room-value': 'keep',
    });
    final otherName = AccountStorage.namespace(other, 'rooms');
    await storage.scope(otherName, isCurrent: () => true).putAll({
      'rooms': ['other account'],
    });
    final settings = await Hive.openBox<dynamic>('settings');
    await settings.put('Token', 'synthetic');
    final drafts = await Hive.openBox<dynamic>(name('drafts'));
    await drafts.put('room', 'keep this draft');
    final inbox = File('${temporary.path}/${name('rooms_inbox')}.hive');
    await inbox.writeAsBytes([1, 2, 3]);

    await HistoryStorage(temporary.path, segmentRecords: true)
        .clearDownloadedChatCache(accountUid: account);
    expect(await inbox.exists(), isFalse);
    final original = temporary.listSync().whereType<File>().singleWhere(
        (file) => file.path.startsWith('${inbox.path}.cache-recovery-'));
    expect(await original.readAsBytes(), [1, 2, 3]);
    expect(settings.get('Token'), 'synthetic');
    expect(drafts.get('room'), 'keep this draft');

    await Hive.close();
    Hive.init(temporary.path);
    await HistoryStorage(temporary.path, segmentRecords: true)
        .clearDownloadedChatCache(accountUid: account);
    final reopened = HistoryStorage(temporary.path, segmentRecords: true);
    final messages = reopened.scope(name('messages'), isCurrent: () => true);
    final rooms = reopened.scope(name('rooms'), isCurrent: () => true);
    expect(await messages.read('room'), isNull);
    expect(await messages.read('message-head-v1:room'), isNull);
    expect(await messages.read('message-page-v1:next'), isNull);
    expect(await messages.read('unknown-local-value'), 'keep');
    expect(await rooms.read('rooms'), isNull);
    expect(await rooms.read('inbox.v1.room:room'), isNull);
    expect(await rooms.read('unknown-room-value'), 'keep');
    expect(await reopened.scope(otherName, isCurrent: () => true).read('rooms'),
        ['other account']);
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

  test(
      'all native logical histories read selected records without scanning '
      'another bank or the legacy journal', () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    final samples = <String, dynamic>{
      'rooms': {'id': 'visible', 'title': 'Offline room'},
      'messages': {
        'rows': [
          {'id': 'message'}
        ],
        'next': 'message-page-v1:tail'
      },
      'people': {'id': 'person', 'displayName': 'Offline person'},
      'calls': [
        {'id': 'call'}
      ],
      'meetings': [
        {'id': 'meeting'}
      ],
      'search': [
        {'id': 'result'}
      ],
      'webexlite': Uint8List.fromList([1, 2, 3]),
    };
    final history = HistoryStorage(temporary.path, segmentRecords: true);
    for (final entry in samples.entries) {
      final name = AccountStorage.namespace(uid, entry.key);
      final legacy = await Hive.openBox<dynamic>(name);
      await legacy.put('old', {'id': 'retained'});
      await legacy.close();
      final original = File('${temporary.path}/$name.hive');
      final originalBytes = await original.readAsBytes();

      final writer = history.scope(name, isCurrent: () => true);
      final folder = Directory('${temporary.path}/history-segments-v1/$name');
      Future<List<File>> records() => folder
          .list()
          .where((item) => item is File && item.path.endsWith('.hive'))
          .cast<File>()
          .toList();
      await writer.putAll({'selected': entry.value});
      final selected = (await records()).single.path;
      await writer.putAll({'unrelated': 'offscreen'});
      final unrelated =
          (await records()).singleWhere((file) => file.path != selected);
      final invalid = Uint8List(16)..[0] = 0xff;
      await unrelated.writeAsBytes(invalid);

      final fresh = HistoryStorage(temporary.path, segmentRecords: true)
          .scope(name, isCurrent: () => true);
      expect(await fresh.read('selected'), entry.value, reason: entry.key);
      expect(await fresh.containsKey('selected'), isTrue, reason: entry.key);
      expect(await fresh.values(limit: 1).toList(), [entry.value],
          reason: entry.key);
      expect(Hive.isBoxOpen(name), isFalse, reason: entry.key);
      expect(await unrelated.readAsBytes(), invalid, reason: entry.key);
      await expectLater(fresh.read('unrelated'), throwsFormatException);
      expect(await fresh.readRebuildable('unrelated'), isNull);
      expect(await fresh.readRebuildable('selected'), entry.value);
      expect(await unrelated.readAsBytes(), invalid);
      expect(Hive.isBoxOpen(name), isFalse, reason: entry.key);
      expect(await fresh.read('old'), {'id': 'retained'}, reason: entry.key);
      expect(await original.readAsBytes(), originalBytes, reason: entry.key);
    }
  });

  test('queued segmented search clear respects the account generation',
      () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    final name = AccountStorage.namespace(uid, 'search');
    final legacy = await Hive.openBox<dynamic>(name);
    await legacy.put('legacy', 'old query');
    final journal = File(legacy.path!);
    await legacy.flush();
    final original = await journal.readAsBytes();
    final enteredLegacy = Completer<void>();
    final releaseLegacy = Completer<void>();
    var legacyOpens = 0;
    final box = openSegmentedHistory(temporary.path, name, () async {
      if (++legacyOpens == 1) {
        enteredLegacy.complete();
        await releaseLegacy.future;
      }
      return legacy;
    });
    await box.put('indexed', 'new query');

    var generation = 1;
    final originalGeneration = generation;
    final clearHasPassedScopeChecks = Completer<void>();
    var scopeChecks = 0;
    final previousAccount = HistoryCache(() async => box, isCurrent: () {
      if (++scopeChecks == 2) clearHasPassedScopeChecks.complete();
      return generation == originalGeneration;
    });

    // Hold the real native namespace queue while clear reaches the storage
    // layer with the old generation. Account switch happens before publication.
    final read = box.logicalKeys();
    await enteredLegacy.future;
    final clear = previousAccount.clear();
    await clearHasPassedScopeChecks.future;
    generation++;
    releaseLegacy.complete();

    expect(await read, unorderedEquals(['indexed', 'legacy']));
    await clear;
    expect(legacyOpens, 1,
        reason: 'Clear never enumerates the legacy journal.');
    final reloaded = HistoryStorage(temporary.path, segmentRecords: true)
        .scope(name, isCurrent: () => true);
    expect(await reloaded.read('indexed'), 'new query');
    expect(await reloaded.read('legacy'), 'old query');

    final owner = HistoryCache(() async => box, isCurrent: () => true);
    await owner.clear();
    expect(legacyOpens, 1,
        reason: 'An authorized clear also skips enumeration.');
    expect(await box.logicalKeys(), isEmpty);
    expect(await journal.readAsBytes(), original);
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

  test('native inbox journal stays small across repeated changed refreshes',
      () async {
    final history = HistoryStorage(temporary.path);
    final cache = history.scope('rooms_inbox', isCurrent: () => true);
    final file = File('${temporary.path}/rooms_inbox.hive');
    final payload = 'x' * (64 * 1024);
    await cache.afterInboxPaint();
    for (var index = 0; index < 65; index++) {
      await cache.putAll({'summary': '$index$payload'});
    }
    await cache.flush();
    expect(await file.length(), lessThan(3 * 1024 * 1024));
    await Hive.close();
    final reopened = HistoryStorage(temporary.path)
        .scope('rooms_inbox', isCurrent: () => true);
    expect(await reopened.read('summary'), '64$payload');
  });

  test('native inbox defers routine compaction before the first paint',
      () async {
    final history = HistoryStorage(temporary.path);
    final cache = history.scope('rooms_inbox', isCurrent: () => true);
    final file = File('${temporary.path}/rooms_inbox.hive');
    final payload = 'x' * (64 * 1024);
    for (var index = 0; index < 65; index++) {
      await cache.putAll({'summary': '$index$payload'});
    }
    await cache.flush();
    expect(await file.length(), greaterThan(2 * 1024 * 1024));
    await cache.afterInboxPaint();
    expect(await file.length(), lessThan(128 * 1024));
    expect(await cache.read('summary'), '64$payload');
  });

  test('before first paint the hard write limit can reclaim stale inbox bytes',
      () async {
    final history = HistoryStorage(temporary.path);
    final cache = history.scope('rooms_inbox', isCurrent: () => true);
    final file = File('${temporary.path}/rooms_inbox.hive');
    final payload = Uint8List(192 * 1024);
    for (var index = 0; index < 50; index++) {
      payload[0] = index;
      await cache.putAll({'summary': payload});
    }
    await cache.flush();
    expect(await file.length(), lessThan(4 * 1024 * 1024));
    expect((await cache.read('summary') as Uint8List).first, 49);
  });

  test('an inbox write that cannot fit avoids emergency compaction', () async {
    const mib = 1024 * 1024;
    final history = HistoryStorage(temporary.path);
    final cache = history.scope('rooms_inbox', isCurrent: () => true);
    final file = File('${temporary.path}/rooms_inbox.hive');
    for (var index = 0; index < 5; index++) {
      await cache.putAll({'room:$index': Uint8List(mib)..[0] = index});
    }
    await cache.putAll({'room:0': Uint8List(mib)..[0] = 42});
    await cache.flush();
    final before = await file.length();
    expect(before, greaterThan(6 * mib));

    await expectLater(
        cache.putAll({'incoming': Uint8List(3 * mib)}),
        throwsA(isA<DatabaseCapacityFailure>()
            .having((error) => error.store, 'store', 'rooms_inbox')
            .having((error) => error.projected, 'projected bytes',
                greaterThan(8 * mib))));
    expect(await file.length(), before);
    expect((await cache.read('room:0') as Uint8List).first, 42);
    expect((await cache.read('room:4') as Uint8List).first, 4);
    expect(await cache.read('incoming'), isNull);
  });

  test('inbox compaction measures stale bytes and skips a mostly live file',
      () async {
    final history = HistoryStorage(temporary.path);
    final cache = history.scope('rooms_inbox', isCurrent: () => true);
    final file = File('${temporary.path}/rooms_inbox.hive');
    final payload = 'x' * (64 * 1024);
    for (var index = 0; index < 40; index++) {
      await cache.putAll({'summary:$index': payload});
    }
    await cache.putAll({'summary:0': 'new$payload'});
    await cache.flush();
    final before = await file.length();
    expect(before, greaterThan(2 * 1024 * 1024));
    await cache.afterInboxPaint();
    expect(await file.length(), before);
  });

  test('inbox maintenance opens no hidden box and fences a queued old scope',
      () async {
    final history = HistoryStorage(temporary.path);
    var active = true;
    final cache = history.scope('rooms_inbox', isCurrent: () => active);
    await cache.afterInboxPaint();
    expect(Hive.isBoxOpen('rooms_inbox'), isFalse);
    // Prepare a stale projection for a separate scope that has not painted.
    final unpainted = history.scope('rooms_inbox', isCurrent: () => active);
    final payload = 'x' * (64 * 1024);
    for (var index = 0; index < 40; index++) {
      await unpainted.putAll({'summary': '$index$payload'});
    }
    await unpainted.flush();
    final file = File('${temporary.path}/rooms_inbox.hive');
    final before = await file.length();
    expect(before, greaterThan(2 * 1024 * 1024));
    final release = Completer<void>();
    final previousWrite = history.runExclusive(() => release.future);
    final maintenance = unpainted.afterInboxPaint();
    active = false;
    release.complete();
    await previousWrite;
    await maintenance;
    expect(await file.length(), before);
  });

  test('native inbox refuses an oversized projection without opening it',
      () async {
    final file = File('${temporary.path}/rooms_inbox.hive');
    final sink = await file.open(mode: FileMode.write);
    await sink.truncate(8 * 1024 * 1024 + 1);
    await sink.close();
    final history = HistoryStorage(temporary.path);
    await expectLater(
        history.open('rooms_inbox'),
        throwsA(isA<FormatException>().having(
            (error) => error.message, 'message', contains('read budget'))));
    expect(Hive.isBoxOpen('rooms_inbox'), isFalse);
    expect(await file.length(), 8 * 1024 * 1024 + 1);
  });

  test('legacy metadata remains readable when explicitly opened', () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    final name = AccountStorage.namespace(uid, 'people');
    final box = await Hive.openBox<dynamic>(name);
    final payload = Uint8List(4 * 1024 * 1024 + 1);
    await box.put('old', payload);
    await box.close();

    final history = HistoryStorage(temporary.path);
    final stores = AccountStorage(historyStorage: history);
    await stores.open(uid);
    expect(Hive.isBoxOpen(name), isFalse);
    final opened = await stores.openAll(uid);
    final read = await readBoxValue(opened['people']!, 'old') as Uint8List;
    expect(read.length, payload.length);
    history.invalidateWriteBudgets();
    final cache =
        history.scope(name, isCurrent: () => true, legacyMetadata: true);
    await cache.putAll({'new': 'usable after restore'});
    expect(await cache.read('new'), 'usable after restore');
  });

  test('an expired account never reads or opens a deferred box', () async {
    final cache = HistoryStorage(temporary.path)
        .scope('messages', isCurrent: () => false);
    expect(await cache.read('room'), isNull);
    await cache.putAll({
      'room': ['unauthorized']
    });
    await cache.flush();
    expect(Hive.isBoxOpen('messages'), isFalse);
  });

  test('explicit backup retains old and keyed room rows without the projection',
      () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    final name = AccountStorage.namespace(uid, 'rooms');
    final box = await Hive.openBox<dynamic>(name);
    final legacy = [
      {'id': 'old', 'title': 'Retained history'}
    ];
    final full = {'id': 'full', 'title': 'Full keyed row'};
    final key = RoomInboxCache.fullRoomKey('full');
    await box.putAll({RoomInboxCache.legacyRoomsKey: legacy, key: full});
    await box.close();

    final stores =
        AccountStorage(historyStorage: HistoryStorage(temporary.path));
    final opened = await stores.openAll(uid);
    expect(opened.keys, unorderedEquals(AccountStorage.logicalNames));
    expect(
        Hive.isBoxOpen(AccountStorage.namespace(uid, 'rooms_inbox')), isFalse);
    expect(await HistorySnapshotBudget().read(opened['rooms']!),
        {RoomInboxCache.legacyRoomsKey: legacy, key: full});
  });

  test(
      'restore invalidates affected projection indexes and retains source rows',
      () async {
    useLegacyDatabases = true;
    addTearDown(() => useLegacyDatabases = false);
    const restoredUid = '11111111-1111-4111-8111-111111111111';
    const untouchedUid = '22222222-2222-4222-8222-222222222222';
    final restoredName = AccountStorage.namespace(restoredUid, 'rooms_inbox');
    final untouchedName = AccountStorage.namespace(untouchedUid, 'rooms_inbox');
    final restoredRooms = [
      {'id': 'old', 'title': 'Retained history'}
    ];
    final rooms = await Hive.openBox<dynamic>('rooms');
    await rooms.put(RoomInboxCache.legacyRoomsKey, restoredRooms);
    await rooms.close();
    for (final name in ['rooms_inbox', restoredName, untouchedName]) {
      final projection = await Hive.openBox<dynamic>(name);
      await projection.putAll({
        RoomInboxCache.indexKey: {'version': 1},
        'summary': {'id': 'old'}
      });
      await projection.close();
    }

    await app.openStartupDatabases(
      directory: temporary.path,
      catalogOpener: () => Hive.openBox<dynamic>('accounts'),
    );
    await app.invalidateRoomsInboxForRestore(const [restoredUid],
        accountStorage: HistoryStorage(temporary.path));
    expect(Hive.isBoxOpen('rooms'), isFalse);
    expect(Hive.isBoxOpen(untouchedName), isFalse);
    for (final name in ['rooms_inbox', restoredName]) {
      final reopened = Hive.lazyBox<dynamic>(name);
      expect(await reopened.get(RoomInboxCache.indexKey), isNull);
      expect(await reopened.get('summary'), {'id': 'old'});
    }
    final untouched = await Hive.openBox<dynamic>(untouchedName);
    expect(untouched.get(RoomInboxCache.indexKey), {'version': 1});
    final stores = await app.openLegacyBackupBoxes();
    expect(await readBoxValue(stores['rooms']!, RoomInboxCache.legacyRoomsKey),
        restoredRooms);
  });

  test('startup defers optional settings maintenance while restore is pending',
      () async {
    final settings = await Hive.openBox<dynamic>('settings',
        compactionStrategy: (_, __) => false);
    await settings.put('obsolete', Uint8List(12 * 1024 * 1024));
    await settings.delete('obsolete');
    await settings.put('live', Uint8List(22 * 1024 * 1024));
    await settings.close();
    final control = await Hive.openBox<dynamic>('restore_control');
    await control.put('pending', {'schemaVersion': 1, 'uids': <String>[]});
    await control.close();
    final journal = File('${temporary.path}/settings.hive');
    final before = await journal.length();

    Future<void> startup() => app.openStartupDatabases(
          directory: temporary.path,
          catalogOpener: () => Hive.openBox<dynamic>('accounts'),
        );
    await startup();
    expect(await journal.length(), before);
    expect(app.databaseRestoreNeedsRecovery, isTrue);
    await app.restoreControlDatabase!.delete('pending');
    await Hive.close();
    await startup();
    expect(await journal.length(), lessThan(before));
    expect(app.settingsDatabase!.containsKey('live'), isTrue);
  });

  test('a requested cache clear resumes on a fresh startup', () async {
    useLegacyDatabases = true;
    addTearDown(() => useLegacyDatabases = false);
    final settings = await Hive.openBox<dynamic>('settings');
    await settings.put('Token', 'synthetic-legacy');
    await settings.close();
    final chats = HistoryStorage(temporary.path, segmentRecords: true)
        .scope('rooms', isCurrent: () => true);
    await chats.putAll({
      'rooms': ['old cache']
    });
    Future<void> startup() => app.openStartupDatabases(
          directory: temporary.path,
          catalogOpener: () => Hive.openBox<dynamic>('accounts'),
        );
    await startup();
    final scope = app.startupChatCacheScope!;
    await app.requestStartupChatCacheClear(scope);
    expect(await chats.read('rooms'), ['old cache']);
    await Hive.close();
    await startup();
    final reopened = HistoryStorage(temporary.path, segmentRecords: true)
        .scope('rooms', isCurrent: () => true);
    expect(await reopened.read('rooms'), isNull);
    expect(app.settingsDatabase!.get('Token'), 'synthetic-legacy');
    expect(app.startupChatCacheNotice, contains('were cleared'));
    await Hive.close();
    await startup();
    expect(app.startupChatCacheNotice, isNull);
  });

  test('startup and active account defer legacy and scoped history files',
      () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    final unsafeNames = {
      'messages',
      'calls',
      'meetings',
      'webexlite',
      'people',
      'search',
      'rooms',
      'rooms_inbox',
      ...const {'people', 'search', 'rooms', 'rooms_inbox'}
          .map((logical) => AccountStorage.namespace(uid, logical)),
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
    expect(app.legacyDatabaseBoxes, isEmpty);
    expect(account.boxes.keys, isNot(contains('messages')));
    expect(account.boxes.keys, isNot(contains('people')));
    expect(account.boxes.keys, isNot(contains('search')));
    expect(account.boxes.keys, isNot(contains('rooms')));
    expect(account.boxes.keys, isNot(contains('rooms_inbox')));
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
