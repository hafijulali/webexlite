import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

import 'support/notification_test_fakes.dart' as notification;

class _FavoritesApi extends Fake implements WebexApis {
  static final room = Room(
    id: 'favorite-room',
    title: 'Engineering conversation with a long title',
    type: 'group',
    creatorId: 'person',
    created: '2026-11-29T00:00:00Z',
  );

  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();

  @override
  Future<Map<String, dynamic>> getMe() async => {'id': notification.meId};

  @override
  Future<Map<String, dynamic>> getMessages(
          {int max = 10,
          String roomId = '',
          String? before,
          String? after}) async =>
      {'items': <dynamic>[]};

  @override
  Future<Map<String, dynamic>> getRooms({
    String? teamId,
    String? type,
    String? sortBy,
    int? max,
    String? search,
  }) async =>
      {
        'items': [room.toJson()]
      };
}

class _FavoriteWriteBox extends Fake implements Box<dynamic> {
  _FavoriteWriteBox(this.inner,
      {this.failWrite = false, this.failFlush = false});
  final Box<dynamic> inner;
  final bool failWrite;
  final bool failFlush;
  int flushes = 0;
  Completer<void>? flushGate;
  bool flushCompleted = false;
  @override
  bool get isOpen => inner.isOpen;
  @override
  Iterable<dynamic> get values => inner.values;
  @override
  Iterable<dynamic> get keys => inner.keys;
  @override
  bool containsKey(dynamic key) => inner.containsKey(key);
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      inner.get(key, defaultValue: defaultValue);
  @override
  Stream<BoxEvent> watch({dynamic key}) => inner.watch(key: key);
  @override
  Future<void> put(dynamic key, dynamic value) => failWrite
      ? Future.error(StateError('synthetic-private-storage-detail'))
      : inner.put(key, value);
  @override
  Future<void> delete(dynamic key) => failWrite
      ? Future.error(StateError('synthetic-private-storage-detail'))
      : inner.delete(key);
  @override
  Future<void> flush() async {
    flushes++;
    if (failFlush) throw StateError('synthetic-private-flush-detail');
    await flushGate?.future;
    await inner.flush();
    flushCompleted = true;
  }
}

class _FavoritesCaptureBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get disableShadows => false;
}

