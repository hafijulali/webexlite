import 'dart:async';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/database_backup_import.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';
import 'package:webexlite/init.dart' as app;

class _ObservedBox implements Box<dynamic> {
  final entries = <String, dynamic>{};
  final reads = <String>[];

  @override
  bool get isOpen => true;

  @override
  Iterable<dynamic> get keys => entries.keys;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads.add(key as String);
    return entries[key] ?? defaultValue;
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> values) async {
    entries.addAll(values.cast<String, dynamic>());
  }

  @override
  bool containsKey(dynamic key) => entries.containsKey(key);

  @override
  Future<void> delete(dynamic key) async => entries.remove(key);

  @override
  Future<void> flush() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FailProjectionWrite implements LazyBox<dynamic> {
  _FailProjectionWrite(this.delegate, {this.failIndex = true});

  final LazyBox<dynamic> delegate;
  final bool failIndex;
  var failed = false;

  @override
  bool containsKey(dynamic key) => delegate.containsKey(key);

  @override
  Iterable<dynamic> get keys => delegate.keys;

  @override
  Future<void> deleteAll(Iterable<dynamic> keys) => delegate.deleteAll(keys);

  @override
  Future<dynamic> get(dynamic key, {dynamic defaultValue}) =>
      delegate.get(key, defaultValue: defaultValue);

  @override
  Future<void> delete(dynamic key) => delegate.delete(key);

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    if (entries.containsKey(RoomInboxCache.indexKey) == failIndex) {
      failed = true;
      throw StateError('injected projection publication failure');
    }
    await delegate.putAll(entries);
  }

  @override
  Future<void> flush() => delegate.flush();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Room room(String id, {String? title}) => Room(
    id: id,
    title: title ?? 'title $id',
    type: 'group',
    creatorId: 'owner',
    created: '2020-01-01',
    classificationId: 'cold');

class _OfflineApi implements WebexApis {
  VoidCallback? onRooms;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  @override
  Future<Map<String, dynamic>> getRooms({
    String? teamId,
    String? type,
    String? sortBy,
    int? max,
    String? search,
  }) async {
    onRooms?.call();
    return {'message': 'offline'};
  }
}

