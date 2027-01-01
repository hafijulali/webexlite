import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

class _Logger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #exportLogs
          ? Future<String>.value('')
          : Future<void>.value();
}

Map<String, dynamic> room(int id) => {
      'id': 'room-$id',
      'title': 'Space $id',
      'type': 'group',
      'creatorId': 'person',
      'created': '2026-11-28T06:00:00Z',
    };

Map<String, dynamic> page(int start, int count, {String? next}) => {
      'items': List.generate(count, (index) => room(start + index)),
      if (next != null) 'nextLink': next,
    };

class _Api extends WebexApis {
  _Api() : super(logger: _Logger());
  int loads = 0;
  final cursors = <String>[];
  Map<String, dynamic> firstPage = page(0, 20, next: 'next-page');
  Future<Map<String, dynamic>> Function(String) nextPage =
      (_) async => page(20, 20);

  @override
  Future<Map<String, dynamic>> getRooms({
    String? teamId,
    String? type,
    String? sortBy,
    int? max,
    String? search,
  }) async {
    loads++;
    return firstPage;
  }

  @override
  Future<Map<String, dynamic>> getRoomsFromLink(String nextLink) {
    cursors.add(nextLink);
    return nextPage(nextLink);
  }
}

class _MentionsApi extends _Api
    implements WebexMentionReader, WebexSearchReader {
  final pages = <Uri?>[];
  final requests = <String>[];

  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken}) async {
    pages.add(next);
    return (
      rows: next == null ? List.generate(12, room) : [room(99)],
      next: next == null
          ? Uri.parse('https://webexapis.com/v1/rooms?cursor=2')
          : null,
    );
  }

  @override
  Future<Map<String, dynamic>?> latestMention(
      String roomId, CancelToken cancelToken) async {
    requests.add(roomId);
    return {
      'id': 'mention-$roomId',
      'roomId': roomId,
      'roomType': 'group',
      'created': '2026-11-28T06:00:00Z'
    };
  }
}

class _CacheRow extends MapBase<String, dynamic> {
  _CacheRow(int id, this.onDecode) : data = room(id);

  final Map<String, dynamic> data;
  final VoidCallback onDecode;

  @override
  Iterable<String> get keys => data.keys;
  @override
  dynamic operator [](Object? key) {
    if (key == 'title') onDecode();
    return data[key];
  }

  @override
  void operator []=(String key, dynamic value) =>
      throw UnsupportedError('read only');
  @override
  void clear() => throw UnsupportedError('read only');
  @override
  dynamic remove(Object? key) => throw UnsupportedError('read only');
}

