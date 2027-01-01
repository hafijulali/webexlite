import 'dart:async';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

class _Logger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

Map<String, dynamic> _page(int count, {String? next, int start = 0}) => {
      'items': List.generate(
          count,
          (index) => {
                'id': 'space-${start + index}',
                'title': 'Space ${start + index}',
                'type': 'group',
                'creatorId': 'synthetic-person',
                'created': '2026-12-01T06:00:00Z',
              }),
      if (next != null) 'nextLink': next,
    };

class _Api extends WebexApis {
  _Api() : super(logger: _Logger());
  int loads = 0;
  int pages = 0;
  Future<Map<String, dynamic>> Function() first = () async => _page(1);
  Future<Map<String, dynamic>> Function() more = () async => _page(0);

  @override
  Future<Map<String, dynamic>> getRooms({
    String? teamId,
    String? type,
    String? sortBy,
    int? max,
    String? search,
  }) {
    loads++;
    return first();
  }

  @override
  Future<Map<String, dynamic>> getRoomsFromLink(String nextLink) {
    pages++;
    return more();
  }
}

class _HeldCache extends Fake implements Box<dynamic> {
  final saving = Completer<void>();
  final saved = Completer<void>();

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      key == 'rooms' ? _page(1)['items'] : defaultValue;

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) {
    saving.complete();
    return saved.future;
  }
}

