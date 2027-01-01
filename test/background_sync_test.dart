import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/app_shell.dart';
import 'package:webexlite/core/services/background_sync.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/core/services/important_updates_interval.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

import 'local_unread_test.dart' show UnreadApi, unreadMessage, unreadRoom;

class _Api extends UnreadApi {
  final events = StreamController<Map<String, dynamic>>.broadcast();
  int connects = 0;
  int loads = 0;
  void Function(String)? onRequest;
  final roomMessages = <String, List<Message>>{};
  final failedMessageRooms = <String>{};
  final roomRequests = <String, int>{};

  @override
  Future<Map<String, dynamic>> getMe() {
    onRequest?.call('identity');
    return super.getMe();
  }

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    onRequest?.call('messages');
    requests++;
    roomRequests.update(roomId, (count) => count + 1, ifAbsent: () => 1);
    if (failedMessageRooms.contains(roomId)) throw StateError('offline');
    return {
      'items': (roomMessages[roomId] ?? messages)
          .map((message) => message.toJson())
          .toList()
    };
  }

  bool connectFails = false;
  Completer<void>? connection;
  Completer<Map<String, dynamic>>? roomsResponse;
  Completer<Map<String, dynamic>>? pageResponse;
  int activeRequests = 0;
  int peakRequests = 0;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => events.stream;
  @override
  Future<void> connectMercury() async {
    onRequest?.call('mercury');
    connects++;
    if (connectFails) throw StateError('offline');
    await connection?.future;
  }

  @override
  Future<Map<String, dynamic>> getRooms(
      {String? teamId,
      String? type,
      String? sortBy,
      int? max,
      String? search}) async {
    onRequest?.call('rooms');
    loads++;
    activeRequests++;
    if (activeRequests > peakRequests) peakRequests = activeRequests;
    try {
      return roomsResponse == null
          ? {
              'items': [unreadRoom(1).toJson()],
              'nextLink': 'next'
            }
          : await roomsResponse!.future;
    } finally {
      activeRequests--;
    }
  }

  @override
  Future<Map<String, dynamic>> getRoomsFromLink(String link) async {
    activeRequests++;
    if (activeRequests > peakRequests) peakRequests = activeRequests;
    try {
      return await pageResponse!.future;
    } finally {
      activeRequests--;
    }
  }

  void activity([String room = 'r']) => events.add({
        'data': {
          'eventType': 'conversation.activity',
          'activity': {
            'target': {'id': room}
          }
        }
      });
  void ready() => events.add({
        'data': {'eventType': 'mercury.buffer_state'}
      });
}

class _InboxCache extends Fake implements Box<dynamic> {
  _InboxCache(this.rows);

  final List<Map<String, dynamic>> rows;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      key == 'rooms' ? rows : defaultValue;

  @override
  Iterable<dynamic> get values => rows;

  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream.empty();
}

void main() {
  group('App shell startup', _appShellTests);
  group('Background sync', _backgroundSyncTests);
  group('Favorites cadence', _favoritesCadenceTests);
}

