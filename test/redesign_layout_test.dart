import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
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
import 'package:webexlite/screens/ai_page/ai_page.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/calls_page/calls_page.dart';
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/login_page/login_gateway.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/meetings_page.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_event.dart';
import 'package:webexlite/screens/search_page/bloc/search_state.dart';
import 'package:webexlite/screens/teams_page/teams_page.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

class _FixtureApi extends WebexApis implements WebexSearchReader {
  _FixtureApi()
      : super(
            logger: _QuietFixtureLogger(),
            customApiClient: _FixtureApiClient());

  final _searchPages = <String, Future<Map<String, dynamic>>>{};
  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken}) async {
    if (resource == 'messages') {
      return (rows: <Map<String, dynamic>>[], next: null);
    }
    // Room-only submit and combined pagination share the fixture response
    // for this query. A newer query owns a different pending response.
    if (resource == 'rooms') {
      _searchPages[query] = search(query: query);
    }
    final response =
        await _searchPages.putIfAbsent(query, () => search(query: query));
    final type = resource == 'rooms' ? 'room' : 'person';
    return (
      rows: (response['items'] as List)
          .where((row) => row['type'] == type)
          .map((row) => Map<String, dynamic>.from(row['data'] as Map))
          .toList(),
      next: null,
    );
  }

  bool offlineMessages = false;
  final requestedRooms = <String>[];
  final requestedMessageContexts = <String>[];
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
    if (offlineMessages) throw StateError('offline');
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

  @override
  Future<Map<String, dynamic>> getMessage(String messageId,
      {required String roomId}) async {
    requestedMessageContexts.add(messageId);
    return {
      'id': messageId,
      'roomId': roomId,
      'roomType': 'group',
      'text': 'Needle cached original',
      'created': '2026-11-28T06:00:00Z'
    };
  }
}

// Positive visual captures need an identified account and a known sender.
// Keep navigation/error fixtures above unchanged for all other tests.
class _CaptureApi extends _FixtureApi {
  static const _personId = 'capture-owner';
  static const _email = 'capture@example.invalid';