class _LegacyRoomsBox implements Box<dynamic> {
  _LegacyRoomsBox(this.rows);
  final List<Map<String, dynamic>> rows;
  int listReads = 0;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    if (key != 'rooms') return defaultValue;
    listReads++;
    return rows;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Unread extends LocalUnread {
  _Unread(WebexApis api) : super(api: api);
  final ids = <String>{};
  @override
  bool hasUnread(String roomId) => ids.contains(roomId);
  void setUnread(String id, bool value) {
    value ? ids.add(id) : ids.remove(id);
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Api api;
  late RoomsBloc bloc;
  late _Unread unread;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => Directory.systemTemp.path);
    api = _Api();
    unread = _Unread(api);
    app.maxItems = 20;
  });

  tearDown(() async {
    await bloc.close();
    unread.dispose();
    await Hive.close();
    app.roomsDatabase = null;
  });

  Future<void> mount(WidgetTester tester,
      {bool favorites = false,
      bool unreadOnly = false,
      bool mentionsOnly = false,
      ValueChanged<Room>? onRoomSelected}) async {
    bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: ChangeNotifierProvider<LocalUnread?>.value(
        value: unread,
        child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 350,
                width: 350,
                child: RoomsPage(
                    favoritesOnly: favorites,
                    unreadOnly: unreadOnly,
                    mentionsOnly: mentionsOnly,
                    onRoomSelected: onRoomSelected),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> nearBottom(WidgetTester tester) async {
    final scrollable = tester.state<ScrollableState>(find
        .descendant(
            of: find.byType(ListView), matching: find.byType(Scrollable))
        .first);
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent - 100);
    await tester.pump();
    await tester.pump();
  }

  testWidgets('mentions fetches only one page until the list nears the end',
      (tester) async {
    final webex = _MentionsApi();
    api = webex;
    await mount(tester, mentionsOnly: true);
    expect(webex.pages, [null]);
    expect(webex.requests, hasLength(12));

    await nearBottom(tester);
    await tester.pumpAndSettle();
    expect(webex.pages, hasLength(2));
    expect(webex.requests.last, 'room-99');
  });

  testWidgets('offline room models materialize on viewport and scroll demand',
      (tester) async {
    final decoded = <int>{};
    final cache = _LegacyRoomsBox(
        List.generate(80, (i) => _CacheRow(i, () => decoded.add(i))));
    app.roomsDatabase = cache;
    api.firstPage = {'message': 'offline'};

    await mount(tester);
    expect(cache.listReads, 1);
    expect(find.text('Space 0'), findsOneWidget);
    expect(decoded, contains(0));
    expect(decoded.length, lessThan(10));
    expect(decoded, isNot(contains(50)));
    expect(api.cursors, isEmpty);

    final initial = decoded.length;
    await tester.drag(find.byType(ListView), const Offset(0, -650));
    await tester.pumpAndSettle();
    expect(decoded.length, greaterThan(initial));
    expect(decoded, isNot(contains(50)));
    expect(cache.listReads, 1);
    expect(api.cursors, isEmpty);
  });

  testWidgets('offline unread filter can surface any saved room',
      (tester) async {
    final decoded = <int>{};
    app.roomsDatabase = _LegacyRoomsBox(
        List.generate(80, (i) => _CacheRow(i, () => decoded.add(i))));
    api.firstPage = {'message': 'offline'};
    unread.setUnread('room-79', true);

    Room? opened;
    await mount(tester,
        unreadOnly: true, onRoomSelected: (room) => opened = room);
    expect(find.text('Space 79'), findsOneWidget);
    await tester.tap(find.text('Space 79'));
    expect(opened?.id, 'room-79');
    expect(decoded, {79});
    expect(api.cursors, isEmpty);
  });

  test('a captured cache row cannot decode after account generation changes',
      () async {
    final decoded = <int>{};
    app.roomsDatabase = _LegacyRoomsBox([_CacheRow(0, () => decoded.add(0))]);
    api.firstPage = {'message': 'offline'};
    bloc = RoomsBloc(webexApis: api);
    final loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
    bloc.add(const LoadRooms());
    final cached = await loaded as RoomsLoaded;
    final row = cached.roomRows.single;
    expect(decoded, isEmpty);
    final previous = app.currentAccountGeneration;
    try {
      app.currentAccountGeneration++;
      expect(row.room, isNull);
      expect(decoded, isEmpty);
    } finally {
      app.currentAccountGeneration = previous;
    }
  });

  testWidgets('scroll prefetches once and stops at the last page',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.nextPage = (_) => pending.future;
    await mount(tester);
    expect(api.cursors, isEmpty, reason: 'Do not eagerly fetch all rooms.');
    await nearBottom(tester);
    expect(api.cursors, ['next-page']);
    await nearBottom(tester);
    expect(api.cursors, ['next-page'], reason: 'One request while in flight.');
    pending.complete(page(20, 10));
    await tester.pumpAndSettle();
    await nearBottom(tester);
    expect(api.cursors, ['next-page']);
    expect((bloc.state as RoomsLoaded).rooms, hasLength(30));
    expect(find.text('Load more spaces'), findsNothing);
  });

  testWidgets('short first page fills the viewport automatically',
      (tester) async {
    api.firstPage = page(0, 1, next: 'next-page');
    await mount(tester);
    expect(api.cursors, ['next-page']);
    expect((bloc.state as RoomsLoaded).rooms, hasLength(21));
  });

  testWidgets('mouse wheel scrolling requests the next room page',
      (tester) async {
    await mount(tester);
    await tester.sendEventToBinding(PointerScrollEvent(
      position: tester.getCenter(find.byType(ListView)),
      scrollDelta: const Offset(0, 10000),
      kind: PointerDeviceKind.mouse,
    ));
    await tester.pumpAndSettle();
    expect(api.cursors, ['next-page']);
    expect((bloc.state as RoomsLoaded).rooms, hasLength(40));
  });

  testWidgets('favorites never prefetch unrelated room pages', (tester) async {
    api.firstPage = page(0, 1, next: 'next-page');
    await mount(tester, favorites: true);
    expect(api.cursors, isEmpty);
  });

  testWidgets('unread scans empty filtered pages until a later unread room',
      (tester) async {
    unread.ids.add('room-20');
    await mount(tester, unreadOnly: true);
    expect(api.cursors, ['next-page']);
    expect(find.text('Space 20'), findsOneWidget);
    expect(find.text('Space 0'), findsNothing);
    expect(find.byKey(const ValueKey('unread-room-20')), findsOneWidget);
    unread.setUnread('room-20', false);
    await tester.pumpAndSettle();
    expect(find.text('Space 20'), findsNothing);
    expect(find.text('No unread chats'), findsOneWidget);
    unread.setUnread('room-1', true);
    await tester.pumpAndSettle();
    expect(find.text('Space 1'), findsOneWidget);
    expect(find.text('No unread chats'), findsNothing);
  });

  testWidgets('empty unread page retains loading and explicit retry',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.nextPage = (_) => pending.future;
    bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: ChangeNotifierProvider<LocalUnread?>.value(
        value: unread,
        child: BlocProvider.value(
          value: bloc,
          child: const MaterialApp(
              home: Scaffold(body: RoomsPage(unreadOnly: true))),
        ),
      ),
    ));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(api.cursors, ['next-page']);
    expect(find.bySemanticsLabel('Loading more spaces'), findsOneWidget);
    expect(find.text('No unread chats'), findsNothing);
    pending.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Retry loading spaces'), findsOneWidget);
    expect(find.text('No unread chats'), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    expect(api.cursors, hasLength(1));
    api.nextPage = (_) async => page(20, 0);
    await tester.tap(find.text('Retry loading spaces'));
    await tester.pumpAndSettle();
    expect(api.cursors, hasLength(2));
    expect(find.text('No unread chats'), findsOneWidget);
  });

  testWidgets('unread includes cached favorites and custom-only rooms once',
      (tester) async {
    final directory = await tester
        .runAsync(() => Directory.systemTemp.createTemp('unread-favorites-'));
    try {
      Hive.init(directory!.path);
      app.favoritesDatabase =
          await tester.runAsync(() => Hive.openBox('favorites'));
      app.accountPreferencesDatabase =
          await tester.runAsync(() => Hive.openBox('preferences'));
      await tester.runAsync(() async {
        await app.favoritesDatabase!.put('room-90', room(90));
        await app.favoritesDatabase!.put('room-0', room(0));
        final sections = ChatSections.capture();
        final section = await sections.create('Projects');
        await sections.setRoom(section, Room.fromJson(room(91)),
            included: true);
        await sections.setRoom(section, Room.fromJson(room(90)),
            included: true);
        await sections.setRoom(
            section, Room.fromJson({...room(0), 'title': 'Stale saved title'}),
            included: true);
      });
      app.roomsDatabase = _LegacyRoomsBox([
        {...room(90), 'title': null},
      ]);
      unread.ids.addAll(['room-90', 'room-91', 'room-0']);
      await mount(tester, unreadOnly: true);
      expect(find.text('Space 90'), findsOneWidget);
      expect(find.text('Space 0'), findsOneWidget);
      expect(find.text('Space 91'), findsOneWidget);
      expect(find.text('Stale saved title'), findsNothing);
      expect(api.cursors, ['next-page']);
    } finally {
      app.favoritesDatabase = null;
      app.accountPreferencesDatabase = null;
      await tester.runAsync(() => Hive.close());
      await tester.runAsync(() => directory!.delete(recursive: true));
    }
  });

  testWidgets('page failure retains rows and needs an explicit retry',
      (tester) async {
    api.nextPage = (_) async => throw StateError('offline');
    await mount(tester);
    await nearBottom(tester);
    await tester.pumpAndSettle();
    expect(api.cursors, ['next-page']);
    expect((bloc.state as RoomsLoaded).rooms, hasLength(20));
    await tester.pump(const Duration(seconds: 2));
    expect(api.cursors, hasLength(1), reason: 'No retry loop.');
    api.nextPage = (_) async => page(20, 2);
    final retry = find.text('Retry loading spaces');
    await tester.scrollUntilVisible(retry, 150);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(api.cursors, hasLength(2));
    expect((bloc.state as RoomsLoaded).rooms, hasLength(22));
  });

  test('cache preserves the cursor and appended pages', () async {
    final directory = await Directory.systemTemp.createTemp('rooms-pages-');
    try {
      Hive.init(directory.path);
      app.roomsDatabase = await Hive.openBox('rooms');
      bloc = RoomsBloc(webexApis: api);
      var loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
      bloc.add(const LoadRooms());
      await loaded;
      await bloc.close();
      bloc = RoomsBloc(webexApis: api);
      loaded = bloc.stream
          .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
      bloc.add(const LoadRooms());
      await loaded;
      expect(api.loads, 1);
      expect((bloc.state as RoomsLoaded).nextLink, 'next-page');
      loaded = bloc.stream.firstWhere((state) =>
          state is RoomsLoaded &&
          !state.isLoadingMore &&
          state.rooms.length > 20);
      bloc.add(const LoadMoreRooms());
      await loaded.timeout(const Duration(seconds: 2));
      await bloc.close();
      bloc = RoomsBloc(webexApis: api);
      loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
      final refreshed = bloc.stream
          .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
      bloc.add(const LoadRooms(forceRefresh: true));
      final cached = await loaded as RoomsLoaded;
      expect(cached.rooms, hasLength(40));
      expect(cached.hasMore, isFalse);
      await refreshed;
      expect(api.loads, 2);
      expect((bloc.state as RoomsLoaded).rooms, hasLength(40),
          reason:
              'A partial refreshed page cannot discard cached later pages.');
      expect(app.roomsDatabase!.get('rooms') as List, hasLength(40));
    } finally {
      await Hive.close();
      app.roomsDatabase = null;
      await directory.delete(recursive: true);
    }
  });

  test('refresh waits for the page and replaces its appended rooms', () async {
    bloc = RoomsBloc(webexApis: api);
    var loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
    bloc.add(const LoadRooms());
    await loaded;
    final pending = Completer<Map<String, dynamic>>();
    api.nextPage = (_) => pending.future;
    final loading = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && state.isLoadingMore);
    bloc.add(const LoadMoreRooms());
    await loading;
    api.firstPage = page(100, 10);
    loaded = bloc.stream.firstWhere(
        (state) => state is RoomsLoaded && state.rooms.first.id == 'room-100');
    bloc.add(const LoadRooms(forceRefresh: true));
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1, reason: 'Refresh must not overlap the held page');
    pending.complete(page(20, 20));
    await loaded;
    expect((bloc.state as RoomsLoaded).rooms.first.id, 'room-100');
    expect((bloc.state as RoomsLoaded).rooms, hasLength(10));
  });

  test('partial refresh merges old pages and pagination updates cached rows',
      () async {
    bloc = RoomsBloc(webexApis: api);
    var loaded = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    bloc.add(const LoadRooms());
    await loaded;
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded &&
        !state.isLoadingMore &&
        state.rooms.length == 40);
    bloc.add(const LoadMoreRooms());
    await loaded;
    api.firstPage = {
      'items': [
        room(99),
        {...room(0), 'title': 'Updated Space 0'}
      ],
      'nextLink': 'refreshed-next',
    };
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded &&
        !state.isRefreshing &&
        state.rooms.first.id == 'room-99');
    bloc.add(const LoadRooms(forceRefresh: true));
    await loaded;
    var state = bloc.state as RoomsLoaded;
    expect(state.rooms, hasLength(41));
    expect(state.rooms[1].title, 'Updated Space 0');
    expect(state.rooms.any((room) => room.id == 'room-39'), isTrue);
    expect(state.nextLink, 'refreshed-next');
    api.nextPage = (_) async => {
          'items': [
            {...room(20), 'title': 'Updated Space 20'},
            room(100)
          ],
          'nextLink': 'refreshed-last',
        };
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded &&
        !state.isLoadingMore &&
        state.rooms.any((room) => room.id == 'room-100'));
    bloc.add(const LoadMoreRooms());
    await loaded;
    state = bloc.state as RoomsLoaded;
    expect(state.rooms, hasLength(42));
    expect(state.rooms.singleWhere((room) => room.id == 'room-20').title,
        'Updated Space 20');
    expect(state.hasMore, isTrue);
    api.nextPage = (_) async => {'items': <Map<String, dynamic>>[]};
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    await loaded;
    state = bloc.state as RoomsLoaded;
    expect(state.rooms.map((room) => room.id).toSet(),
        {'room-99', 'room-0', 'room-20', 'room-100'},
        reason:
            'A completed server traversal can finally retire stale cache rows.');
    expect(state.hasMore, isFalse);
  });

  test('advancing duplicate pages are followed but cursor cycles stop',
      () async {
    bloc = RoomsBloc(webexApis: api);
    var loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
    bloc.add(const LoadRooms());
    await loaded;
    api.nextPage = (cursor) async =>
        page(0, 20, next: cursor == 'next-page' ? 'another-page' : 'next-page');
    for (var i = 0; i < 2; i++) {
      loaded = bloc.stream
          .firstWhere((state) => state is RoomsLoaded && !state.isLoadingMore);
      bloc.add(const LoadMoreRooms());
      await loaded;
    }
    expect(api.cursors, ['next-page', 'another-page']);
    expect((bloc.state as RoomsLoaded).rooms, hasLength(20));
    expect((bloc.state as RoomsLoaded).hasMore, isFalse);
  });

  test('malformed terminal page cannot retire cached rooms', () async {
    bloc = RoomsBloc(webexApis: api);
    var loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
    bloc.add(const LoadRooms());
    await loaded;
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    await loaded;
    api.firstPage = page(0, 1, next: 'new-page');
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded &&
        !state.isRefreshing &&
        state.nextLink == 'new-page');
    bloc.add(const LoadRooms(forceRefresh: true));
    await loaded;
    api.nextPage = (_) async => {
          'items': [42]
        };
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    await loaded;
    expect((bloc.state as RoomsLoaded).rooms, hasLength(40));
  });

  test('malformed continuation cannot pollute a terminal retry', () async {
    app.roomsDatabase = _LegacyRoomsBox([room(90), room(91)]);
    api.firstPage = page(0, 1, next: 'next-page');
    bloc = RoomsBloc(webexApis: api);
    var next = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isRefreshing && state.hasMore);
    bloc.add(const LoadRooms());
    await next;

    api.nextPage = (_) async => {
          'items': [room(90)],
          'nextLink': 12
        };
    next = bloc.stream.firstWhere(
        (state) => state is RoomsLoaded && state.paginationError != null);
    bloc.add(const LoadMoreRooms());
    await next;

    api.nextPage = (_) async => page(1, 1);
    next = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    final finalPage = await next as RoomsLoaded;
    expect(finalPage.roomRows.map((row) => row.id), ['room-0', 'room-1']);
  });

  test('failed first page cannot authorize pruning from cached cursor',
      () async {
    bloc = RoomsBloc(webexApis: api);
    var loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
    bloc.add(const LoadRooms());
    await loaded;
    api.firstPage = {'message': 'temporarily unavailable'};
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded &&
        !state.isRefreshing &&
        state.refreshError != null);
    bloc.add(const LoadRooms(forceRefresh: true));
    await loaded;
    api.nextPage = (_) async => page(20, 1);
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    await loaded;
    expect((bloc.state as RoomsLoaded).rooms, hasLength(21));
  });

  test('cursor cycle retains cached-only tail after partial refresh', () async {
    bloc = RoomsBloc(webexApis: api);
    var loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
    bloc.add(const LoadRooms());
    await loaded;
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    await loaded;
    api.firstPage = page(0, 1, next: 'cycle');
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded &&
        !state.isRefreshing &&
        state.nextLink == 'cycle');
    bloc.add(const LoadRooms(forceRefresh: true));
    await loaded;
    api.nextPage = (_) async => page(0, 1, next: 'cycle');
    loaded = bloc.stream.firstWhere((state) =>
        state is RoomsLoaded && !state.isLoadingMore && !state.hasMore);
    bloc.add(const LoadMoreRooms());
    await loaded;
    expect((bloc.state as RoomsLoaded).rooms, hasLength(40));
  });
}
