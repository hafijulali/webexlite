import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:packer/logging/logging.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/login_page/login_gateway.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_event.dart';
import 'package:webexlite/screens/search_page/bloc/search_state.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/core/theme/app_theme.dart';

class _FixtureApi extends WebexApis {
  _FixtureApi()
      : super(
            logger: _QuietFixtureLogger(),
            customApiClient: _FixtureApiClient());
  final requestedRooms = <String>[];
  final searchedQueries = <String>[];
  Future<Map<String, dynamic>> Function(String)? searchResponse;
  final resolvedPeople = <String>[];
  Future<Map<String, dynamic>?> Function()? resolvePerson;
  @override
  Future<Map<String, dynamic>?> findDirectRoom({
    required String personId,
    required String displayName,
  }) async {
    resolvedPeople.add(personId);
    if (resolvePerson != null) return resolvePerson!();
    return {'id': 'verified-direct', 'title': displayName, 'type': 'direct'};
  }

  @override
  Future<Map<String, dynamic>> getRooms({
    int? max,
    String? sortBy,
    String? search,
    String? teamId,
    String? type,
  }) async =>
      {
        'items': [
          {'id': 'unrelated-direct', 'title': 'Wrong person', 'type': 'direct'}
        ],
      };
  @override
  Future<Map<String, dynamic>> search(
      {required String query,
      String? type,
      int max = 10,
      bool searchMessages = false}) async {
    searchedQueries.add(query);
    if (searchResponse != null) return searchResponse!(query);
    return {
      'items': [
        {
          'type': 'room',
          'data': {'id': 'search-room', 'title': 'Search result space'},
        },
      ],
    };
  }

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    requestedRooms.add(roomId);
    return {
      'items': [
        {
          'id': 'message-$roomId',
          'roomId': roomId,
          'roomType': 'group',
          'text': 'Fixture message for $roomId',
          'created': '2026-11-28T06:00:00Z'
        },
      ]
    };
  }
}

// Implement rather than extend: DioApiClient's field initializer creates its
// own asynchronous FileLogger even when WebexApis receives a quiet logger.
class _FixtureApiClient implements DioApiClient {
  final _dio = Dio(BaseOptions(baseUrl: 'https://webexapis.com/v1'));

  @override
  BaseOptions get options => _dio.options;
  @override
  Interceptors get interceptors => _dio.interceptors;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
      'Unexpected fixture transport: ${invocation.memberName}');
}

class _QuietFixtureLogger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #exportLogs
          ? Future<String>.value('')
          : Future<void>.value();
}

class _RecordedDirectory extends Fake implements Directory {
  _RecordedDirectory(this.path);
  @override
  final String path;
  @override
  Future<bool> exists() async => true;
}

class _RecordedFile extends Fake implements File {
  _RecordedFile(this.path);
  @override
  final String path;
  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) async =>
      this;
}

