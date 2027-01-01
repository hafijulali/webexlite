import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/core/services/background_sync.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';

import 'local_unread_test.dart' show UnreadApi, unreadMessage, unreadRoom;

class _ChatApi extends UnreadApi {
  final events = StreamController<Map<String, dynamic>>.broadcast();
  final roomMessages = <String, List<Message>>{};
  final roomLoads = <String, int>{};
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => events.stream;
  @override
  Future<Map<String, dynamic>> getMessages(
      {int max = 10, String roomId = '', String? before, String? after}) async {
    roomLoads.update(roomId, (count) => count + 1, ifAbsent: () => 1);
    final messages = roomMessages[roomId];
    if (messages == null) {
      return super
          .getMessages(max: max, roomId: roomId, before: before, after: after);
    }
    return {'items': messages.map((message) => message.toJson()).toList()};
  }

  @override
  Future<Map<String, dynamic>> getRooms(
          {String? teamId,
          String? type,
          String? sortBy,
          int? max,
          String? search}) async =>
      {
        'items': [
          unreadRoom(3, title: 'Engineering space with a long title').toJson()
        ],
      };
}

void main() {
  late Directory directory;
  late _ChatApi api;
  late LocalUnread unread;
  late RoomsBloc rooms;
  setUpAll(() async {
    final font = Platform.environment['WEBEXLITE_CAPTURE_FONT'];
    if (font != null) {
      await (FontLoader('Roboto')
            ..addFont(Future.value(
                ByteData.sublistView(await File(font).readAsBytes()))))
          .load();
      final icons = File('${File(font).parent.path}/MaterialIcons-Regular.otf');
      if (await icons.exists()) {
        await (FontLoader('MaterialIcons')
              ..addFont(Future.value(
                  ByteData.sublistView(await icons.readAsBytes()))))
            .load();
      }
    }
  });
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('webex-unread-widget-');
    Hive.init(directory.path);
    app.currentAccountGeneration = 0;
    app.currentPageIndex = 0;
    app.settingsDatabase = await Hive.openBox<dynamic>('settings');
    app.favoritesDatabase = await Hive.openBox<dynamic>('favorites');
    await app.favoritesDatabase!.put('r',
        unreadRoom(3, title: 'Engineering space with a long title').toJson());
    api = _ChatApi();
    unread = LocalUnread(api: api);
    await unread.observeRooms([unreadRoom(1)]);
    api.messages = [unreadMessage(3), unreadMessage(2)];
    await unread.observeRooms([unreadRoom(3)]);
    rooms = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await rooms.stream.firstWhere((state) => state is RoomsLoaded);
  });
  tearDown(() async {
    await rooms.close();
    await api.events.close();
    unread.dispose();
    await Hive.close();
    app.settingsDatabase = null;
    app.favoritesDatabase = null;
    await directory.delete(recursive: true);
  });

  Future<void> mount(WidgetTester tester,
      {bool dark = false, bool favoritesOnly = false}) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider<LocalUnread>.value(
        value: unread,
        child: Provider<WebexApis?>.value(
            value: api,
            child: BlocProvider<RoomsBloc>.value(
                value: rooms,
                child: BackgroundSyncScope(
                    child: RepaintBoundary(
                        key: const ValueKey('unread-capture'),
                        child: MaterialApp(
                            debugShowCheckedModeBanner: false,
                            theme: AppTheme.light,
                            darkTheme: AppTheme.dark,
                            themeMode: dark ? ThemeMode.dark : ThemeMode.light,
                            home: Scaffold(
                                body: RoomsPage(
                                    favoritesOnly: favoritesOnly,
                                    onRoomSelected: (_) {})))))))));
    await tester.pumpAndSettle();
  }

  Future<void> conversation(WidgetTester tester,
      {bool active = true,
      GlobalKey<NavigatorState>? navigator,
      Message? initialMessage,
      ValueNotifier<bool>? activity}) async {
    await tester.pumpWidget(ChangeNotifierProvider<LocalUnread>.value(
        value: unread,
        child: Provider<WebexApis?>.value(
            value: api,
            child: BlocProvider<MessagesBloc>(
                create: (_) => MessagesBloc(webexApis: api),
                child: MaterialApp(
                    navigatorKey: navigator,
                    home: ValueListenableBuilder<bool>(
                        valueListenable: activity ?? ValueNotifier(active),
                        builder: (_, visible, __) => MessagesPage(
                            roomId: 'r',
                            roomTitle: 'Space',
                            roomType: 'group',
                            initialMessage: initialMessage,
                            isActive: visible)))))));
    await tester.pump();
  }

  testWidgets(
      'saved favorite outside REST page baselines then verifies only targeted live and reconnect activity',
      (tester) async {
    final favorite = Room(
        id: 'saved-room',
        title: 'Saved elsewhere',
        type: 'group',
        creatorId: 'me',
        created: '',
        lastActivity: unreadRoom(1).lastActivity);
    await tester.runAsync(
        () => app.favoritesDatabase!.put(favorite.id, favorite.toJson()));
    api.roomMessages[favorite.id] = [unreadMessage(1, room: favorite.id)];
    await mount(tester, favoritesOnly: true);
    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(find.text('Saved elsewhere'), findsOneWidget);
    expect(api.roomLoads[favorite.id], 1,
        reason:
            'A favorite absent from REST page one still needs a first baseline');
    expect(find.byKey(ValueKey('unread-${favorite.id}')), findsNothing);
    final loadedRoomRequests = api.roomLoads['r'];
    api.roomMessages[favorite.id] = [unreadMessage(2, room: favorite.id)];
    api.events.add({
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'target': {'id': 'unrelated-room'},
          'verb': 'post'
        }
      }
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(api.roomLoads[favorite.id], 1,
        reason: 'Unrelated messages must not fetch every favorite');
    api.events.add({
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'target': {'id': favorite.id},
          'verb': 'post'
        }
      }
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('unread-${favorite.id}')), findsOneWidget);
    expect(api.roomLoads[favorite.id], 2);
    unread.acknowledgeRendered(
        favorite.id, [unreadMessage(2, room: favorite.id)]);
    api.roomMessages[favorite.id] = [unreadMessage(3, room: favorite.id)];
    api.events.add({
      'data': {'eventType': 'mercury.registration_status'}
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('unread-${favorite.id}')), findsOneWidget);
    expect(api.roomLoads[favorite.id], 3);
    expect(api.roomLoads['r'], loadedRoomRequests! + 1,
        reason: 'Readiness verifies known rooms even with an unchanged hint');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> home(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ChangeNotifierProvider<LocalUnread>.value(
        value: unread,
        child: Provider<WebexApis?>.value(
            value: api,
            child: MultiBlocProvider(
                providers: [
                  BlocProvider<RoomsBloc>.value(value: rooms),
                  BlocProvider<SearchBloc>(
                      create: (_) => SearchBloc(webexApis: api)),
                  BlocProvider<CallsBloc>(
                      create: (_) => CallsBloc(webexApis: api)),
                  BlocProvider<MeetingsBloc>(
                      create: (_) => MeetingsBloc(webexApis: api)),
                ],
                child: BackgroundSyncScope(
                    child: MaterialApp(
                        theme: AppTheme.light, home: const HomePage()))))));
    await tester.pumpAndSettle();
  }

  for (final tab in ['Calls', 'Meetings']) {
    testWidgets('real HomePage hidden $tab tab cannot acknowledge a late load',
        (tester) async {
      final held = Completer<Map<String, dynamic>>();
      api.response = () => held.future;
      await home(tester, 850);
      await tester.tap(find.byKey(const ValueKey('room-r')));
      await tester.pump();
      await tester.tap(find.text(tab).last);
      await tester.pump();
      held.complete({
        'items': [unreadMessage(3).toJson(), unreadMessage(2).toJson()]
      });
      await tester.pumpAndSettle();
      expect(unread.hasUnread('r'), isTrue);
      await tester.tap(find.text('Messages').last);
      await tester.pumpAndSettle();
      expect(find.text('Message 2'), findsOneWidget);
      expect(find.text('Message 3'), findsOneWidget);
      expect(unread.hasUnread('r'), isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'real mobile back hides conversation before late load and retains dot',
      (tester) async {
    final held = Completer<Map<String, dynamic>>();
    api.response = () => held.future;
    await home(tester, 390);
    await tester.tap(find.byKey(const ValueKey('room-r')));
    await tester.pump();
    await tester.tap(find.byTooltip('Back to messages'));
    await tester.pump();
    held.complete({
      'items': [unreadMessage(3).toJson()]
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('unread-r')), findsOneWidget);
    expect(unread.hasUnread('r'), isTrue);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'loading retains dot; successful visible messages acknowledge only their time',
      (tester) async {
    final held = Completer<Map<String, dynamic>>();
    api.response = () => held.future;
    await conversation(tester);
    expect(unread.hasUnread('r'), isTrue);
    held.complete({
      'items': [unreadMessage(2).toJson()]
    });
    await tester.pumpAndSettle();
    expect(find.text('Message 2'), findsOneWidget);
    expect(unread.hasUnread('r'), isTrue,
        reason: 'A stale rendered message cannot clear newer incoming time 3');
    await tester.pumpWidget(const SizedBox.shrink());
    api.response = null;
    await conversation(tester);
    await tester.pumpAndSettle();
    expect(unread.hasUnread('r'), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> expectAccessibleReadAction(
      WidgetTester tester, Finder action) async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.pump();
      final data = tester.getSemantics(action).getSemanticsData();
      expect(data.tooltip, 'Mark as read');
      expect(data.hasAction(ui.SemanticsAction.tap), isTrue);
    } finally {
      semantics.dispose();
    }
  }

  for (final width in [390.0, 1200.0]) {
    testWidgets(
        'marking one unread sheet row read keeps others at width $width',
        (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      api.response = () async => throw StateError('offline');
      await conversation(tester);
      await tester.pumpAndSettle();
      if (width < 600) {
        await tester.tap(find.byTooltip('Conversation options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Unread messages'));
      } else {
        await tester.tap(find.byTooltip('Unread messages'));
      }
      await tester.pumpAndSettle();

      final firstRow = find.widgetWithText(ListTile, 'Message 2');
      final firstAction = find.descendant(
          of: firstRow, matching: find.byTooltip('Mark as read'));
      expect(firstAction, findsOneWidget);
      await expectAccessibleReadAction(tester, firstAction);
      await tester.tap(firstAction);
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsOneWidget);
      expect(firstRow, findsNothing);
      expect(find.widgetWithText(ListTile, 'Message 3'), findsOneWidget);
      expect(unread.unreadMessages('r').map((message) => message.id),
          [unreadMessage(3).id]);

      await tester.tap(find.descendant(
          of: find.widgetWithText(ListTile, 'Message 3'),
          matching: find.byTooltip('Mark as read')));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('No unread messages'), findsOneWidget);
      expect(unread.hasUnread('r'), isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
        'bulk unread overlay scrolls over the list and reads its snapshot at width $width',
        (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      final bottomInset = width < 600 ? 34.0 : 0.0;
      tester.view.padding = FakeViewPadding(bottom: bottomInset);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPadding);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.runAsync(() async {
        api.messages = [unreadMessage(1, room: 'elsewhere')];
        await unread.observeRooms([unreadRoom(1, id: 'elsewhere')]);
        api.messages = [unreadMessage(2, room: 'elsewhere')];
        await unread.observeRooms([unreadRoom(2, id: 'elsewhere')]);
        api.messages = [
          for (var minute = 18; minute >= 2; minute--) unreadMessage(minute),
        ];
        await unread.observeRooms([unreadRoom(18)]);
      });
      api.response = () async => throw StateError('offline');
      await conversation(tester);
      await tester.pumpAndSettle();
      if (width < 600) {
        await tester.tap(find.byTooltip('Conversation options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Unread messages'));
      } else {
        await tester.tap(find.byTooltip('Unread messages'));
      }
      await tester.pumpAndSettle();

      // Exercise scaling in the sheet independently of the existing popup menu.
      tester.platformDispatcher.textScaleFactorTestValue =
          width < 600 ? 2.0 : 1.0;
      await tester.pumpAndSettle();
      final sheet = find.byType(BottomSheet);
      final bulk = find.descendant(
          of: sheet,
          matching: find.widgetWithText(FilledButton, 'Mark as read'));
      final list = find.descendant(of: sheet, matching: find.byType(ListView));
      final scrollable =
          find.descendant(of: list, matching: find.byType(Scrollable));
      final position = tester.state<ScrollableState>(scrollable).position;
      final buttonRect = tester.getRect(bulk);
      final lastRow = find.widgetWithText(ListTile, 'Message 18');
      expect(lastRow, findsNothing);
      expect(buttonRect.center.dx, tester.getRect(sheet).center.dx);
      expect(buttonRect.bottom, closeTo(800 - bottomInset - 16, 1));
      expect(buttonRect.height, greaterThanOrEqualTo(48));
      expect(buttonRect.overlaps(tester.getRect(list)), isTrue);
      final semantics = tester.ensureSemantics();
      try {
        final action = find.bySemanticsLabel('Mark as read').hitTestable();
        expect(action, findsOneWidget);
        expect(
            tester
                .getSemantics(action)
                .getSemanticsData()
                .hasAction(ui.SemanticsAction.tap),
            isTrue);
      } finally {
        semantics.dispose();
      }

      await tester.drag(list, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getRect(bulk), buttonRect);
      expect(tester.getRect(lastRow).bottom, closeTo(buttonRect.top - 12, 1));
      final lastAction = find.descendant(
          of: lastRow, matching: find.byTooltip('Mark as read'));
      expect(lastAction.hitTestable(), findsOneWidget);

      // Verify new versions while this frame still shows the older snapshot.
      final edited = Message.fromJson({
        ...unreadMessage(3).toJson(),
        'updated': unreadMessage(19).created!.toIso8601String(),
        'text': 'Edited preview',
      });
      await tester.runAsync(() async {
        api.response = null;
        api.messages = [unreadMessage(20), edited];
        await unread.observeRooms([unreadRoom(20)]);
      });
      await tester.tap(bulk);
      await tester.pumpAndSettle();
      expect(unread.unreadMessages('r').map((message) => message.text),
          ['Edited preview', 'Message 20']);
      expect(unread.hasUnread('elsewhere'), isTrue);
      expect(lastRow, findsNothing);

      await tester.tap(bulk);
      await tester.pumpAndSettle();
      expect(find.text('No unread messages'), findsOneWidget);
      expect(bulk, findsNothing);
      expect(unread.hasUnread('r'), isFalse);
      expect(unread.hasUnread('elsewhere'), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('marking an unread inbox room read is scoped at width $width',
        (tester) async {
      await tester.runAsync(() async {
        api.roomMessages['other-room'] = [unreadMessage(1, room: 'other-room')];
        await unread.observeRooms([unreadRoom(1, id: 'other-room')]);
        api.roomMessages['other-room'] = [unreadMessage(4, room: 'other-room')];
        await unread.observeRooms([unreadRoom(4, id: 'other-room')]);
      });
      expect(unread.hasUnread('other-room'), isTrue);
      await home(tester, width);
      expect(find.byTooltip('Mark as read'), findsNothing);

      await tester.tap(find.widgetWithText(ChoiceChip, 'Unread'));
      await tester.pumpAndSettle();
      final readAction = find.byTooltip('Mark as read');
      expect(readAction, findsOneWidget);
      await expectAccessibleReadAction(tester, readAction);
      await tester.tap(readAction);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('room-r')), findsNothing);
      expect(find.text('No unread chats'), findsOneWidget);
      expect(find.byType(MessagesPage), findsNothing);
      expect(unread.hasUnread('r'), isFalse);
      expect(unread.hasUnread('other-room'), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('visible verified target acknowledges while history is offline',
      (tester) async {
    api.targeted = unreadMessage(3);
    api.response = () async => throw StateError('offline');
    await conversation(tester, initialMessage: api.targeted);
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('unread-target-${api.targeted!.id}')),
        findsOneWidget);
    expect(unread.unreadMessages('r').map((message) => message.id),
        isNot(contains(api.targeted!.id)));
    expect(unread.unreadMessages('r').map((message) => message.id),
        contains(unreadMessage(2).id));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed message load retains unread', (tester) async {
    api.response = () async => throw StateError('offline');
    await conversation(tester);
    await tester.pumpAndSettle();
    expect(find.text('Unable to load messages'), findsOneWidget);
    expect(unread.hasUnread('r'), isTrue);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('hidden conversation retains unread after successful load',
      (tester) async {
    final activity = ValueNotifier(false);
    addTearDown(activity.dispose);
    await conversation(tester, activity: activity);
    await tester.pumpAndSettle();
    expect(find.text('Message 3'), findsOneWidget);
    expect(unread.hasUnread('r'), isTrue);
    activity.value = true;
    await tester.pumpAndSettle();
    expect(unread.hasUnread('r'), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('resume refreshes the open conversation without Mercury events',
      (tester) async {
    await conversation(tester);
    await tester.pumpAndSettle();
    expect(find.text('Message 4'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    api.messages = [unreadMessage(4)];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Message 4'), findsOneWidget);
    expect(unread.hasUnread('r'), isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('background and covering route retain unread until visible again',
      (tester) async {
    final held = Completer<Map<String, dynamic>>();
    api.response = () => held.future;
    final navigator = GlobalKey<NavigatorState>();
    await conversation(tester, navigator: navigator);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    held.complete({
      'items': [unreadMessage(3).toJson(), unreadMessage(2).toJson()]
    });
    await tester.pumpAndSettle();
    expect(unread.hasUnread('r'), isTrue);
    unawaited(navigator.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Covering settings')))));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(unread.hasUnread('r'), isTrue);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('Message 2'), findsOneWidget);
    expect(find.text('Message 3'), findsOneWidget);
    expect(unread.hasUnread('r'), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'filtered search does not acknowledge unread even when made active',
      (tester) async {
    final activity = ValueNotifier(false);
    addTearDown(activity.dispose);
    await conversation(tester, activity: activity);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Search conversation'));
    await tester.pumpAndSettle();
    final field = find.widgetWithText(TextField, 'Search this conversation');
    await tester.enterText(field, 'Message 3');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    activity.value = true;
    await tester.pumpAndSettle();
    expect(find.text('Message 3'), findsWidgets);
    expect(unread.hasUnread('r'), isTrue);
    final loads = api.roomLoads['r'];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(api.roomLoads['r'], loads,
        reason: 'Resume preserves the active user search');
    expect(unread.hasUnread('r'), isTrue);
    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(unread.hasUnread('r'), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final dark in [false, true]) {
    for (final favorites in [false, true]) {
      testWidgets(
          'accessible trailing unread dot, dark=$dark favorites=$favorites',
          (tester) async {
        await mount(tester, dark: dark, favoritesOnly: favorites);
        final semantics = tester.ensureSemantics();
        expect(find.bySemanticsLabel('Unread messages'), findsOneWidget);
        final dot = find.byKey(const ValueKey('unread-r'));
        expect(dot, findsOneWidget);
        expect(tester.getSize(dot), const Size(8, 8));
        final room = find.byKey(const ValueKey('room-r'));
        expect(tester.getRect(dot).right, lessThan(tester.getRect(room).right));
        expect(find.byIcon(Icons.star_rounded), findsNothing);
        final container = tester.widget<Container>(dot);
        final context = tester.element(dot);
        expect((container.decoration! as BoxDecoration).color,
            Theme.of(context).colorScheme.primary);
        expect(tester.takeException(), isNull);
        unread.acknowledgeRendered('r', [unreadMessage(3)]);
        await tester.pump();
        expect(dot, findsOneWidget,
            reason: 'The separate unseen Message 2 remains unread');
        unread.acknowledgeRendered('r', [unreadMessage(2)]);
        await tester.pump();
        expect(dot, findsNothing);
        expect(find.bySemanticsLabel('Unread messages'), findsNothing);
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets('capture actual narrow unread light and dark inbox rows',
      (tester) async {
    final output =
        Directory(Platform.environment['WEBEXLITE_UNREAD_CAPTURE_DIR']!);
    await tester.runAsync(() => output.create(recursive: true));
    for (final dark in [false, true]) {
      await mount(tester, dark: dark);
      expect(find.byKey(const ValueKey('unread-r')), findsOneWidget);
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('unread-capture')));
      await tester.runAsync(() async {
        final rendered = await boundary.toImage(pixelRatio: 1);
        final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
        await File('${output.path}/unread-${dark ? 'dark' : 'light'}.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        rendered.dispose();
      });
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: Platform.environment['WEBEXLITE_UNREAD_CAPTURE_DIR'] == null);
}