  @override
  Future<Map<String, dynamic>> getMe() async => {
        'id': _personId,
        'emails': [_email],
        'displayName': 'Capture User',
      };

  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    final page = await super
        .getMessages(max: max, roomId: roomId, before: before, after: after);
    return {
      ...page,
      'items': [
        for (final item in page['items'] as List)
          {
            ...item as Map<String, dynamic>,
            'personId': _personId,
            'personEmail': _email,
          },
      ],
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
  Future<Map<String, dynamic>> Function(String, Map<String, dynamic>)? read;
  Future<Response<dynamic>> Function(String, Map<String, dynamic>)? response;
  @override
  Future<Response<dynamic>> get(String url,
          {Map<String, String>? headers,
          Object? data,
          Map<String, dynamic>? queryParams,
          Options? options}) async =>
      await response?.call(url, queryParams ?? {}) ??
      Response(
          requestOptions: RequestOptions(),
          data: await read!(url, queryParams ?? {}));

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

class _PendingSectionBox extends Fake implements Box<dynamic> {
  final pending = Completer<void>();
  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => null;
  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream.empty();
  @override
  Future<void> put(dynamic key, dynamic value) => pending.future;
}

// Navigation tests do not exercise disk durability. Keep cache writes inside
// the widget fake clock; real Hive ownership is tested independently.
class _MemoryCacheBox extends Fake implements Box<dynamic> {
  final _items = <dynamic, dynamic>{};
  @override
  bool get isOpen => true;
  @override
  Iterable<dynamic> get keys => _items.keys;
  @override
  Iterable<dynamic> get values => _items.values;
  @override
  bool containsKey(dynamic key) => _items.containsKey(key);
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      _items[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async {
    _items[key] = value;
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    _items.addAll(entries);
  }

  @override
  Future<void> delete(dynamic key) async {
    _items.remove(key);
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
    app.roomsDatabase = null;
    app.peopleDatabase = null;
    app.messagesDatabase = null;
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
            BlocProvider<CallsBloc>(create: (_) => CallsBloc(webexApis: api)),
            BlocProvider<MeetingsBloc>(
                create: (_) => MeetingsBloc(webexApis: api)),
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

  Future<void> showAllRooms(WidgetTester tester) async {
    final all = find.widgetWithText(ChoiceChip, 'All');
    await tester.ensureVisible(all);
    await tester.tap(all);
    await tester.pumpAndSettle();
  }

  Future<void> pinCustomSections() async {
    final store = ChatSections.capture();
    final customIds = store.sections.map((section) => 'custom:${section.id}');
    await store.saveLayout(
        store.order([
          'builtin:All',
          'builtin:Unread',
          'builtin:Focused',
          'builtin:Favorites',
          ...customIds,
          'builtin:Saved',
          'builtin:Reminders',
          'builtin:Drafts',
          'builtin:Mentions',
        ]),
        {...store.pinned, ...customIds});
  }

  for (final width in [390.0, 1129.0]) {
    testWidgets('static AI destination and tab navigation at width $width',
        (tester) async {
      await mount(tester, width);
      final nav = find.byType(width < 1100 ? NavigationBar : NavigationRail);
      Finder destination(String label) =>
          find.descendant(of: nav, matching: find.text(label));
      int? selectedIndex() => switch (tester.widget(nav)) {
            NavigationBar bar => bar.selectedIndex,
            NavigationRail rail => rail.selectedIndex,
            _ => throw StateError('Expected workspace navigation'),
          };
      Future<void> select(String label, int index) async {
        await tester.tap(destination(label));
        await tester.pumpAndSettle();
        expect(selectedIndex(), index);
      }

      expect(
          find
              .descendant(of: nav, matching: find.byType(Text))
              .evaluate()
              .map((element) => (element.widget as Text).data)
              .where((label) => ['Messages', 'Calls', 'Meetings', 'Teams', 'AI']
                  .contains(label)),
          ['Messages', 'Calls', 'Meetings', 'Teams', 'AI']);
      final search = find.byType(TextField).first;
      await tester.enterText(search, 'AI navigation fixture');
      await tester.pumpAndSettle();
      await select('AI', 4);

      final page = find.byType(AiPage);
      Finder sampleText(String value) =>
          find.descendant(of: page, matching: find.text(value));
      expect(sampleText('AI'), findsOneWidget);
      expect(sampleText('Conversation examples'), findsOneWidget);
      expect(sampleText('Maya Design Review · Sample chat'), findsOneWidget);
      final samples = [
        'Catch-up',
        'The team moved the design review to Friday.',
        'Question',
        'What did we decide about the launch?',
        'Reply draft',
        'Friday works. I’ll bring the revised draft.',
        'Action item',
        'Maya will share the revised draft on Thursday.',
      ];
      var previousY =
          tester.getTopLeft(sampleText('Maya Design Review · Sample chat')).dy;
      for (final sample in samples) {
        final currentY = tester.getTopLeft(sampleText(sample)).dy;
        expect(currentY, greaterThan(previousY));
        previousY = currentY;
      }
      expect(find.descendant(of: page, matching: find.byType(InkWell)),
          findsNothing);
      expect(find.text('Load more'), findsNothing);
      expect(api.searchedQueries, isEmpty);
      expect(api.requestedRooms, isEmpty);

      final folder = Platform.environment['WEBEXLITE_AI_CAPTURE_DIR'];
      if (folder != null) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('workspace-capture')));
        await tester.runAsync(() async {
          final rendered = await boundary.toImage(pixelRatio: 1);
          final bytes =
              await rendered.toByteData(format: ui.ImageByteFormat.png);
          await File('$folder/ai-${width.toInt()}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          rendered.dispose();
        });
      }

      await select('Teams', 3);
      expect(find.byType(TeamsPage), findsOneWidget);
      expect(page, findsNothing);
      await select('AI', 4);
      await select('Calls', 1);
      expect(find.byType(CallsPage), findsOneWidget);
      await select('AI', 4);
      await select('Meetings', 2);
      expect(find.byType(MeetingsPage), findsOneWidget);
      await select('AI', 4);
      await select('Messages', 0);
      expect(page, findsNothing);
      expect(tester.widget<TextField>(search).controller!.text,
          'AI navigation fixture');

      await tester.enterText(search, 'Search');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Search result space'));
      await tester.pumpAndSettle();
      if (width < 1100) {
        expect(nav, findsNothing);
        await tester.tap(find.byTooltip('Back to messages'));
        await tester.pumpAndSettle();
        expect(selectedIndex(), 0);
      } else {
        await select('AI', 4);
        await select('Messages', 0);
        expect(tester.widget<MessagesPage>(find.byType(MessagesPage)).roomId,
            'search-room');
      }
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final width in [390.0, 1200.0]) {
    testWidgets('Unread is a protected default section at width $width',
        (tester) async {
      await mount(tester, width);
      final chips =
          tester.widgetList<ChoiceChip>(find.byType(ChoiceChip)).toList();
      expect(chips.map((chip) => (chip.label as Text).data).take(4),
          ['All', 'Unread', 'Focused', 'Favorites']);
      final unread = find.widgetWithText(ChoiceChip, 'Unread');
      await tester.tap(unread);
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(unread).selected, isTrue);
      expect(find.text('No unread chats'), findsOneWidget);
      await tester.longPress(unread);
      await tester.pumpAndSettle();
      expect(find.text('Delete section'), findsNothing);
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'Favorites'));
      await tester.tap(find.widgetWithText(ChoiceChip, 'Favorites'));
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(unread).selected, isFalse);
      await tester.ensureVisible(unread);
      await tester.tap(unread);
      await tester.pumpAndSettle();
      expect(
          tester.widget<RoomsPage>(find.byType(RoomsPage)).unreadOnly, isTrue);
      await tester.enterText(find.byType(TextField).first, 'engineering');
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(unread).selected, isFalse);
      expect(
          tester.widget<RoomsPage>(find.byType(RoomsPage)).unreadOnly, isFalse);
    });