class _LoadedRoomsBloc extends RoomsBloc {
  _LoadedRoomsBloc(WebexApis api) : super(webexApis: api) {
    emit(RoomsLoaded(rooms: [
      Room(
          id: 'room-a',
          title: 'Actual engineering space',
          type: 'group',
          creatorId: 'creator',
          created: '2026-11-28T06:00:00Z'),
    ], hasMore: false));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _FixtureApi api;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webex-layout-');
    Hive.init(directory.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => directory.path);
    app.settingsDatabase = await Hive.openBox('settings');
    app.currentPageIndex = 0;
    app.accessToken = 'widget-test';
    api = _FixtureApi();
  });

  // Optional, actual widget captures; output stays outside the repository.
  // Set WEBEXLITE_CAPTURE_DIR and optionally WEBEXLITE_CAPTURE_FONT to a Roboto
  // TTF supplied by the local Flutter SDK when inspecting these screenshots.
  setUpAll(() async {
    final font = Platform.environment['WEBEXLITE_CAPTURE_FONT'];
    if (font != null) {
      final loader = FontLoader('Roboto')
        ..addFont(
            Future.value(ByteData.sublistView(await File(font).readAsBytes())));
      await loader.load();
      final icons = File('${File(font).parent.path}/MaterialIcons-Regular.otf');
      if (await icons.exists()) {
        await (FontLoader('MaterialIcons')
              ..addFont(Future.value(
                  ByteData.sublistView(await icons.readAsBytes()))))
            .load();
      }
    }
  });

  tearDown(() async {
    await Hive.close();
    app.settingsDatabase = null;
    app.searchDatabase = null;
    app.accessToken = null;
    await directory.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester, double width,
      {bool dark = false}) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: MultiBlocProvider(
          providers: [
            BlocProvider<RoomsBloc>(create: (_) => _LoadedRoomsBloc(api)),
            BlocProvider<SearchBloc>(create: (_) => SearchBloc(webexApis: api)),
          ],
          child: RepaintBoundary(
              key: const ValueKey('workspace-capture'),
              child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: AppTheme.light,
                  darkTheme: AppTheme.dark,
                  themeMode: dark ? ThemeMode.dark : ThemeMode.light,
                  home: const HomePage()))),
    ));
    await tester.pump();
  }

  testWidgets('fixture construction performs no platform path or logging I/O',
      (tester) async {
    final platformCalls = <String>[];
    final filesystemCalls = <String>[];
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      platformCalls.add(call.method);
      return directory.path;
    });
    try {
      await IOOverrides.runZoned(() async {
        _FixtureApi();
        // Drains construction's asynchronous work without real filesystem I/O
        // or timing assumptions about the host's filesystem scheduling.
        await tester.pump();
        expect(platformCalls, isEmpty,
            reason:
                'The fixture must not construct a hidden path-provider logger.');
        expect(filesystemCalls, isEmpty,
            reason: 'The fixture must not initialize a filesystem log.');
      }, createDirectory: (path) {
        filesystemCalls.add('directory:$path');
        return _RecordedDirectory(path);
      }, createFile: (path) {
        filesystemCalls.add('file:$path');
        return _RecordedFile(path);
      });
    } finally {
      messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
    }
  });

  testWidgets('desktop has navigation rail, real inbox and conversation pane',
      (tester) async {
    await mount(tester, 1440);
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.text('Actual engineering space'), findsOneWidget);
    expect(find.text('Select a conversation'), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('tablet shows inbox and conversation without a rail',
      (tester) async {
    await mount(tester, 850);
    expect(find.byType(NavigationRail), findsNothing);
    expect(find.text('Select a conversation'), findsOneWidget);
    expect(find.byType(NavigationBar), findsOneWidget);
  });

  testWidgets('search hint sits beside the icon and stays vertically centered',
      (tester) async {
    for (final width in [390.0, 1440.0]) {
      for (final dark in [false, true]) {
        await mount(tester, width, dark: dark);
        final field = find.byType(TextField).first;
        final hint = find.text('Find a space or person');
        final icon =
            find.descendant(of: field, matching: find.byIcon(Icons.search));
        final hintRect = tester.getRect(hint);
        final iconRect = tester.getRect(icon);
        final iconSize = tester.widget<Icon>(icon).size!;
        final fieldWidget = tester.widget<TextField>(field);
        expect(fieldWidget.textAlign, TextAlign.start);
        expect(hintRect.left - (iconRect.center.dx + iconSize / 2),
            inInclusiveRange(8, 20),
            reason: 'Placeholder should start beside the search icon.');
        expect(hintRect.center.dy, closeTo(iconRect.center.dy, 1));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    }
  });

  testWidgets('search still submits, selects results and clears the field',
      (tester) async {
    await mount(tester, 390);
    await tester.enterText(find.byType(TextField).first, 'engineering');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(api.searchedQueries, ['engineering']);
    await tester.tap(find.text('Search result space'));
    await tester.pumpAndSettle();
    expect(api.requestedRooms, ['search-room']);
    await tester.tap(find.byTooltip('Back to messages'));
    await tester.pumpAndSettle();
    expect(find.text('Find a space or person'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'another query');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.clear));
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        isEmpty);
  });

  testWidgets('searches while typing and shows an explicit empty result',
      (tester) async {
    api.searchResponse = (_) async => {'items': <dynamic>[]};
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pumpAndSettle();
    expect(api.searchedQueries, ['Codex']);
    expect(find.text('No spaces or people found'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(find.text('No spaces or people found'), findsNothing);
  });

  testWidgets('selecting a person opens only their verified direct room',
      (tester) async {
    api.searchResponse = (_) async => {
          'items': [
            {
              'type': 'person',
              'data': {
                'id': 'person-codex',
                'displayName': 'Codex User',
                'emails': ['codex@example.com']
              }
            },
          ],
        };
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex User'));
    await tester.pumpAndSettle();
    expect(api.resolvedPeople, ['person-codex']);
    expect(api.requestedRooms, ['verified-direct']);
    expect(api.requestedRooms, isNot(contains('unrelated-direct')));
  });

  test('OAuth requests read-only membership access to verify direct chats', () {
    expect(WebexLoginGateway.scopes, contains('spark:memberships_read'));
  });

  testWidgets('a slow person lookup cannot replace a newer chosen conversation',
      (tester) async {
    final pending = Completer<Map<String, dynamic>?>();
    api.resolvePerson = () => pending.future;
    api.searchResponse = (_) async => {
          'items': [
            {
              'type': 'person',
              'data': {'id': 'person-codex', 'displayName': 'Codex User'}
            },
          ],
        };
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex User'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    pending.complete(
        {'id': 'late-direct', 'title': 'Codex User', 'type': 'direct'});
    await tester.pumpAndSettle();
    expect(api.requestedRooms, ['room-a']);
  });

  testWidgets('search failure is visible instead of an unrelated dropdown',
      (tester) async {
    api.searchResponse = (_) async => throw StateError('internal-detail');
    await mount(tester, 390);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('Could not search. Please try again.'), findsOneWidget);
    expect(find.textContaining('internal-detail'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an older response cannot replace the current search',
      (tester) async {
    final old = Completer<Map<String, dynamic>>();
    api.searchResponse = (query) async =>
        query == 'old' ? await old.future : {'items': <dynamic>[]};
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'old');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    old.complete({
      'items': [
        {
          'type': 'room',
          'data': {'id': 'old', 'title': 'Stale old result'}
        },
      ],
    });
    await tester.pumpAndSettle();
    expect(find.text('Stale old result'), findsNothing);
    expect(find.text('No spaces or people found'), findsOneWidget);
  });

  testWidgets('rapid edits search only the final query', (tester) async {
    await mount(tester, 1440);
    final field = find.byType(TextField).first;
    for (final query in ['C', 'Co', 'Cod', 'Codex']) {
      await tester.enterText(field, query);
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(api.searchedQueries, isEmpty);
    await tester.pumpAndSettle();
    expect(api.searchedQueries, ['Codex']);
  });

  testWidgets('clearing an in-flight search does not reopen stale results',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.searchResponse = (_) => pending.future;
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(api.searchedQueries, ['Codex']);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pump();
    pending.complete({'items': <dynamic>[]});
    await tester.pumpAndSettle();
    expect(find.text('No spaces or people found'), findsNothing);
  });

  test('legacy unfiltered caches are replaced and new caches are reused',
      () async {
    app.searchDatabase = await Hive.openBox('search');
    await app.searchDatabase!.putAll({
      'codex': [
        {
          'type': 'room',
          'data': {'id': 'wrong', 'title': 'Unrelated cached room'}
        },
      ],
      'codex_cached_at': DateTime.now().millisecondsSinceEpoch,
    });
    final bloc = SearchBloc(webexApis: api);
    try {
      var loaded = bloc.stream.firstWhere((state) => state is SearchLoaded);
      bloc.add(const PerformSearch('Codex'));
      var state =
          await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
      expect(api.searchedQueries, ['Codex']);
      expect(state.results.single.data['id'], 'search-room');
      loaded = bloc.stream.firstWhere((state) => state is SearchLoaded);
      bloc.add(const PerformSearch('CODEX'));
      state = await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
      expect(api.searchedQueries, ['Codex']);
      expect(state.results.single.data['id'], 'search-room');
    } finally {
      await bloc.close();
    }
  });

  testWidgets('mobile shows inbox only and retains search across rebuild',
      (tester) async {
    await mount(tester, 390);
    expect(find.byType(NavigationRail), findsNothing);
    expect(find.text('Select a conversation'), findsNothing);
    expect(find.byType(NavigationBar), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'engineering');
    await tester.pump();
    expect(find.text('engineering'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('mobile chat hides navigation and Back restores inbox search',
      (tester) async {
    await mount(tester, 390);
    await tester.enterText(find.byType(TextField).first, 'engineering');
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    await tester.tap(find.byTooltip('Back to messages'));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.text('engineering'), findsOneWidget);
  });

  testWidgets(
      'mobile to desktop transition keeps one conversation and one load',
      (tester) async {
    await mount(tester, 390);
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage, skipOffstage: false), findsOneWidget);
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(api.requestedRooms, ['room-a']);
  });

  testWidgets('capture actual desktop and mobile light and dark layouts',
      (tester) async {
    final output = Directory(Platform.environment['WEBEXLITE_CAPTURE_DIR']!);
    await tester.runAsync(() => output.create(recursive: true));
    Future<void> capture(String name) async {
      await tester.pumpAndSettle();
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('workspace-capture')));
      await tester.runAsync(() async {
        final rendered = await boundary.toImage(pixelRatio: 1);
        final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
        await File('${output.path}/$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        rendered.dispose();
      });
    }

    for (final dark in [false, true]) {
      final label = dark ? 'dark' : 'light';
      await mount(tester, 1440, dark: dark);
      await tester.tap(find.byKey(const ValueKey('room-room-a')));
      await capture('desktop-$label');
      await tester.pumpWidget(const SizedBox.shrink());
      await mount(tester, 390, dark: dark);
      await capture('mobile-inbox-$label');
      await tester.tap(find.byKey(const ValueKey('room-room-a')));
      await capture('mobile-chat-$label');
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: Platform.environment['WEBEXLITE_CAPTURE_DIR'] == null);
}