void main() {
  for (final minutes in [null, 30]) {
    test('the room cache uses the saved short interval $minutes', () async {
      final hot = _ObservedBox();
      final cold = _ObservedBox();
      final cache = RoomInboxCache(
          HistoryCache(() async => hot, isCurrent: () => true),
          HistoryCache(() async => cold, isCurrent: () => true));
      final saved = room('saved');
      final fetchedAt = DateTime.now()
          .subtract(const Duration(minutes: 20))
          .millisecondsSinceEpoch;
      await cache.persist(
          order: [InboxRoomReference.fresh(saved)],
          rooms: [saved],
          cursor: null,
          fetchedAt: fetchedAt);
      expect((await cache.readIndex())?.fetchedAt, fetchedAt);
      expect((await cache.readColdIndex())?.fetchedAt, fetchedAt);
      final originalSettings = app.settingsDatabase;
      app.settingsDatabase = _ObservedBox()
        ..entries['CacheExpiryTime'] = minutes;
      final api = _OfflineApi();
      var requests = 0;
      api.onRooms = () => requests++;
      final waitingForPaint = Completer<void>();
      final painted = Completer<void>();
      final bloc = RoomsBloc(
          webexApis: api,
          inboxCache: cache,
          beforeInitialRefresh: () {
            waitingForPaint.complete();
            return painted.future;
          });
      addTearDown(() async {
        if (!painted.isCompleted) painted.complete();
        await bloc.close();
        app.settingsDatabase = originalSettings;
      });
      final settled = bloc.stream
          .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
      bloc.add(const LoadRooms());
      await waitingForPaint.future.timeout(const Duration(seconds: 2));
      bool networkReady = false;
      unawaited(bloc.initialNetworkReady.then((_) => networkReady = true));
      await Future<void>.delayed(Duration.zero);
      expect(networkReady, isFalse);
      expect(requests, 0);
      painted.complete();
      final state = await settled as RoomsLoaded;
      expect(state.roomRows.single.id, 'saved');
      final automaticRequests = minutes == null ? 1 : 0;
      expect(requests, automaticRequests);
      await bloc.refresh();
      expect(requests, automaticRequests + 1);
      expect((await cache.readIndex())?.order.single.id, 'saved');
    });
  }

  test('index, visible summary, and explicit full room are separate reads',
      () async {
    final hot = _ObservedBox();
    final cold = _ObservedBox();
    var current = true;
    final cache = RoomInboxCache(
      HistoryCache(() async => hot, isCurrent: () => current),
      HistoryCache(() async => cold, isCurrent: () => current),
    );
    final rooms = List.generate(30, (index) => room('room-$index'));
    await cache.persist(
        order: rooms.map(InboxRoomReference.fresh),
        rooms: rooms,
        cursor: 'next');
    expect(cold.entries, isNot(contains(RoomInboxCache.legacyRoomsKey)));

    final index = (await cache.readIndex())!;
    expect(index.order, hasLength(30));
    expect(index.cursor, 'next');
    expect(hot.reads, [RoomInboxCache.indexKey]);
    expect(cold.reads, isEmpty);

    final summary = await cache.readSummary(index.order.first.id);
    expect(summary?.title, 'title room-0');
    expect(summary?.classificationId, isNull);
    expect(hot.reads, hasLength(2));
    expect(cold.reads, isEmpty);

    expect((await cache.readFull('room-0'))?.classificationId, 'cold');
    expect(cold.reads, [RoomInboxCache.fullRoomKey('room-0')]);
    current = false;
    expect(await cache.readSummary('room-1'), isNull);
    expect(await cache.readFull('room-1'), isNull);
    expect(hot.reads, hasLength(2));
    expect(cold.reads, hasLength(1));
  });

  test(
      'restore can use cold order without reading stale summaries or legacy rows',
      () async {
    final hot = _ObservedBox();
    final cold = _ObservedBox();
    final cache = RoomInboxCache(
      HistoryCache(() async => hot, isCurrent: () => true),
      HistoryCache(() async => cold, isCurrent: () => true),
    );
    final saved = room('old').toJson();
    cold.entries[RoomInboxCache.legacyRoomsKey] = [saved];
    await cache.persist(
        order: [InboxRoomReference.fresh(room('new'))],
        rooms: [room('new')],
        cursor: 'continuation');
    expect(cold.entries[RoomInboxCache.legacyRoomsKey], [saved]);

    hot.entries.remove(RoomInboxCache.indexKey);
    final restored = (await cache.readColdIndex())!;
    expect(restored.cursor, 'continuation');
    expect(restored.order.single.id, 'new');
    expect(restored.order.single.indexed, isFalse);
    expect((await cache.readFull('new'))?.title, 'title new');
    expect(hot.reads, isEmpty);
    expect(cold.reads, isNot(contains(RoomInboxCache.legacyRoomsKey)));
    expect(await cache.readLegacyRows(), [saved]);
  });

  group('native offline reopen', () {
    const uid = '11111111-1111-4111-8111-111111111111';
    final hotName = AccountStorage.namespace(uid, 'rooms_inbox');
    final coldName = AccountStorage.namespace(uid, 'rooms');
    late Directory directory;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('inbox-restore-');
      Hive.init(directory.path);
    });

    tearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });

    RoomInboxCache cache(HistoryStorage history) => RoomInboxCache(
        history.scope(hotName, isCurrent: () => true),
        history.scope(coldName, isCurrent: () => true));

    Future<void> reopenOffline(List<String> ids, String? cursor,
        {Directory? restoredDirectory}) async {
      await Hive.close();
      final bloc = RoomsBloc(
          webexApis: _OfflineApi(),
          inboxCache:
              cache(HistoryStorage((restoredDirectory ?? directory).path)));
      try {
        final loaded = bloc.stream
            .where((state) => state is RoomsLoaded && !state.isRefreshing)
            .first;
        bloc.add(const LoadRooms());
        final result =
            await loaded.timeout(const Duration(seconds: 5)) as RoomsLoaded;
        expect(result.roomRows.map((row) => row.reference.id), ids);
        expect(result.nextLink, cursor);
        for (final row in result.roomRows) {
          expect((await row.loadSummary())?.title, 'title ${row.reference.id}');
          expect((await row.openRoom())?.classificationId, 'cold');
        }
      } finally {
        await bloc.close();
      }
    }

    test('cold journal is never opened to paint healthy native summaries',
        () async {
      final history = HistoryStorage(directory.path);
      final before = room('cached');
      await cache(history).persist(
          order: [InboxRoomReference.fresh(before)],
          rooms: [before],
          cursor: null);
      await Hive.close();
      final cold = File('${directory.path}/$coldName.hive');
      await cold.writeAsBytes([1, 2, 3]);
      final offline = cache(HistoryStorage(directory.path));
      final index = await offline.readIndex();
      expect(index?.order.single.id, 'cached');
      expect((await offline.readSummary('cached'))?.title, 'title cached');
      expect(Hive.isBoxOpen(coldName), isFalse);
      expect(await cold.readAsBytes(), [1, 2, 3]);
    });

    test('final hot publish failure reopens the committed new cold order',
        () async {
      final history = HistoryStorage(directory.path);
      final before = room('old');
      final added = room('added');
      await cache(history).persist(
          order: [InboxRoomReference.fresh(before)],
          rooms: [before],
          cursor: 'old-cursor');
      final failing = _FailProjectionWrite(Hive.lazyBox<dynamic>(hotName));
      final writer = RoomInboxCache(
          HistoryCache(() async => failing, isCurrent: () => true),
          history.scope(coldName, isCurrent: () => true));
      await expectLater(
          writer.persist(order: [
            InboxRoomReference.fresh(before),
            InboxRoomReference.fresh(added)
          ], rooms: [
            added
          ], cursor: 'durable-cursor'),
          throwsStateError);
      expect(failing.failed, isTrue);
      expect((await writer.readColdIndex())?.cursor, 'durable-cursor');
      await reopenOffline(['old', 'added'], 'durable-cursor');
    });

    test('later page cannot republish an obsolete summary after a failed write',
        () async {
      final history = HistoryStorage(directory.path);
      final hot = history.scope(hotName, isCurrent: () => true);
      final cold = history.scope(coldName, isCurrent: () => true);
      final inbox = RoomInboxCache(hot, cold);
      final before = room('updated', title: 'stale title');
      final after = room('updated');
      final next = room('next');
      await inbox.persist(
          order: [InboxRoomReference.fresh(before)],
          rooms: [before],
          cursor: 'before');
      final failing = _FailProjectionWrite(Hive.lazyBox<dynamic>(hotName),
          failIndex: false);
      await expectLater(
          RoomInboxCache(
                  HistoryCache(() async => failing, isCurrent: () => true),
                  cold)
              .persist(
                  order: [InboxRoomReference.fresh(after)],
                  rooms: [after],
                  cursor: 'next'),
          throwsStateError);
      expect(failing.failed, isTrue);
      await inbox.persist(order: [
        InboxRoomReference.fresh(after),
        InboxRoomReference.fresh(next),
      ], rooms: [
        next
      ], cursor: 'saved');
      await reopenOffline(['updated', 'next'], 'saved');
    });

    test('room churn retains durable rows and retires obsolete hot summaries',
        () async {
      final history = HistoryStorage(directory.path);
      final inbox = cache(history);
      for (var i = 0; i < 12; i++) {
        final entry = room('room-$i');
        await inbox.persist(
            order: [InboxRoomReference.fresh(entry)],
            rooms: [entry],
            cursor: null);
      }
      final hot = Hive.lazyBox<dynamic>(hotName);
      expect(hot.keys.length, 2);
      expect((await inbox.readFull('room-0'))?.classificationId, 'cold');
      await reopenOffline(['room-11'], null);
    });

    for (final rejection in ['oversized', 'compaction', 'checksum']) {
      test(
          'rejected hot journal does not stop cold publication or restore '
          '($rejection)', () async {
        final initial = HistoryStorage(directory.path);
        final before = room('before');
        await cache(initial).persist(
            order: [InboxRoomReference.fresh(before)],
            rooms: [before],
            cursor: 'before');
        await Hive.close();
        final hot = File('${directory.path}/$hotName.hive');
        final companion = File('${directory.path}/$hotName.hivec');
        if (rejection == 'compaction') {
          await companion.writeAsBytes([1, 2, 3]);
        } else if (rejection == 'oversized') {
          final output = await hot.open(mode: FileMode.append);
          await output.truncate(8 * 1024 * 1024 + 1);
          await output.close();
        } else {
          final bytes = await hot.readAsBytes();
          bytes[bytes.length - 1] ^= 0xff;
          await hot.writeAsBytes(bytes);
        }
        final previousLength = await hot.length();
        final reopened = HistoryStorage(directory.path);
        await app
            .invalidateRoomsInboxForRestore([uid], accountStorage: reopened);
        final added = room('added');
        await cache(reopened).persist(
            order: [InboxRoomReference.fresh(added)],
            rooms: [added],
            cursor: 'updated');
        expect(Hive.isBoxOpen(hotName), isFalse);
        expect(await hot.length(), previousLength);
        if (rejection == 'compaction') {
          expect(await companion.readAsBytes(), [1, 2, 3]);
        }
        await reopenOffline(['added'], 'updated');
      });
    }

    for (final mixed in [false, true]) {
      test('restores and reopens ${mixed ? 'mixed' : 'fresh-format'} cache',
          () async {
        final source = HistoryStorage(directory.path);
        final newRoom = room('restored');
        final oldRoom = room('legacy');
        if (mixed) {
          await source.scope(coldName, isCurrent: () => true).putAll({
            RoomInboxCache.legacyRoomsKey: [oldRoom.toJson()]
          });
        }
        await cache(source).persist(order: [
          InboxRoomReference.fresh(newRoom),
          if (mixed) const InboxRoomReference('legacy', null, indexed: false),
        ], rooms: [
          newRoom
        ], cursor: 'restored-cursor');
        final snapshot =
            await HistorySnapshotBudget().read(Hive.lazyBox<dynamic>(coldName));
        await Hive.close();

        final target = await directory.createTemp('target-');
        Hive.init(target.path);
        final history = HistoryStorage(target.path);
        final stale = room('stale');
        await cache(history).persist(
            order: [InboxRoomReference.fresh(stale)],
            rooms: [stale],
            cursor: 'stale-cursor');
        final settings = await Hive.openBox<dynamic>('settings');
        final catalog = await Hive.openBox<dynamic>('accounts');
        await app
            .invalidateRoomsInboxForRestore([uid], accountStorage: history);
        await DatabaseBackupImporter().restoreAll({
          'settings': {},
          'accounts': {},
          coldName: snapshot,
        }, {
          'settings': settings,
          'accounts': catalog,
          coldName: Hive.lazyBox<dynamic>(coldName),
        }, settingsBoxName: 'settings', catalogBoxName: 'accounts');
        await reopenOffline(
            ['restored', if (mixed) 'legacy'], 'restored-cursor',
            restoredDirectory: target);
      });
    }
  });

  testWidgets('paint indexed room before REST and read no hidden summaries',
      (tester) async {
    app.maxItems = 20;
    final hot = _ObservedBox();
    final cold = _ObservedBox();
    final cache = RoomInboxCache(
      HistoryCache(() async => hot, isCurrent: () => true),
      HistoryCache(() async => cold, isCurrent: () => true),
    );
    final rooms = List.generate(60, (index) => room('room-$index'));
    await tester.runAsync(() => cache.persist(
        order: rooms.map(InboxRoomReference.fresh),
        rooms: rooms,
        cursor: null));
    final api = _OfflineApi();
    final bloc = RoomsBloc(
      webexApis: api,
      inboxCache: cache,
      beforeInitialRefresh: () {
        final painted = Completer<void>();
        tester.binding.addPostFrameCallback((_) => painted.complete());
        tester.binding.ensureVisualUpdate();
        return painted.future;
      },
    );
    addTearDown(bloc.close);
    var requests = 0;
    var visibleBeforeRest = false;
    api.onRooms = () {
      requests++;
      visibleBeforeRest = find.text('title room-0').evaluate().isNotEmpty;
    };
    Room? opened;
    bloc.add(const LoadRooms());
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: Provider<LocalUnread?>.value(
        value: null,
        child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: MaterialApp(
              home: Scaffold(
                  body: SizedBox(
                      height: 350,
                      child:
                          RoomsPage(onRoomSelected: (room) => opened = room)))),
        ),
      ),
    ));
    for (var i = 0; i < 12 && requests == 0; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(requests, 1);
    expect(visibleBeforeRest, isTrue);
    expect(hot.reads, hasLength(lessThan(10)));
    expect(cold.reads, isEmpty);
    expect(find.text('title room-30'), findsNothing);

    await tester.tap(find.text('title room-0'));
    await tester.pumpAndSettle();
    expect(opened?.classificationId, 'cold');
    expect(cold.reads, [RoomInboxCache.fullRoomKey('room-0')]);

    final visibleReads = hot.reads.length;
    await tester.drag(find.byType(ListView), const Offset(0, -650));
    await tester.pumpAndSettle();
    expect(hot.reads.length, greaterThan(visibleReads));
    expect(cold.reads, hasLength(1));
    expect(requests, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
