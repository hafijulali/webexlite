import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Api api;
  late RoomsBloc bloc;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => Directory.systemTemp.path);
    api = _Api();
    app.maxItems = 20;
  });

  tearDown(() async {
    await bloc.close();
    await Hive.close();
    app.roomsDatabase = null;
  });

  Future<void> mount(WidgetTester tester, {bool favorites = false}) async {
    bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: BlocProvider<RoomsBloc>.value(
        value: bloc,
        child: MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 350,
              width: 350,
              child: RoomsPage(favoritesOnly: favorites),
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
      loaded = bloc.stream.firstWhere((state) => state is RoomsLoaded);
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
      bloc.add(const LoadRooms());
      await loaded;
      expect((bloc.state as RoomsLoaded).rooms, hasLength(40));
      expect((bloc.state as RoomsLoaded).hasMore, isFalse);
      expect(api.loads, 1);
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
}