void main() {
  final captureDirectory =
      Platform.environment['WEBEXLITE_FAVORITES_CAPTURE_DIR'];
  if (captureDirectory != null) _FavoritesCaptureBinding();
  late Directory directory;
  late _FavoritesApi api;
  late RoomsBloc bloc;
  late int generation;
  const captureKey = ValueKey('favorites-capture');

  setUpAll(() async {
    final font = Platform.environment['WEBEXLITE_CAPTURE_FONT'];
    final icons = Platform.environment['WEBEXLITE_CAPTURE_ICONS'];
    for (final (family, path) in [('Roboto', font), ('MaterialIcons', icons)]) {
      if (path == null) continue;
      await (FontLoader(family)
            ..addFont(Future.value(
                ByteData.sublistView(await File(path).readAsBytes()))))
          .load();
    }
  });

  Future<void> captureConfirmation(WidgetTester tester, String name) async {
    if (captureDirectory == null) return;
    final boundary =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(captureKey));
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await File('$captureDirectory/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
      image.dispose();
    });
  }

  setUp(() async {
    await app.chatNotificationPreferences.drain;
    app.maxItems = 20;
    directory = await Directory.systemTemp.createTemp('webex-room-favorites-');
    Hive.init(directory.path);
    app.favoritesDatabase = await Hive.openBox<dynamic>('favorites');
    app.settingsDatabase = await Hive.openBox<dynamic>('settings');
    app.blockDatabase = await Hive.openBox<dynamic>('blocked');
    generation = app.currentAccountGeneration;
    api = _FavoritesApi();
    bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await bloc.stream
        .firstWhere((state) => state is RoomsLoaded || state is RoomsError);
    expect(bloc.state, isA<RoomsLoaded>(),
        reason:
            bloc.state is RoomsError ? (bloc.state as RoomsError).error : null);
  });

  tearDown(() async {
    app.messageNotifications.endSession();
    await app.chatNotificationPreferences.drain;
    await bloc.close();
    await Hive.close();
    app.favoritesDatabase = null;
    app.settingsDatabase = null;
    app.blockDatabase = null;
    app.currentAccountGeneration = generation;
    await directory.delete(recursive: true);
  });

  Future<void> openAllRooms(WidgetTester tester) async {
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: BlocProvider<RoomsBloc>.value(
        value: bloc,
        child: const MaterialApp(home: Scaffold(body: RoomsPage())),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.longPress(find.byKey(const ValueKey('room-favorite-room')));
    await tester.pumpAndSettle();
  }

  Future<void> finishFavoriteAction(
      WidgetTester tester, bool Function() completed) async {
    // Hive completes outside FakeAsync; alternate real IO turns with UI pumps.
    // A bounded wait also lets failures dispose safely instead of leaking writes.
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.pump();
      if (completed()) return;
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    expect(completed(), isTrue, reason: 'Favorite action did not complete');
  }

  Future<void> mountConversation(WidgetTester tester, ValueNotifier<Room> room,
      {GlobalKey<NavigatorState>? navigator}) async {
    tester.view.physicalSize = const Size(390, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: BlocProvider<MessagesBloc>(
        create: (_) => MessagesBloc(webexApis: api),
        child: MaterialApp(
          navigatorKey: navigator,
          theme: AppTheme.light,
          debugShowCheckedModeBanner: false,
          builder: (_, child) => RepaintBoundary(key: captureKey, child: child),
          home: ValueListenableBuilder<Room>(
            valueListenable: room,
            builder: (context, selected, child) => MessagesPage(
                room: Room(
                    id: selected.id,
                    title: 'Stored room title',
                    type: selected.type,
                    creatorId: selected.creatorId,
                    created: selected.created),
                roomId: selected.id,
                roomTitle: selected.title,
                roomType: selected.type),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> openConversationOptions(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Conversation options'));
    await tester.pumpAndSettle();
  }

  for (final type in ['direct', 'group']) {
    testWidgets('conversation $type favorite persists and updates Favorites',
        (tester) async {
      final room = Room(
          id: '$type-room',
          title: type == 'group' ? 'Juniper Studio' : '$type chat',
          type: type,
          creatorId: 'synthetic',
          created: '2026-01-01T00:00:00Z');
      final selected = ValueNotifier(room);
      final navigator = GlobalKey<NavigatorState>();
      addTearDown(selected.dispose);
      await mountConversation(tester, selected, navigator: navigator);

      Future<void> toggle(String label) async {
        await openConversationOptions(tester);
        expect(find.text('Unread messages'), findsOneWidget);
        expect(find.text('Refresh'), findsOneWidget);
        await tester.runAsync(() async {
          await tester.tap(find.text(label));
          await app.favoritesDatabase!.flush();
        });
        await tester.pumpAndSettle();
        expect(find.byType(MessagesPage), findsOneWidget);
      }

      Future<void> reopen() => tester.runAsync(() async {
            await app.favoritesDatabase!.close();
            app.favoritesDatabase = await Hive.openBox<dynamic>('favorites');
          });

      Future<void> openFavorites() async {
        navigator.currentState!.push(MaterialPageRoute<void>(
            builder: (_) => BlocProvider<RoomsBloc>.value(
                  value: bloc,
                  child: const Scaffold(body: RoomsPage(favoritesOnly: true)),
                )));
        await tester.pumpAndSettle();
      }

      await toggle('Add to Favorites');
      final confirmation = find.text('Added ${room.title} to favorites');
      await finishFavoriteAction(
          tester, () => confirmation.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(confirmation, findsOneWidget);
      final bar = tester.widget<SnackBar>(find.byType(SnackBar));
      expect(bar.behavior, SnackBarBehavior.floating);
      expect(bar.showCloseIcon, isTrue);
      expect(bar.action, isNull);
      expect(
          tester.getBottomLeft(confirmation).dy,
          lessThan(tester
              .getTopLeft(find.byKey(const ValueKey('message-draft')))
              .dy));
      if (type == 'group') {
        await captureConfirmation(tester, 'favorite-added-conversation');
      }
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      await reopen();
      expect(app.favoritesDatabase!.get(room.id), containsPair('type', type));
      await openFavorites();
      expect(find.byKey(ValueKey('room-${room.id}')), findsOneWidget);
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      await toggle('Remove from Favorites');
      expect(find.byType(SnackBar), findsNothing);
      await reopen();
      expect(app.favoritesDatabase!.containsKey(room.id), isFalse);
      await openFavorites();
      expect(find.text('No favorites yet'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'open conversation menu observes external state and fences room switches',
      (tester) async {
    final room = _FavoritesApi.room;
    final selected = ValueNotifier(room);
    addTearDown(selected.dispose);
    await mountConversation(tester, selected);
    await openConversationOptions(tester);
    expect(find.text('Add to Favorites'), findsOneWidget);
    await tester
        .runAsync(() => app.favoritesDatabase!.put(room.id, room.toJson()));
    await tester.pumpAndSettle();
    expect(find.text('Remove from Favorites'), findsOneWidget);

    selected.value = Room(
        id: 'next-room',
        title: 'Another room',
        type: 'group',
        creatorId: '',
        created: '');
    await tester.pumpAndSettle();
    expect(find.text('Remove from Favorites'), findsNothing);
    expect(find.text('Refresh'), findsNothing);
    expect(app.favoritesDatabase!.keys, [room.id]);
    await openConversationOptions(tester);
    expect(find.text('Add to Favorites'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('conversation favorite ignores a stale account menu',
      (tester) async {
    final original = app.favoritesDatabase!;
    final selected = ValueNotifier(_FavoritesApi.room);
    addTearDown(selected.dispose);
    await mountConversation(tester, selected);
    await openConversationOptions(tester);
    final next = (await tester
        .runAsync(() => Hive.openBox<dynamic>('other-favorites')))!;
    app.currentAccountGeneration++;
    app.favoritesDatabase = next;
    await tester.tap(find.text('Add to Favorites'));
    await tester.pumpAndSettle();
    expect(original.keys, isEmpty);
    expect(next.keys, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('failed conversation favorite write leaves its label accurate',
      (tester) async {
    final original = app.favoritesDatabase!;
    app.favoritesDatabase = _FavoriteWriteBox(original, failWrite: true);
    final current = ValueNotifier(_FavoritesApi.room);
    addTearDown(current.dispose);
    await mountConversation(tester, current);
    await openConversationOptions(tester);
    await tester.tap(find.text('Add to Favorites'));
    await tester.pumpAndSettle();
    expect(find.text('Could not save favorite. Please try again.'),
        findsOneWidget);
    await openConversationOptions(tester);
    expect(find.text('Add to Favorites'), findsOneWidget);
    expect(original.keys, isEmpty);
    expect(find.textContaining('synthetic-private'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'favorite action reports unavailable storage instead of silently succeeding',
      (tester) async {
    app.favoritesDatabase = null;
    await openAllRooms(tester);
    await tester.tap(find.text('Add to Favorites'));
    await tester.pumpAndSettle();
    expect(find.text('Could not save favorite. Please try again.'),
        findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('stale Rooms favorite menu cannot write the next account store',
      (tester) async {
    await openAllRooms(tester);
    final next =
        await tester.runAsync(() => Hive.openBox<dynamic>('next-favorites'));
    app.currentAccountGeneration++;
    app.favoritesDatabase = next;
    await tester.runAsync(() async {
      await tester.tap(find.text('Add to Favorites'));
      await next!.flush();
    });
    await tester.pumpAndSettle();
    expect(next!.values, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('favorite action cannot write during database restore',
      (tester) async {
    await openAllRooms(tester);
    app.databaseRestoreInProgress.value = true;
    addTearDown(() => app.databaseRestoreInProgress.value = false);
    await tester.runAsync(() => tester.tap(find.text('Add to Favorites')));
    await tester.pumpAndSettle();
    expect(app.favoritesDatabase!.values, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final failWrite in [true, false]) {
    testWidgets(
        'favorite add handles ${failWrite ? 'write' : 'flush'} failure visibly',
        (tester) async {
      final captured = _FavoriteWriteBox(app.favoritesDatabase!,
          failWrite: failWrite, failFlush: !failWrite);
      app.favoritesDatabase = captured;
      await openAllRooms(tester);
      await tester.runAsync(() => tester.tap(find.text('Add to Favorites')));
      await finishFavoriteAction(
          tester,
          () => find
              .text('Could not save favorite. Please try again.')
              .evaluate()
              .isNotEmpty);
      await tester.pumpAndSettle();
      expect(find.text('Could not save favorite. Please try again.'),
          findsOneWidget);
      expect(find.textContaining('synthetic-private'), findsNothing);
      expect(find.textContaining(' to favorites'), findsNothing);
      expect(tester.takeException(), isNull);
      if (!failWrite) expect(captured.flushes, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final change in ['room', 'account', 'remount']) {
    testWidgets('pending add suppresses confirmation after $change changes',
        (tester) async {
      final original = app.favoritesDatabase!;
      final gate = Completer<void>();
      final captured = _FavoriteWriteBox(original)..flushGate = gate;
      app.favoritesDatabase = captured;
      final room = _FavoritesApi.room;
      final selected = ValueNotifier(room);
      addTearDown(selected.dispose);
      await mountConversation(tester, selected);
      await openConversationOptions(tester);
      await tester.runAsync(() => tester.tap(find.text('Add to Favorites')));
      await finishFavoriteAction(tester, () => captured.flushes == 1);
      expect(find.byType(SnackBar), findsNothing);
      if (change == 'room') {
        selected.value = Room(
            id: 'another-room',
            title: 'Another room',
            type: 'group',
            creatorId: 'synthetic',
            created: '2026-01-01T00:00:00Z');
        await tester.pumpAndSettle();
        selected.value = room;
        await tester.pumpAndSettle();
      } else if (change == 'account') {
        app.currentAccountGeneration++;
      } else {
        await tester.pumpWidget(const SizedBox.shrink());
        await mountConversation(tester, selected);
      }
      gate.complete();
      await finishFavoriteAction(tester, () => captured.flushCompleted);
      await tester.pumpAndSettle();
      expect(original.containsKey(room.id), isTrue);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final secondaryClick in [false, true]) {
    testWidgets(
        'room padding opens menu with ${secondaryClick ? 'right click' : 'long press'}',
        (tester) async {
      var opened = 0;
      tester.view.physicalSize = const Size(390, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: MaterialApp(
            theme: AppTheme.light,
            debugShowCheckedModeBanner: false,
            builder: (_, child) =>
                RepaintBoundary(key: captureKey, child: child),
            home: Scaffold(
              appBar: AppBar(title: const Text('Messages')),
              body: RoomsPage(onRoomSelected: (_) => opened++),
              bottomNavigationBar: NavigationBar(destinations: const [
                NavigationDestination(
                    icon: Icon(Icons.chat_bubble_rounded), label: 'Messages'),
                NavigationDestination(
                    icon: Icon(Icons.call_outlined), label: 'Calls'),
                NavigationDestination(
                    icon: Icon(Icons.calendar_month_outlined),
                    label: 'Meetings'),
                NavigationDestination(
                    icon: Icon(Icons.groups_outlined), label: 'Teams'),
                NavigationDestination(
                    icon: Icon(Icons.smart_toy_outlined), label: 'AI'),
              ]),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final row =
          tester.getRect(find.byKey(const ValueKey('room-favorite-room')));
      // Blank row padding must be interactive, not only the text/avatar.
      final position = Offset(row.right - 4, row.top + 4);
      if (secondaryClick) {
        final gesture = await tester.startGesture(position,
            kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
        await gesture.up();
        await tester.pumpAndSettle();
      } else {
        await tester.longPressAt(position);
        await tester.pumpAndSettle();
      }
      expect(find.text('Add to Favorites'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Add to Favorites'));
        await app.favoritesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(app.favoritesDatabase!.containsKey('favorite-room'), isTrue);
      final confirmation =
          find.text('Added ${_FavoritesApi.room.title} to favorites');
      await finishFavoriteAction(
          tester, () => confirmation.evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(confirmation, findsOneWidget);
      final bar = tester.widget<SnackBar>(find.byType(SnackBar));
      expect(bar.margin, const EdgeInsets.all(20));
      expect(tester.getBottomLeft(confirmation).dy,
          lessThan(tester.getTopLeft(find.byType(NavigationBar)).dy));
      if (!secondaryClick) {
        await captureConfirmation(tester, 'favorite-added-chat-list');
      }
      expect(bar.showCloseIcon, isTrue);
      expect(opened, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final dark in [false, true]) {
    testWidgets(
        'chat rows have no star and favorites work through the menu, dark=$dark',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var opened = 0;

      Future<void> mount({bool favoritesOnly = false}) async {
        await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api,
          child: BlocProvider<RoomsBloc>.value(
            value: bloc,
            child: MaterialApp(
              theme: dark ? AppTheme.dark : AppTheme.light,
              home: Scaffold(
                body: RoomsPage(
                  favoritesOnly: favoritesOnly,
                  onRoomSelected: (_) => opened++,
                ),
              ),
            ),
          ),
        ));
        await tester.pumpAndSettle();
      }

      await mount();
      expect(
          find.byKey(const ValueKey('favorite-favorite-room')), findsNothing);
      expect(find.byIcon(Icons.star_rounded), findsNothing);
      expect(find.byIcon(Icons.star_border_rounded), findsNothing);
      await tester.longPress(find.byKey(const ValueKey('room-favorite-room')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Add to Favorites'));
        await app.favoritesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(opened, 0);
      expect(app.favoritesDatabase!.get('favorite-room'),
          containsPair('title', _FavoritesApi.room.title));
      expect(
          find.byKey(const ValueKey('favorite-favorite-room')), findsNothing);
      expect(tester.takeException(), isNull);

      // The context menu also removes a room from the Favorites view.
      await mount(favoritesOnly: true);
      await tester.longPress(find.byKey(const ValueKey('room-favorite-room')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Remove from Favorites'));
        await app.favoritesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(opened, 0);
      expect(app.favoritesDatabase!.containsKey('favorite-room'), isFalse);
      expect(find.text('No favorites yet'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await mount();
      expect(
          find.byKey(const ValueKey('favorite-favorite-room')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