void _appShellTests() {
  for (final (cachedRows, label) in [
    (null, 'No favorites yet'),
    (<Map<String, dynamic>>[], 'No favorites yet'),
    ([unreadRoom(1, title: 'Cached inbox row').toJson()], 'Cached inbox row'),
  ]) {
    testWidgets('paints $label before startup reaches Webex', (tester) async {
      final oldRooms = app.roomsDatabase;
      final oldFavorites = app.favoritesDatabase;
      app.roomsDatabase = cachedRows == null ? null : _InboxCache(cachedRows);
      app.favoritesDatabase =
          cachedRows == null ? null : _InboxCache(cachedRows);
      app.currentPageIndex = 0;
      app.maxItems = 20;
      final api = _Api()..roomsResponse = Completer();
      var firstPaint = false;
      var watching = true;
      final requests = <(String, bool)>[];
      api.onRequest = (operation) => requests.add((operation, firstPaint));
      app.messageNotifications.bind(api);
      addTearDown(() async {
        watching = false;
        app.messageNotifications.endSession();
        app.roomsDatabase = oldRooms;
        app.favoritesDatabase = oldFavorites;
        if (!api.roomsResponse!.isCompleted) {
          api.roomsResponse!.complete({'items': []});
        }
        await api.events.close();
      });

      final target = find.text(label);
      void observePaint(Duration _) {
        if (!watching) return;
        if (target.evaluate().length == 1) {
          final viewport = tester.getRect(find.byType(RoomsPage));
          if (viewport.overlaps(tester.getRect(target))) {
            firstPaint = true;
            return;
          }
        }
        tester.binding.addPostFrameCallback(observePaint);
      }

      tester.binding.addPostFrameCallback(observePaint);
      await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api, child: const MaterialApp(home: AppShell())));
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump();
      }

      expect(firstPaint, isTrue);
      expect(
          requests,
          containsAll(
              [('rooms', true), ('mercury', true), ('identity', true)]));
      if (cachedRows?.isNotEmpty == true) {
        expect(requests, contains(('messages', true)));
      }
      expect(requests.where((request) => !request.$2), isEmpty);
      expect(target, findsOneWidget,
          reason: 'The initial REST response is still pending');
      await tester.pumpWidget(const SizedBox());
      api.roomsResponse!.complete({'items': []});
      await tester.pump();
    });
  }
}