    testWidgets('custom section creation at width $width', (tester) async {
      app.accountPreferencesDatabase =
          await tester.runAsync(() => Hive.openBox('section-preferences'));
      addTearDown(() => app.accountPreferencesDatabase = null);
      await mount(tester, width);
      expect(find.byTooltip('Create section'), findsOneWidget);
      await tester.ensureVisible(find.byTooltip('Create section'));
      await tester.tap(find.byTooltip('Create section'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(find.text('Enter a section name.'), findsOneWidget);
      await tester.enterText(
          find.byKey(const ValueKey('section-name')), 'Tech');
      await tester.runAsync(() async {
        await tester.tap(find.text('Create'));
        await app.accountPreferencesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ChoiceChip, 'Tech'), findsNothing);
      final created = ChatSections.capture().sections.single;
      expect(created.name, 'Tech');
      expect(ChatSections.capture().pinned,
          isNot(contains('custom:${created.id}')));
      await tester.tap(find.byTooltip('Manage sections'));
      await tester.pumpAndSettle();
      expect(find.text('Manage sections'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.widgetWithText(ListTile, 'Tech'),
        80,
        scrollable: find.descendant(
          of: find.byType(ReorderableListView),
          matching: find.byType(Scrollable),
        ),
      );
      expect(find.widgetWithText(ListTile, 'Tech'), findsOneWidget);
      final pin = find.descendant(
        of: find.widgetWithText(ListTile, 'Tech'),
        matching: find.byTooltip('Pin section'),
      );
      await tester.ensureVisible(pin);
      await tester.pumpAndSettle();
      await tester.tap(pin);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Done'));
        await app.accountPreferencesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'Tech'));
      expect(find.widgetWithText(ChoiceChip, 'Tech'), findsOneWidget);
      final customChip =
          tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Tech'));
      expect(customChip.selected, isFalse);
      expect(customChip.showCheckmark, isFalse);
      expect(
          tester.getCenter(find.byTooltip('Create section')).dx,
          greaterThan(
              tester.getCenter(find.widgetWithText(ChoiceChip, 'Tech')).dx),
          reason: 'The add-section chip stays after custom sections.');
      expect(find.text('No chats in this section'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.ensureVisible(find.byTooltip('Create section'));
      await tester.tap(find.byTooltip('Create section'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.byKey(const ValueKey('section-name')), ' tech ');
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(find.text('A section with this name already exists.'),
          findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'All'));
      await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
      await tester.pumpAndSettle();
      await tester.longPress(find.byKey(const ValueKey('room-room-a')));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.playlist_add), findsOneWidget);
      for (final icon in tester.widgetList<Icon>(find.descendant(
          of: find.byType(PopupMenuItem<void>), matching: find.byType(Icon)))) {
        expect(icon.size, 20);
      }
      expect(
          tester.getRect(find.text('Add to section')).left -
              tester.getRect(find.byIcon(Icons.playlist_add)).right,
          closeTo(12, 0.1));
      await tester.tap(find.text('Add to section'));
      await tester.pumpAndSettle();
      expect(find.byType(SimpleDialog), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(SimpleDialogOption, 'Tech'));
        await app.accountPreferencesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'Tech'));
      await tester.tap(find.widgetWithText(ChoiceChip, 'Tech'));
      await tester.pumpAndSettle();
      expect(find.text('Actual engineering space'), findsOneWidget);
      await tester.longPress(find.byKey(const ValueKey('room-room-a')));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.playlist_remove), findsOneWidget);
      expect(tester.widget<Icon>(find.byIcon(Icons.playlist_remove)).size, 20);
      await tester.runAsync(() async {
        await tester.tap(find.text('Remove from section'));
        await app.accountPreferencesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(find.text('No chats in this section'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('legacy custom Unread is preserved and disambiguated',
      (tester) async {
    app.accountPreferencesDatabase =
        await tester.runAsync(() => Hive.openBox('section-preferences'));
    addTearDown(() => app.accountPreferencesDatabase = null);
    final saved = {
      'unread': {
        'name': 'Unread',
        'rooms': {
          'legacy-chat': {
            'id': 'legacy-chat',
            'title': 'Legacy section chat',
            'type': 'group',
            'creatorId': 'creator',
            'created': '2026-11-28T06:00:00Z',
          }
        },
      }
    };
    await tester.runAsync(() =>
        app.accountPreferencesDatabase!.put(ChatSections.storageKey, saved));
    await tester.runAsync(() async {
      final store = ChatSections.capture();
      await store.saveLayout(
          store.order([
            'builtin:All',
            'builtin:Unread',
            'builtin:Focused',
            'builtin:Favorites',
            'custom:unread',
            'builtin:Saved',
            'builtin:Reminders',
            'builtin:Drafts',
            'builtin:Mentions',
          ]),
          {...store.pinned, 'custom:unread'});
    });
    await mount(tester, 1200);
    final custom = find.widgetWithText(ChoiceChip, 'Unread (custom)');
    expect(find.widgetWithText(ChoiceChip, 'Unread'), findsOneWidget);
    await tester.ensureVisible(custom);
    await tester.tap(custom);
    await tester.pumpAndSettle();
    expect(find.text('Legacy section chat'), findsOneWidget);
    expect(
        tester.widget<RoomsPage>(find.byType(RoomsPage)).unreadOnly, isFalse);
    expect(app.accountPreferencesDatabase!.get(ChatSections.storageKey), saved);
    expect(tester.getCenter(find.byTooltip('Create section')).dx,
        greaterThan(tester.getCenter(custom).dx));
  });

  testWidgets(
      'section shows saved chat outside loaded page and hides blocked chat',
      (tester) async {
    app.accountPreferencesDatabase =
        await tester.runAsync(() => Hive.openBox('section-preferences'));
    app.blockDatabase =
        await tester.runAsync(() => Hive.openBox('section-blocks'));
    addTearDown(() {
      app.accountPreferencesDatabase = null;
      app.blockDatabase = null;
    });
    await tester.runAsync(() async {
      final store = ChatSections.capture();
      final id = await store.create('Tech');
      await store.setRoom(
          id,
          Room(
              id: 'older',
              title: 'Saved older conversation',
              type: 'group',
              creatorId: 'p',
              created: '2026-11-29T00:00:00Z'),
          included: true);
      await store.saveLayout(
          store.order([
            'builtin:All',
            'builtin:Unread',
            'builtin:Focused',
            'builtin:Favorites',
            'custom:$id',
            'builtin:Saved',
            'builtin:Reminders',
            'builtin:Drafts',
            'builtin:Mentions',
          ]),
          {...store.pinned, 'custom:$id'});
    });
    await mount(tester, 390);
    await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'Tech'));
    await tester.tap(find.widgetWithText(ChoiceChip, 'Tech'));
    await tester.pumpAndSettle();
    expect(find.text('Saved older conversation'), findsOneWidget);
    expect(find.text('Actual engineering space'), findsNothing);
    await tester.runAsync(() => app.blockDatabase!.put('older', true));
    await tester.pumpAndSettle();
    expect(find.text('Saved older conversation'), findsNothing);
    expect(find.text('No chats in this section'), findsOneWidget);
  });

  for (final width in [390.0, 1200.0]) {
    testWidgets('custom section deletion at width $width', (tester) async {
      app.accountPreferencesDatabase =
          await tester.runAsync(() => Hive.openBox('section-preferences'));
      addTearDown(() => app.accountPreferencesDatabase = null);
      await tester.runAsync(() async {
        await ChatSections.capture().create('Tech');
        await ChatSections.capture().create('Work');
        await pinCustomSections();
      });
      await mount(tester, width);
      final tech = find.widgetWithText(ChoiceChip, 'Tech');
      await tester.ensureVisible(tech);
      await tester.tap(tech);
      await tester.pumpAndSettle();
      await tester.longPress(tech);
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.delete_outline), findsOneWidget);
      await tester.tap(find.text('Delete section'));
      await tester.pumpAndSettle();
      expect(find.textContaining('chats will be kept'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(tester.widget<ChoiceChip>(tech).selected, isTrue);
      await tester.longPress(tech);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete section'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
        await app.accountPreferencesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(tech, findsNothing);
      expect(find.widgetWithText(ChoiceChip, 'Work'), findsOneWidget);
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'All'));
      expect(
          tester
              .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'All'))
              .selected,
          isTrue);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('right-click deletion preserves another selected section',
      (tester) async {
    app.accountPreferencesDatabase =
        await tester.runAsync(() => Hive.openBox('section-preferences'));
    addTearDown(() => app.accountPreferencesDatabase = null);
    await tester.runAsync(() async {
      await ChatSections.capture().create('Tech');
      await ChatSections.capture().create('Work');
      await pinCustomSections();
    });
    await mount(tester, 1200);
    final work = find.widgetWithText(ChoiceChip, 'Work');
    await tester.ensureVisible(work);
    await tester.tap(work);
    await tester.pumpAndSettle();
    final tech = find.widgetWithText(ChoiceChip, 'Tech');
    await tester.ensureVisible(tech);
    await tester.tap(tech, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete section'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await app.accountPreferencesDatabase!.flush();
    });
    await tester.pumpAndSettle();
    expect(tech, findsNothing);
    expect(tester.widget<ChoiceChip>(work).selected, isTrue);
    expect(tester.takeException(), isNull);
  });

  for (final change in ['account', 'restore', 'replacement']) {
    testWidgets('stale section delete confirmation preserves $change',
        (tester) async {
      app.accountPreferencesDatabase =
          await tester.runAsync(() => Hive.openBox('section-preferences'));
      final generation = app.currentAccountGeneration;
      addTearDown(() {
        app.accountPreferencesDatabase = null;
        app.currentAccountGeneration = generation;
        app.databaseRestoreInProgress.value = false;
      });
      await tester.runAsync(() async {
        await ChatSections.capture().create('Tech');
        await pinCustomSections();
      });
      await mount(tester, 390);
      await tester.ensureVisible(find.widgetWithText(ChoiceChip, 'Tech'));
      await tester.longPress(find.widgetWithText(ChoiceChip, 'Tech'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete section'));
      await tester.pumpAndSettle();
      if (change == 'account') {
        app.currentAccountGeneration++;
      } else if (change == 'restore') {
        app.databaseRestoreInProgress.value = true;
        app.databaseRestoreInProgress.value = false;
      } else {
        await tester.runAsync(() async {
          final store = ChatSections.capture();
          await store.delete(store.sections.single);
          await store.create('Tech');
          await pinCustomSections();
        });
      }
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(ChatSections.capture().sections.single.name, 'Tech');
      expect(tester.takeException(), isNull);
    });
  }

  for (final restore in [false, true]) {
    testWidgets(
        'stale section dialogs cannot write after ${restore ? 'restore' : 'account change'}',
        (tester) async {
      app.accountPreferencesDatabase =
          await tester.runAsync(() => Hive.openBox('section-preferences'));
      final generation = app.currentAccountGeneration;
      addTearDown(() {
        app.accountPreferencesDatabase = null;
        app.currentAccountGeneration = generation;
        app.databaseRestoreInProgress.value = false;
      });
      await mount(tester, 390);
      await tester.ensureVisible(find.byTooltip('Create section'));
      await tester.tap(find.byTooltip('Create section'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.byKey(const ValueKey('section-name')), 'Secret');
      if (restore) {
        app.databaseRestoreInProgress.value = true;
        app.databaseRestoreInProgress.value = false;
      } else {
        app.currentAccountGeneration++;
      }
      await tester.tap(find.text('Create'));
      await tester.pumpAndSettle();
      expect(ChatSections.capture().sections, isEmpty);
      expect(find.widgetWithText(ChoiceChip, 'Secret'), findsNothing);
    });
  }

  testWidgets('dismissed pending section save cannot pop a newer route',
      (tester) async {
    final box = _PendingSectionBox();
    app.accountPreferencesDatabase = box;
    addTearDown(() => app.accountPreferencesDatabase = null);
    await mount(tester, 390);
    await tester.ensureVisible(find.byTooltip('Create section'));
    await tester.tap(find.byTooltip('Create section'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('section-name')), 'Tech');
    await tester.tap(find.text('Create'));
    await tester.pump();
    await tester.tapAt(const Offset(4, 4));
    await tester.pump();
    Navigator.of(tester.element(find.byType(HomePage)))
        .push(MaterialPageRoute<void>(
      builder: (_) => const Scaffold(body: Text('Newer route stays open')),
    ));
    box.pending.complete();
    await tester.pumpAndSettle();
    expect(find.text('Newer route stays open'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('section persistence failure is shown without selecting success',
      (tester) async {
    final box = _PendingSectionBox();
    app.accountPreferencesDatabase = box;
    addTearDown(() => app.accountPreferencesDatabase = null);
    await mount(tester, 390);
    await tester.ensureVisible(find.byTooltip('Create section'));
    await tester.tap(find.byTooltip('Create section'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('section-name')), 'Tech');
    await tester.tap(find.text('Create'));
    await tester.pump();
    box.pending.completeError(StateError('Disk full'));
    await tester.pumpAndSettle();
    expect(find.text('Could not save section.'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, 'Tech'), findsNothing);
  });

  for (final stage in ['menu', 'dialog']) {
    for (final restore in [false, true]) {
      testWidgets(
          'stale section $stage cannot assign after ${restore ? 'restore' : 'account change'}',
          (tester) async {
        app.accountPreferencesDatabase =
            await tester.runAsync(() => Hive.openBox('section-preferences'));
        final generation = app.currentAccountGeneration;
        addTearDown(() {
          app.accountPreferencesDatabase = null;
          app.currentAccountGeneration = generation;
          app.databaseRestoreInProgress.value = false;
        });
        await tester.runAsync(() async {
          await ChatSections.capture().create('Tech');
          await pinCustomSections();
        });
        await mount(tester, 390);
        await showAllRooms(tester);
        await tester.longPress(find.byKey(const ValueKey('room-room-a')));
        await tester.pumpAndSettle();
        if (stage == 'dialog') {
          await tester.tap(find.text('Add to section'));
          await tester.pumpAndSettle();
        }
        if (restore) {
          app.databaseRestoreInProgress.value = true;
          app.databaseRestoreInProgress.value = false;
        } else {
          app.currentAccountGeneration++;
        }
        await tester.tap(stage == 'dialog'
            ? find.widgetWithText(SimpleDialogOption, 'Tech')
            : find.text('Add to section'));
        await tester.pumpAndSettle();
        expect(ChatSections.capture().sections.single.rooms, isEmpty);
        expect(tester.takeException(), isNull);
      });
    }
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
    await showAllRooms(tester);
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

  testWidgets('desktop Back deselects the chat and preserves inbox search',
      (tester) async {
    await mount(tester, 1440);
    await showAllRooms(tester);
    await tester.enterText(find.byType(TextField).first, 'engineering');
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsOneWidget);
    final back = find.byTooltip('Back to messages');
    expect(back, findsOneWidget);
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage, skipOffstage: false), findsNothing);
    expect(find.text('Select a conversation'), findsOneWidget);
    expect(tester.widget<RoomsPage>(find.byType(RoomsPage)).selectedRoomId,
        isNull);
    expect(find.text('engineering'), findsOneWidget);
    tester.view.physicalSize = const Size(390, 900);
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pumpAndSettle();
    expect(find.text('Select a conversation'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsOneWidget);
    expect(api.requestedRooms, ['room-a', 'room-a']);
  });

  testWidgets('1280 by 800 launch size shows the desktop workspace',
      (tester) async {
    await mount(tester, 1280);
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pump();
    await showAllRooms(tester);
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    expect(find.text('Actual engineering space'), findsOneWidget);
    expect(find.text('Select a conversation'), findsOneWidget);
    expect(tester.getRect(find.byType(RoomsPage)).right,
        lessThan(tester.getRect(find.text('Select a conversation')).left));
    expect(tester.takeException(), isNull);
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
    await tester.enterText(find.byType(TextField).first, 'Search');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(api.searchedQueries, ['Search']);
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

  testWidgets('global search scroll reveals the next buffered local matches',
      (tester) async {
    await tester.runAsync(() async {
      app.roomsDatabase = await Hive.openBox('rooms');
      await app.roomsDatabase!.put(
          'rooms',
          List.generate(
              25, (i) => {'id': 'cached-$i', 'title': 'Needle cached $i'}));
    });
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Needle');
    await tester.pumpAndSettle();
    final bloc = tester.element(find.byType(HomePage)).read<SearchBloc>();
    expect((bloc.state as SearchLoaded).results.length, 10);
    await tester.drag(
        find.descendant(
            of: find.byKey(const ValueKey('global-search-Needle')),
            matching: find.byType(ListView)),
        const Offset(0, -700));
    await tester.pumpAndSettle();
    expect(
        (bloc.state as SearchLoaded).results.length, greaterThanOrEqualTo(20));
    expect(api.searchedQueries, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1129.0]) {
    testWidgets('cache-first search and offline direct navigation at $width',
        (tester) async {
      final cache = _MemoryCacheBox();
      app.roomsDatabase = cache;
      await cache.putAll({
        RoomInboxCache.fullRoomKey('direct-maya'): {
          'id': 'direct-maya',
          'title': 'Maya Chen',
          'type': 'direct',
        },
      });
      app.peopleDatabase = _MemoryCacheBox();
      await app.peopleDatabase!.put('person-maya', {
        'id': 'person-maya',
        'displayName': 'Maya Rios',
        'title': 'Design Operations Lead',
      });
      app.messagesDatabase = _MemoryCacheBox();
      await app.messagesDatabase!.put('direct-maya', [
        {
          'id': 'maya-message',
          'roomId': 'direct-maya',
          'roomType': 'direct',
          'text': 'Maya, the revised draft is ready.',
          'created': '2026-11-28T06:00:00Z'
        }
      ]);
      await mount(tester, width);
      final field = find.byType(TextField).first;
      Future<void> capture(String state) async {
        final folder = Platform.environment['WEBEXLITE_SEARCH_CAPTURE_DIR'];
        if (folder == null) return;
        final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('workspace-capture')));
        await tester.runAsync(() async {
          final rendered = await boundary.toImage(pixelRatio: 1);
          final bytes =
              await rendered.toByteData(format: ui.ImageByteFormat.png);
          await File('$folder/search-${width.toInt()}-$state.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          rendered.dispose();
        });
      }

      await tester.enterText(field, 'kepler');
      await tester.pumpAndSettle();
      expect(find.text('No matches'), findsOneWidget);
      expect(find.text('Try a different search.'), findsOneWidget);
      await capture('empty');
      await tester.enterText(field, 'maya');
      await tester.pumpAndSettle();
      expect(api.searchedQueries, isEmpty);
      expect(find.text('Maya Chen'), findsOneWidget);
      expect(find.text('Direct message'), findsOneWidget);
      expect(find.text('Maya Rios'), findsOneWidget);
      expect(find.text('Person'), findsOneWidget);
      expect(find.text('Design Operations Lead'), findsNothing);
      expect(find.text('Search results'), findsNothing);
      expect(find.text('On this device'), findsNothing);
      final firstRow = find.widgetWithText(MenuItemButton, 'Maya Chen');
      expect(tester.getTopLeft(firstRow).dy,
          closeTo(tester.getBottomLeft(field).dy, 2));
      expect(find.text('Maya, the revised draft is ready.'), findsOneWidget);
      await capture('cached');

      final pending = Completer<Map<String, dynamic>>();
      api.searchResponse = (_) => pending.future;
      await tester.tap(find.text('Load more'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(api.searchedQueries, ['maya']);
      expect(find.text('Loading more…'), findsOneWidget);
      expect(find.text('Maya Chen'), findsOneWidget);
      await capture('loading');
      pending.completeError(StateError('internal network detail'));
      await tester.pumpAndSettle();
      expect(find.text('Try again'), findsOneWidget);
      expect(find.text('Couldn’t load more results.'), findsOneWidget);
      expect(find.text('Maya Chen'), findsOneWidget);
      expect(find.textContaining('internal network detail'), findsNothing);
      await capture('failed');

      api.offlineMessages = true;
      await tester.tap(find.text('Maya Chen'));
      await tester.pumpAndSettle();
      expect(tester.widget<MessagesPage>(find.byType(MessagesPage)).roomId,
          'direct-maya');
      expect(find.text('Maya, the revised draft is ready.', findRichText: true),
          findsOneWidget);
      expect(api.resolvedPeople, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('remote Person results use names at $width', (tester) async {
      api.searchResponse = (_) async => {
            'items': [
              {
                'type': 'person',
                'data': {
                  'id': 'preferred-name',
                  'displayName': 'Maya Chen',
                  'firstName': 'Different',
                  'title': 'Design Operations Lead',
                },
              },
              {
                'type': 'person',
                'data': {
                  'id': 'name-parts',
                  'displayName': '  ',
                  'firstName': ' Maya ',
                  'lastName': ' Rios ',
                  'email': 'maya.rios@example.com',
                  'title': 'Designer',
                },
              },
              {
                'type': 'person',
                'data': {
                  'id': 'no-name',
                  'email': 'maya@example.com',
                  'title': 'Engineer',
                },
              },
            ],
          };
      await mount(tester, width);
      final field = find.byType(TextField).first;
      await tester.enterText(field, 'maya');
      await tester.pumpAndSettle();
      expect(api.searchedQueries, isEmpty);
      await tester.tap(find.text('Load more'));
      await tester.pumpAndSettle();
      expect(api.searchedQueries, ['maya']);
      for (final name in ['Maya Chen', 'Maya Rios', 'Unknown person']) {
        expect(find.widgetWithText(MenuItemButton, name), findsOneWidget);
      }
      for (final label in [
        'Search results',
        'On this device',
        'Design Operations Lead',
        'Designer',
        'Engineer',
      ]) {
        expect(find.text(label), findsNothing);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'global search labels markdown-only and HTML-only message matches',
      (tester) async {
    app.messagesDatabase = _MemoryCacheBox();
    await app.messagesDatabase!.put('room', [
      {
        'id': 'markdown-only',
        'roomId': 'room',
        'markdown': 'Needle markdown-only result'
      },
      {
        'id': 'html-only',
        'roomId': 'room',
        'html': '<p>Needle HTML-only result</p>'
      },
    ]);
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Needle');
    await tester.pumpAndSettle();
    expect(find.text('Needle markdown-only result'), findsOneWidget);
    expect(find.text('Needle HTML-only result'), findsOneWidget);
    expect(find.text('Result'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'a global message result opens its exact room and message context',
      (tester) async {
    app.searchDatabase = _MemoryCacheBox();
    app.messagesDatabase = _MemoryCacheBox();
    await app.messagesDatabase!.put('context-room', [
      {
        'id': 'context-message',
        'roomId': 'context-room',
        'roomType': 'group',
        'text': 'Needle cached original',
        'created': '2026-11-28T06:00:00Z'
      }
    ]);
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Needle');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Needle cached original'));
    await tester.pumpAndSettle();
    final conversation = tester.widget<MessagesPage>(find.byType(MessagesPage));
    expect(conversation.roomId, 'context-room');
    expect(conversation.initialMessage?.id, 'context-message');
    expect(api.requestedMessageContexts, ['context-message']);
    await tester.tap(find.text('Back to conversation'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'Needle');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Needle cached original'));
    await tester.pumpAndSettle();
    expect(
        api.requestedMessageContexts, ['context-message', 'context-message']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('searches while typing and shows an explicit empty result',
      (tester) async {
    api.searchResponse = (_) async => {'items': <dynamic>[]};
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pumpAndSettle();
    expect(api.searchedQueries, isEmpty);
    expect(find.text('No matches'), findsOneWidget);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(find.text('No matches'), findsNothing);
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
    await tester.tap(find.text('Load more'));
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
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Load more'));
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

  testWidgets('Back prevents a pending person lookup reopening a conversation',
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
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pumpAndSettle();
    await tester.tap(find.text('Load more'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Codex User'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back to messages'));
    await tester.pumpAndSettle();
    pending.complete(
        {'id': 'late-direct', 'title': 'Codex User', 'type': 'direct'});
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage, skipOffstage: false), findsNothing);
    expect(find.text('Select a conversation'), findsOneWidget);
    expect(api.requestedRooms, ['room-a']);
  });

  testWidgets('search failure is visible instead of an unrelated dropdown',
      (tester) async {
    api.searchResponse = (_) async => throw StateError('internal-detail');
    await mount(tester, 390);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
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
    await tester.pump(const Duration(milliseconds: 100));
    expect(api.searchedQueries, ['old']);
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
    expect(find.text('No matches'), findsOneWidget);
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
    expect(api.searchedQueries, isEmpty);
  });

  testWidgets('clearing an in-flight search does not reopen stale results',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.searchResponse = (_) => pending.future;
    await mount(tester, 1440);
    await tester.enterText(find.byType(TextField).first, 'Codex');
    await tester.pump();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Load more'));
    await tester.pump();
    expect(api.searchedQueries, ['Codex']);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pump();
    pending.complete({'items': <dynamic>[]});
    await tester.pumpAndSettle();
    expect(find.text('No matches'), findsNothing);
  });

  test('saved search content is filtered locally without an implicit refresh',
      () async {
    api.searchResponse = (_) async => {
          'items': [
            {
              'type': 'room',
              'data': {'id': 'search-room', 'title': 'Codex space'}
            }
          ],
        };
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
      var loaded = bloc.stream
          .firstWhere((state) => state is SearchLoaded && !state.isRefreshing);
      bloc.add(const PerformSearch('Codex'));
      var state =
          await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
      expect(api.searchedQueries, isEmpty);
      expect(state.results, isEmpty);
      loaded = bloc.stream
          .firstWhere((state) => state is SearchLoaded && !state.isRefreshing);
      bloc.add(const PerformSearch('CODEX'));
      state = await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded;
      expect(api.searchedQueries, isEmpty);
      expect(state.results, isEmpty);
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
    await showAllRooms(tester);
    await tester.enterText(find.byType(TextField).first, 'engineering');
    await tester.tap(find.byKey(const ValueKey('room-room-a')));
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    await tester.tap(find.byTooltip('Back to messages'));
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.text('engineering'), findsOneWidget);
    expect(find.byType(MessagesPage, skipOffstage: false), findsNothing);
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pumpAndSettle();
    expect(find.text('Select a conversation'), findsOneWidget);
  });

  testWidgets(
      'mobile to desktop transition keeps one conversation and one load',
      (tester) async {
    await mount(tester, 390);
    await showAllRooms(tester);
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
    api = _CaptureApi();
    final output = Directory(Platform.environment['WEBEXLITE_CAPTURE_DIR']!);
    await tester.runAsync(() => output.create(recursive: true));
    Future<void> capture(String name, {bool chat = false}) async {
      await tester.pumpAndSettle();
      if (chat) {
        expect(find.text('Fixture message for room-a', findRichText: true),
            findsOneWidget);
        expect(find.text('Unable to identify your account'), findsNothing);
      }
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
      await capture('desktop-$label', chat: true);
      await tester.pumpWidget(const SizedBox.shrink());
      await mount(tester, 390, dark: dark);
      await capture('mobile-inbox-$label');
      await tester.tap(find.byKey(const ValueKey('room-room-a')));
      await capture('mobile-chat-$label', chat: true);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: Platform.environment['WEBEXLITE_CAPTURE_DIR'] == null);
}