void main() {
  late _Api api;
  late RoomsBloc bloc;
  late int generation;
  Box<dynamic>? originalRooms;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => Directory.systemTemp.path);
    api = _Api();
    app.maxItems = 20;
    generation = app.currentAccountGeneration;
    originalRooms = app.roomsDatabase;
  });

  tearDown(() async {
    await bloc.close();
    app.currentAccountGeneration = generation;
    app.roomsDatabase = originalRooms;
  });

  Future<void> mount(WidgetTester tester,
      {bool unreadOnly = false, double textScale = 1}) async {
    bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: Provider<LocalUnread?>.value(
        value: null,
        child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(textScale)),
              child: child!,
            ),
            home: Scaffold(
              body: RoomsPage(
                accountId: 'synthetic-person',
                unreadOnly: unreadOnly,
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(api.loads, 1,
        reason: 'Initial request: ${bloc.state}, generation '
            '$generation/${app.currentAccountGeneration}, closed ${bloc.isClosed}');
  }

  Future<void> pull(WidgetTester tester) async {
    await tester.dragFrom(
        tester.getCenter(find.byType(Scaffold)), const Offset(0, 360));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  for (final count in [0, 1]) {
    testWidgets(
        'pull refreshes a $count-space list until the response finishes',
        (tester) async {
      api.first = () async => _page(count);
      await mount(tester);
      final pending = Completer<Map<String, dynamic>>();
      api.first = () => pending.future;
      await pull(tester);
      expect(api.loads, 2);
      expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(RefreshProgressIndicator), findsOneWidget,
          reason: 'A loaded/cache state must not acknowledge a held request.');
      pending.complete(_page(2));
      await tester.pumpAndSettle();
      expect(find.byType(RefreshProgressIndicator), findsNothing);
      expect(find.text('Space 1'), findsOneWidget);
    });
  }

  testWidgets('filtered-empty unread spaces can refresh and finish on failure',
      (tester) async {
    await mount(tester, unreadOnly: true);
    expect(find.text('No unread chats'), findsOneWidget);
    final pending = Completer<Map<String, dynamic>>();
    api.first = () => pending.future;
    await pull(tester);
    expect(api.loads, 2);
    expect(find.byType(RefreshProgressIndicator), findsOneWidget);
    pending.completeError(StateError('synthetic request failure'));
    await tester.pumpAndSettle();
    expect(find.byType(RefreshProgressIndicator), findsNothing);
    expect(find.text('No unread chats'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('error placeholder supports pull-to-retry', (tester) async {
    api.first = () async => throw StateError('synthetic request failure');
    await mount(tester);
    expect(find.text('Could not load spaces'), findsOneWidget);
    final pending = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(_page(0));
    });
    api.first = () => pending.future;
    await pull(tester);
    expect(api.loads, 2);
    expect(find.byType(RefreshProgressIndicator), findsOneWidget,
        reason: 'The indicator survives the error-to-loading transition.');
    pending.complete(_page(1));
    await tester.pumpAndSettle();
    expect(find.text('Space 0'), findsOneWidget);
    expect(find.byType(RefreshProgressIndicator), findsNothing);
  });

  testWidgets('tall error remains scrollable on a small scaled-text viewport',
      (tester) async {
    tester.view.physicalSize = const Size(320, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    api.first = () async => throw StateError('synthetic failure ' * 12);
    await mount(tester, textScale: 2);
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('Try again').hitTestable(), findsOneWidget);
    api.first = () async => _page(0);
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.text('No spaces yet'), findsOneWidget);
    final pending = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(_page(0));
    });
    api.first = () => pending.future;
    await pull(tester);
    expect(api.loads, 3);
    expect(find.byType(RefreshProgressIndicator), findsOneWidget);
    pending.complete(_page(0));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  Future<void> load() async {
    bloc = RoomsBloc(webexApis: api);
    final loaded = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && !state.isRefreshing);
    bloc.add(const LoadRooms());
    await loaded;
  }

  test('refresh coalesces callers and waits beyond a refreshing loaded state',
      () async {
    await load();
    final pending = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(_page(0));
    });
    api.first = () => pending.future;
    final refreshing = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && state.isRefreshing);
    final first = bloc.refresh();
    expect(identical(first, bloc.refresh()), isTrue);
    var done = false;
    unawaited(first.then((_) => done = true));
    await refreshing;
    await Future<void>.delayed(Duration.zero);
    expect(done, isFalse);
    expect(api.loads, 2);
    pending.complete(_page(2));
    await first;
    expect((bloc.state as RoomsLoaded).rooms, hasLength(2));
    expect(done, isTrue);
  });

  test('cached rows cannot acknowledge a refresh before persistence finishes',
      () async {
    final cache = _HeldCache();
    app.roomsDatabase = cache;
    api.first = () async => _page(2);
    bloc = RoomsBloc(webexApis: api);
    addTearDown(() {
      if (!cache.saved.isCompleted) cache.saved.complete();
    });
    var done = false;
    final refresh = bloc.refresh();
    unawaited(refresh.then((_) => done = true));
    await cache.saving.future;
    expect((bloc.state as RoomsLoaded).rooms, hasLength(1));
    expect((bloc.state as RoomsLoaded).isRefreshing, isTrue);
    expect(done, isFalse);
    cache.saved.complete();
    await refresh;
    expect((bloc.state as RoomsLoaded).rooms, hasLength(2));
    expect(done, isTrue);
  });

  test('queued refresh does not complete when pagination finishes', () async {
    api.first = () async => _page(20, next: 'synthetic-next');
    await load();
    final page = Completer<Map<String, dynamic>>();
    final refreshed = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!page.isCompleted) page.complete(_page(0));
      if (!refreshed.isCompleted) refreshed.complete(_page(0));
    });
    api.more = () => page.future;
    final paging = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && state.isLoadingMore);
    bloc.add(const LoadMoreRooms());
    await paging;
    api.first = () => refreshed.future;
    final refresh = bloc.refresh();
    var done = false;
    unawaited(refresh.then((_) => done = true));
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1);
    expect(done, isFalse);
    final refreshing = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && state.isRefreshing);
    page.complete(_page(1, start: 20));
    await refreshing;
    expect(api.pages, 1);
    expect(api.loads, 2);
    expect(done, isFalse,
        reason: 'The pagination response is not the refresh response.');
    refreshed.complete(_page(1, start: 99));
    await refresh;
    expect((bloc.state as RoomsLoaded).rooms.single.id, 'space-99');
  });

  test('late refresh cannot publish after account generation changes',
      () async {
    await load();
    final pending = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(_page(0));
    });
    api.first = () => pending.future;
    final refreshing = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && state.isRefreshing);
    final refresh = bloc.refresh();
    await refreshing;
    app.currentAccountGeneration++;
    pending.complete(_page(1, start: 99));
    await refresh;
    expect((bloc.state as RoomsLoaded).rooms.single.id, 'space-0');
    await bloc.refresh();
    expect(api.loads, 2,
        reason: 'An inactive account cannot issue another call.');
  });

  test('closing settles refresh even with a response still outstanding',
      () async {
    await load();
    final pending = Completer<Map<String, dynamic>>();
    addTearDown(() {
      if (!pending.isCompleted) pending.complete(_page(0));
    });
    api.first = () => pending.future;
    final refreshing = bloc.stream
        .firstWhere((state) => state is RoomsLoaded && state.isRefreshing);
    final refresh = bloc.refresh();
    await refreshing;
    final closing = bloc.close();
    await refresh.timeout(const Duration(seconds: 1));
    await bloc.refresh();
    pending.complete(_page(1, start: 99));
    await closing;
    await bloc.refresh();
    expect(api.loads, 2);
  });
}