void _backgroundSyncTests() {
  late _Api api;
  late LocalUnread unread;
  late RoomsBloc rooms;
  BackgroundSync? sync;
  Directory? directory;
  setUp(() {
    app.maxItems = 20;
    app.currentAccountGeneration = 0;
  });
  tearDown(() async {
    if (api.roomsResponse != null && !api.roomsResponse!.isCompleted) {
      api.roomsResponse!.complete({'items': []});
    }
    if (api.pageResponse != null && !api.pageResponse!.isCompleted) {
      api.pageResponse!.complete({'items': []});
    }
    sync?.dispose();
    sync = null;
    unread.dispose();
    await rooms.close();
    await api.events.close();
    await Hive.close();
    app.roomsDatabase = null;
    app.favoritesDatabase = null;
    app.accountPreferencesDatabase = null;
    app.databaseRestoreInProgress.value = false;
    if (directory != null) await directory!.delete(recursive: true);
    directory = null;
  });
  Future<void> start(WidgetTester tester, {bool connectFails = false}) async {
    api = _Api()..connectFails = connectFails;
    unread = LocalUnread(api: api);
    rooms = RoomsBloc(webexApis: api);
    sync = BackgroundSync(
        api: api,
        rooms: rooms,
        unread: unread,
        debounce: const Duration(milliseconds: 20),
        reconciliationPeriod: const Duration(seconds: 1));
    addTearDown(() => sync?.dispose());
    rooms.add(const LoadRooms(forceRefresh: true));
    await tester.pumpAndSettle();
    await unread.observeRooms(const []);
    expect(rooms.state, isA<RoomsLoaded>());
    expect((rooms.state as RoomsLoaded).rooms, hasLength(1));
    expect(api.requests, 1);
  }

  Future<void> storage() async {
    directory = await Directory.systemTemp.createTemp('webex-sync-');
    Hive.init(directory!.path);
    app.roomsDatabase = await Hive.openBox<dynamic>('rooms');
    await app.roomsDatabase!.putAll({
      'rooms': [unreadRoom(1).toJson()],
      'rooms_next_link': null,
      'rooms_cached_at': DateTime.now().millisecondsSinceEpoch,
    });
  }

  Future<void> customStorageSync() async {
    await storage();
    app.accountPreferencesDatabase = await Hive.openBox<dynamic>('preferences');
    final sections = ChatSections.capture();
    final section = await sections.create('Research');
    await sections.setRoom(section,
        Room.fromJson({...unreadRoom(1).toJson(), 'id': 'custom-only'}),
        included: true);
    api = _Api()
      ..roomMessages['custom-only'] = [unreadMessage(1, room: 'custom-only')];
    unread = LocalUnread(api: api, settings: app.accountPreferencesDatabase);
    rooms = RoomsBloc(webexApis: api)..add(const LoadRooms(forceRefresh: true));
    await rooms.stream.firstWhere((state) => state is RoomsLoaded);
    sync = BackgroundSync(
        api: api,
        rooms: rooms,
        unread: unread,
        debounce: const Duration(milliseconds: 20));
    await unread.observeRooms(const []);
  }

  test('cold custom-only chat is baselined and reconciled on incoming activity',
      () async {
    await customStorageSync();
    expect(api.roomRequests['custom-only'], 1);
    expect(unread.hasUnread('custom-only'), isFalse);
    expect((rooms.state as RoomsLoaded).rooms.map((room) => room.id), ['r']);
    api.roomMessages['custom-only'] = [unreadMessage(2, room: 'custom-only')];
    api.activity('custom-only');
    await rooms.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    await unread.observeRooms(const []);
    expect(unread.hasUnread('custom-only'), isTrue);
    expect(api.roomRequests['custom-only'], 2);
  });

  test(
      'custom membership changes reconcile without unrelated preferences loops',
      () async {
    await customStorageSync();
    api.roomMessages['added'] = [unreadMessage(1, room: 'added')];
    final sections = ChatSections.capture();
    await sections.setRoom(sections.sections.single.id,
        Room.fromJson({...unreadRoom(1).toJson(), 'id': 'added'}),
        included: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await unread.observeRooms(const []);
    expect(api.roomRequests['added'], 1);
    expect(unread.hasUnread('added'), isFalse);
    await sections.setRoom(sections.sections.single.id, unreadRoom(9),
        included: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await unread.observeRooms(const []);
    expect(api.roomRequests['r'], 1,
        reason: 'Loaded metadata wins over a stale saved section snapshot.');
    final scans = api.requests;
    await app.accountPreferencesDatabase!.put('unrelated-setting', true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(api.requests, scans);
    sync!.dispose();
    await sections.setRoom(sections.sections.single.id,
        Room.fromJson({...unreadRoom(1).toJson(), 'id': 'after-dispose'}),
        included: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(api.roomRequests['after-dispose'], isNull);
  });

  test('custom membership is ignored during restore and after account change',
      () async {
    await customStorageSync();
    app.databaseRestoreInProgress.value = true;
    final saved = Map<String, dynamic>.from(
        app.accountPreferencesDatabase!.get(ChatSections.storageKey) as Map);
    final section = Map<String, dynamic>.from(saved['research'] as Map);
    section['rooms'] = {
      'during-restore': {...unreadRoom(1).toJson(), 'id': 'during-restore'}
    };
    saved['research'] = section;
    await app.accountPreferencesDatabase!.put(ChatSections.storageKey, saved);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(api.roomRequests['during-restore'], isNull);
    app.databaseRestoreInProgress.value = false;
    final current = ChatSections.capture();
    await current.setRoom('research',
        Room.fromJson({...unreadRoom(1).toJson(), 'id': 'after-restore'}),
        included: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await unread.observeRooms(const []);
    expect(api.roomRequests['after-restore'], 1);
    app.currentAccountGeneration++;
    final replacement = ChatSections.capture();
    await replacement.setRoom('research',
        Room.fromJson({...unreadRoom(1).toJson(), 'id': 'other-account'}),
        included: true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(api.roomRequests['other-account'], isNull);
  });

  testWidgets('syncs without RoomsPage and debounces an activity burst',
      (tester) async {
    await start(tester);
    expect(unread.hasUnread('r'), isFalse);
    api.messages = [unreadMessage(2)];
    for (var i = 0; i < 5; i++) {
      api.activity();
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pumpAndSettle();
    expect(api.loads, 2);
    expect(unread.hasUnread('r'), isTrue,
        reason:
            'Known rooms must be forced even when REST activity is unchanged');
  });

  testWidgets('an event during refresh queues exactly one following pass',
      (tester) async {
    await start(tester);
    api.roomsResponse = Completer();
    api.activity();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    api.activity();
    api.activity();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    expect(api.loads, 2);
    api.roomsResponse!.complete({
      'items': [unreadRoom(1).toJson()]
    });
    api.roomsResponse = null;
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(api.loads, 3);
    await tester.pump(const Duration(milliseconds: 100));
    expect(api.loads, 3);
    expect(api.peakRequests, 1);
  });

  testWidgets('readiness and resume catch up unchanged rooms', (tester) async {
    await start(tester);
    api.messages = [unreadMessage(2, person: 'me')];
    api.ready();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(unread.hasUnread('r'), isFalse);
    api.messages = [unreadMessage(3)];
    sync!.resume();
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pumpAndSettle();
    expect(api.loads, 3);
    expect(unread.hasUnread('r'), isTrue);
  });

  testWidgets(
      'periodic recovery contains socket failure without polling unchanged histories',
      (tester) async {
    await start(tester, connectFails: true);
    final scans = api.requests;
    expect(api.connects, 1);
    await tester.pump(const Duration(milliseconds: 500));
    expect(api.connects, 1);
    api.connectFails = false;
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 25));
    await tester.pump();
    expect(api.connects, 2);
    expect(api.loads, 2);
    expect(api.requests, scans);
  });

  testWidgets('disposal and account replacement cancel all delayed work',
      (tester) async {
    await start(tester);
    api.activity();
    await tester.pump();
    app.currentAccountGeneration++;
    await tester.pump(const Duration(seconds: 3));
    sync!.resume();
    expect(api.loads, 1);
    expect(api.connects, 1);
    sync!.dispose();
    api.ready();
    await tester.pump(const Duration(seconds: 3));
    expect(api.loads, 1);
  });

  testWidgets('resume and periodic ticks do not overlap a pending connect',
      (tester) async {
    await start(tester);
    api.connection = Completer<void>();
    sync!.resume();
    expect(api.connects, 2);
    await tester.pump(const Duration(seconds: 3));
    sync!.resume();
    expect(api.connects, 2);
    sync!.dispose();
    api.connection!.complete();
    await tester.pump();
    expect(api.connects, 2);
  });

  testWidgets('queued page and refresh requests never overlap', (tester) async {
    await start(tester);
    api.pageResponse = Completer();
    rooms.add(const LoadMoreRooms());
    await tester.pump();
    expect(api.activeRequests, 1, reason: 'Pagination is held in flight');
    rooms.add(const LoadRooms(forceRefresh: true));
    await tester.pump();
    expect(api.peakRequests, 1);
    api.pageResponse!.complete({'items': []});
    await tester.pump();
    expect(api.loads, 2, reason: 'Manual refresh is retained after pagination');
  });

  testWidgets(
      'background refresh keeps loaded rows through success and failure',
      (tester) async {
    await start(tester);
    api.roomsResponse = Completer();
    api.activity();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    expect(rooms.state, isA<RoomsLoaded>(),
        reason: 'Background work must not replace rows with a spinner');
    expect((rooms.state as RoomsLoaded).rooms.single.id, 'r');
    api.roomsResponse!.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(rooms.state, isA<RoomsLoaded>());
    expect((rooms.state as RoomsLoaded).nextLink, 'next');
  });

  test('reopen catches up a valid cached first page', () async {
    await storage();
    final requestStarted = Completer<void>();
    api = _Api()..roomsResponse = Completer();
    api.onRequest = (operation) {
      if (operation == 'rooms' && !requestStarted.isCompleted) {
        requestStarted.complete();
      }
    };
    unread = LocalUnread(api: api);
    rooms = RoomsBloc(webexApis: api)..add(const LoadRooms());
    final cached = await rooms.stream
        .firstWhere((state) => state is RoomsLoaded) as RoomsLoaded;
    expect(cached.rooms.single.id, 'r');
    expect(cached.isRefreshing, isTrue);
    expect(api.loads, 0, reason: 'A fresh snapshot supplies the initial list.');
    sync = BackgroundSync(
        api: api,
        rooms: rooms,
        unread: unread,
        debounce: const Duration(milliseconds: 20));
    addTearDown(() => sync?.dispose());
    await requestStarted.future.timeout(const Duration(seconds: 3));
    expect(api.loads, 1,
        reason: 'Startup reconciliation still checks for offline changes.');
    await unread.observeRooms(const []);
    expect(api.requests, 1);
    api.messages = [unreadMessage(2)];
    final refreshed = rooms.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isRefreshing && rooms.hasFreshRooms);
    api.roomsResponse!.complete({
      'items': [unreadRoom(2).toJson()],
      'nextLink': 'next'
    });
    await refreshed.timeout(const Duration(seconds: 3));
    await unread.observeRooms(const []);
    expect(api.loads, 1);
    expect(unread.hasUnread('r'), isTrue);

    // The initial cache refresh must not disable later Mercury reconciliation.
    final previousRequests = api.requests;
    api.roomsResponse = null;
    api.messages = [unreadMessage(3)];
    final reconciled = rooms.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    api.activity();
    await reconciled.timeout(const Duration(seconds: 3));
    await unread.observeRooms(const []);
    expect(api.loads, 2);
    expect(api.requests, greaterThan(previousRequests));
    expect(api.peakRequests, 1);
    expect(unread.hasUnread('r'), isTrue);
  });

  test('late account REST completion cannot publish or replace cache',
      () async {
    await storage();
    api = _Api();
    unread = LocalUnread(api: api);
    rooms = RoomsBloc(webexApis: api)..add(const LoadRooms(forceRefresh: true));
    await rooms.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    sync = BackgroundSync(
        api: api,
        rooms: rooms,
        unread: unread,
        debounce: const Duration(milliseconds: 20));
    final oldState = rooms.state;
    api.roomsResponse = Completer();
    api.activity();
    await rooms.stream
        .firstWhere((state) => state is RoomsLoaded && state.isRefreshing);
    app.currentAccountGeneration++;
    sync!.dispose();
    api.roomsResponse!.complete({
      'items': [unreadRoom(9).toJson()]
    });
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(rooms.state, isA<RoomsLoaded>());
    expect((rooms.state as RoomsLoaded).isRefreshing, isTrue);
    expect(rooms.state, isNot(same(oldState)));
    expect((app.roomsDatabase!.get('rooms') as List).single['lastActivity'],
        unreadRoom(1).lastActivity);
    expect(unread.hasUnread('r'), isFalse);
  });

  test(
      'ordinary periodic pass retries failed unchanged off-page favorite verification',
      () async {
    directory = await Directory.systemTemp.createTemp('webex-sync-retry-');
    Hive.init(directory!.path);
    app.favoritesDatabase = await Hive.openBox<dynamic>('favorites');
    final favorite = unreadRoom(1).toJson()..['id'] = 'saved';
    await app.favoritesDatabase!.put('saved', favorite);
    api = _Api()..roomMessages['saved'] = [unreadMessage(1, room: 'saved')];
    unread = LocalUnread(api: api);
    rooms = RoomsBloc(webexApis: api)..add(const LoadRooms(forceRefresh: true));
    await rooms.stream.firstWhere((state) => state is RoomsLoaded);
    sync = BackgroundSync(
        api: api,
        rooms: rooms,
        unread: unread,
        debounce: const Duration(milliseconds: 20),
        reconciliationPeriod: const Duration(milliseconds: 200));
    await unread.observeRooms(const []);
    expect(api.roomRequests['saved'], 1);
    expect(unread.hasUnread('saved'), isFalse);
    api.failedMessageRooms.add('saved');
    api.activity('saved');
    await rooms.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    await unread.observeRooms(const []);
    expect(api.roomRequests['saved'], 2);
    expect(unread.hasUnread('saved'), isFalse);
    api.failedMessageRooms.clear();
    api.roomMessages['saved'] = [unreadMessage(2, room: 'saved')];
    await rooms.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    await unread.observeRooms(const []);
    expect(api.roomRequests['saved'], 3,
        reason:
            'A normal periodic pass must retry the failed forced same-hint scan');
    expect(unread.hasUnread('saved'), isTrue);
    await rooms.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    await unread.observeRooms(const []);
    expect(api.roomRequests['saved'], 3,
        reason:
            'Once verified, unchanged favorites are not repeatedly scanned');
  });

  testWidgets('account scope forwards resume without mounting a rooms screen',
      (tester) async {
    await start(tester);
    sync!.dispose();
    await tester.pumpWidget(Provider<WebexApis>.value(
        value: api,
        child: ChangeNotifierProvider<LocalUnread>.value(
            value: unread,
            child: BlocProvider<RoomsBloc>.value(
                value: rooms,
                child: const BackgroundSyncScope(child: SizedBox())))));
    final loads = api.loads;
    api.messages = [unreadMessage(2)];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(api.loads, loads + 1);
    expect(unread.hasUnread('r'), isTrue);
    await tester.pumpWidget(const SizedBox());
    api.ready();
    await tester.pump(const Duration(minutes: 3));
    expect(api.loads, loads + 1);
  });

  testWidgets('resume waits for startup and still requests reconciliation',
      (tester) async {
    api = _Api();
    unread = LocalUnread(api: api);
    rooms = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await tester.pump();
    expect(api.loads, 1);

    final gate = Completer<void>();
    sync = BackgroundSync(
        api: api,
        rooms: rooms,
        unread: unread,
        startAfter: gate.future,
        debounce: const Duration(milliseconds: 20));
    addTearDown(() => sync?.dispose());
    sync!.resume();
    await tester.pump(const Duration(seconds: 1));
    expect(api.loads, 1);
    expect(api.connects, 0);
    expect(api.requests, 0);

    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    expect(api.loads, 2);
    expect(api.connects, 1);
    expect(api.requests, greaterThan(0));
    sync!.dispose();
  });
}

class _FavoriteBox extends Fake implements Box<dynamic> {
  _FavoriteBox(this.data);

  final Map<String, dynamic> data;
  @override
  bool get isOpen => true;
  @override
  Iterable<String> get keys => data.keys;
  @override
  Iterable<dynamic> get values => data.values;
  @override
  bool containsKey(dynamic key) => data.containsKey(key);
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => data[key] ?? defaultValue;
  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream.empty();
}

class _FavoriteApi extends _Api implements WebexSearchReader {
  Token? _favoriteToken;
  @override
  Token? get token => _favoriteToken;
  @override
  set token(Token? value) => _favoriteToken = value;
  final favorites = <String>[];
  Completer<WebexSearchPage>? hold;
  bool offline = false;
  bool throttle = false;

  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken}) async {
    expectSync(resource, 'messages');
    favorites.add(roomId!);
    final request = RequestOptions(path: '/v1/messages');
    if (offline) {
      throw DioException.connectionError(
          requestOptions: request, reason: 'synthetic offline');
    }
    if (throttle) {
      throw DioException.badResponse(
          statusCode: 429,
          requestOptions: request,
          response: Response(
              requestOptions: request,
              statusCode: 429,
              headers: Headers.fromMap({
                'retry-after': ['75']
              })));
    }
    if (hold != null) return hold!.future;
    return (rows: <Map<String, dynamic>>[], next: null);
  }
}

void _favoritesCadenceTests() {
  for (final seconds in importantUpdatesIntervals.keys) {
    testWidgets(
        'only unblocked Favorites at the ${seconds}s target after paint',
        (tester) async {
      final original = (
        app.activeWebexApi.value,
        app.favoritesDatabase,
        app.blockDatabase,
        app.accountPreferencesDatabase,
        app.currentAccountGeneration
      );
      final api = _FavoriteApi();
      final now = tester.binding.clock.now;
      api.token = Token(
          accessToken: 'synthetic',
          refreshToken: '',
          expiresIn: now().add(const Duration(days: 3)));
      app.activeWebexApi.value = api;
      final eligible = [
        'allowed',
        if (seconds == 300)
          for (var i = 2; i <= 21; i++) 'allowed-$i',
      ];
      app.favoritesDatabase = _FavoriteBox({
        for (final id in eligible) id: null,
        'blocked': null,
      });
      app.blockDatabase = _FavoriteBox({'blocked': true});
      app.accountPreferencesDatabase =
          _FavoriteBox({importantUpdatesIntervalKey: seconds});
      final unread = LocalUnread(api: api);
      final rooms = RoomsBloc(webexApis: api);
      final painted = Completer<void>();
      final sync = BackgroundSync(
          api: api,
          rooms: rooms,
          unread: unread,
          clock: now,
          startAfter: painted.future,
          reconciliationPeriod: const Duration(days: 1));
      try {
        await tester.pump(Duration(seconds: seconds));
        expect(api.favorites, isEmpty);
        painted.complete();
        await tester.pump();
        await unread.observeRoomActivity([]);
        await tester.pump(Duration(seconds: seconds - 1));
        expect(api.favorites, isEmpty);
        await tester.pump(const Duration(seconds: 1));
        expect(api.favorites, eligible);
        if (seconds == 300) {
          await tester.pump(const Duration(seconds: 300));
          expect(api.favorites, [...eligible, ...eligible]);
        }

        if (seconds == 30) {
          api.hold = Completer<WebexSearchPage>();
          await tester.pump(const Duration(seconds: 30));
          await tester.pump(const Duration(seconds: 90));
          expect(api.favorites, ['allowed', 'allowed']);
          (app.blockDatabase as _FavoriteBox).data['allowed'] = true;
          api.hold!.complete((rows: <Map<String, dynamic>>[], next: null));
          api.hold = null;
          await tester.pump();
          await tester.pump(const Duration(seconds: 30));
          expect(api.favorites, hasLength(2));
          (app.blockDatabase as _FavoriteBox).data.remove('allowed');
          api.offline = true;
          await tester.pump(const Duration(seconds: 30));
          expect(api.favorites, hasLength(3));
          api.offline = false;
          api.throttle = true;
          await tester.pump(const Duration(seconds: 30));
          expect(api.favorites, hasLength(4));
          api.throttle = false;
          await tester.pump(const Duration(seconds: 60));
          expect(api.favorites, hasLength(4));
          await tester.pump(const Duration(seconds: 30));
          expect(api.favorites, hasLength(5));
        }
        sync.pauseFavorites();
        await tester.pump(Duration(seconds: seconds));
        final beforeResume = api.favorites.length;
        sync.resume();
        await tester.pump(Duration.zero);
        expect(api.favorites, hasLength(beforeResume + eligible.length));
        api.token = null;
        await tester.pump(Duration(seconds: seconds));
        expect(api.favorites, hasLength(beforeResume + eligible.length));
        app.currentAccountGeneration++;
        await tester.pump(Duration(seconds: seconds));
        expect(api.favorites, hasLength(beforeResume + eligible.length));
      } finally {
        sync.dispose();
        unread.dispose();
        addTearDown(() async {
          await rooms.close();
          await api.events.close();
        });
        app.activeWebexApi.value = original.$1;
        app.favoritesDatabase = original.$2;
        app.blockDatabase = original.$3;
        app.accountPreferencesDatabase = original.$4;
        app.currentAccountGeneration = original.$5;
      }
    });
  }
}
