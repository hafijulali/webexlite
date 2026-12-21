import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/favorites_page/favorites_page.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

import 'support/notification_test_fakes.dart' as notification;

class _FavoritesApi extends Fake implements WebexApis {
  _FavoritesApi({this.personId, this.pendingIdentity});
  final String? personId;
  final Completer<Map<String, dynamic>>? pendingIdentity;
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
  Future<Map<String, dynamic>> getMe() =>
      pendingIdentity?.future ??
      Future.value({'id': personId ?? notification.meId});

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
    await inner.flush();
  }
}

void main() {
  late Directory directory;
  late _FavoritesApi api;
  late RoomsBloc bloc;
  late int generation;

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
    tester.view.physicalSize = const Size(450, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: BlocProvider<MessagesBloc>(
        create: (_) => MessagesBloc(webexApis: api),
        child: MaterialApp(
          navigatorKey: navigator,
          home: ValueListenableBuilder<Room>(
            valueListenable: room,
            builder: (context, selected, child) => MessagesPage(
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
          title: '$type chat',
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

      await toggle('Add to Favorites');
      await reopen();
      expect(app.favoritesDatabase!.get(room.id), containsPair('type', type));
      navigator.currentState!
          .push(MaterialPageRoute<void>(builder: (_) => const FavoritesPage()));
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('favorite-room-${room.id}')), findsOneWidget);
      navigator.currentState!.pop();
      await tester.pumpAndSettle();
      await toggle('Remove from Favorites');
      await reopen();
      expect(app.favoritesDatabase!.containsKey(room.id), isFalse);
      navigator.currentState!
          .push(MaterialPageRoute<void>(builder: (_) => const FavoritesPage()));
      await tester.pumpAndSettle();
      expect(find.text('No Favorites'), findsOneWidget);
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
      expect(tester.takeException(), isNull);
      if (!failWrite) expect(captured.flushes, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  Future<void> bindNotifications(WidgetTester tester, WebexApis api) async {
    // Account rebinding can clear notifications over the native platform channel.
    await tester.runAsync(() async => app.messageNotifications.bind(api));
  }

  Future<ValueNotifier<WebexApis>> openFavoritesRoute(WidgetTester tester,
      {WebexApis? selectedApi, bool narrow = false}) async {
    if (narrow) {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }
    await tester.runAsync(() => app.favoritesDatabase!
        .put(_FavoritesApi.room.id, _FavoritesApi.room.toJson()));
    final selected = ValueNotifier<WebexApis>(selectedApi ?? api);
    addTearDown(selected.dispose);
    await bindNotifications(tester, selected.value);
    await tester.pumpWidget(ValueListenableBuilder<WebexApis>(
        valueListenable: selected,
        builder: (_, current, child) => Provider<WebexApis?>.value(
            value: current,
            child: Provider<WebexApis>.value(value: current, child: child)),
        child: MaterialApp(
            routes: {
              Constants().favoritesPageRoute: (_) => const FavoritesPage(),
            },
            home: Builder(
                builder: (context) => Scaffold(
                    body: TextButton(
                        onPressed: () => Navigator.pushNamed(
                            context, Constants().favoritesPageRoute),
                        child: const Text('Open saved favorites')))))));
    await tester.tap(find.text('Open saved favorites'));
    await tester.pumpAndSettle();
    expect(find.byType(FavoritesPage), findsOneWidget);
    // The real named route has no AppShell RoomsBloc ancestor.
    expect(find.text(_FavoritesApi.room.title), findsOneWidget);
    return selected;
  }

  Future<void> openSavedRoomMenu(WidgetTester tester,
      {bool rightClick = false}) async {
    final target = find.text(_FavoritesApi.room.title);
    if (rightClick) {
      final gesture = await tester.startGesture(tester.getCenter(target),
          kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
      await gesture.up();
    } else {
      await tester.longPress(target);
    }
    await tester.pumpAndSettle();
  }

  for (final action in ['Remove from Favorites', 'Block']) {
    testWidgets('Favorites $action reports failed favorite persistence safely',
        (tester) async {
      await openFavoritesRoute(tester);
      app.favoritesDatabase =
          _FavoriteWriteBox(app.favoritesDatabase!, failWrite: true);
      await openSavedRoomMenu(tester);
      final notice = action == 'Block'
          ? 'Chat blocked. Could not remove it from Favorites.'
          : 'Could not save favorite. Please try again.';
      await tester.runAsync(() => tester.tap(find.text(action)));
      await finishFavoriteAction(
          tester, () => find.text(notice).evaluate().isNotEmpty);
      await tester.pumpAndSettle();
      expect(
          find.text(action == 'Block'
              ? 'Chat blocked. Could not remove it from Favorites.'
              : 'Could not save favorite. Please try again.'),
          findsOneWidget);
      expect(app.favoritesDatabase!.containsKey(_FavoritesApi.room.id), isTrue);
      expect(app.blockDatabase!.containsKey(_FavoritesApi.room.id),
          action == 'Block');
      expect(find.text(_FavoritesApi.room.title),
          action == 'Block' ? findsNothing : findsOneWidget);
      expect(find.textContaining('synthetic-private'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'Favorites Block reports favorite flush failure as partial success',
      (tester) async {
    await openFavoritesRoute(tester);
    final favorites =
        _FavoriteWriteBox(app.favoritesDatabase!, failFlush: true);
    app.favoritesDatabase = favorites;
    await openSavedRoomMenu(tester);
    await tester.runAsync(() => tester.tap(find.text('Block')));
    await finishFavoriteAction(
        tester,
        () => find
            .text('Chat blocked. Could not remove it from Favorites.')
            .evaluate()
            .isNotEmpty);
    await tester.pumpAndSettle();
    expect(favorites.flushes, 1);
    expect(app.blockDatabase!.containsKey(_FavoritesApi.room.id), isTrue);
    expect(find.text('Chat blocked. Could not remove it from Favorites.'),
        findsOneWidget);
    expect(find.text(_FavoritesApi.room.title), findsNothing);
    expect(find.textContaining('synthetic-private'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Favorites Block flush failure must not delete the favorite',
      (tester) async {
    await openFavoritesRoute(tester);
    final blocked = _FavoriteWriteBox(app.blockDatabase!, failFlush: true);
    app.blockDatabase = blocked;
    await openSavedRoomMenu(tester);
    await tester.runAsync(() => tester.tap(find.text('Block')));
    await finishFavoriteAction(
        tester,
        () => find
            .text('Could not save favorite. Please try again.')
            .evaluate()
            .isNotEmpty);
    await tester.pumpAndSettle();
    expect(blocked.flushes, 1);
    expect(app.favoritesDatabase!.containsKey(_FavoritesApi.room.id), isTrue);
    expect(find.text('Could not save favorite. Please try again.'),
        findsOneWidget);
    expect(find.textContaining('synthetic-private'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Favorites reload excludes retained blocked favorites',
      (tester) async {
    await openFavoritesRoute(tester);
    await tester.runAsync(() async {
      await app.blockDatabase!.put(_FavoritesApi.room.id, '');
      await app.blockDatabase!.flush();
    });
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: const MaterialApp(home: FavoritesPage()),
    ));
    await tester.pumpAndSettle();
    expect(app.favoritesDatabase!.containsKey(_FavoritesApi.room.id), isTrue);
    expect(find.text(_FavoritesApi.room.title), findsNothing);
    expect(find.text('No Favorites'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final rightClick in [false, true]) {
    for (final global in [true, false]) {
      testWidgets(
          'Favorites route ${rightClick ? 'right-click' : 'long-press'} notification toggle follows default=$global and persists inverse',
          (tester) async {
        await tester.runAsync(() => app.chatNotificationPreferences
            .setGlobalEnabled(notification.meId, global));
        await openFavoritesRoute(tester, narrow: true);
        await openSavedRoomMenu(tester, rightClick: rightClick);
        final action =
            global ? 'Disable Notifications' : 'Enable Notifications';
        expect(find.text(action), findsOneWidget);
        expect(find.text('Remove from Favorites'), findsOneWidget);
        expect(find.text('Block'), findsOneWidget);
        for (final icon in tester.widgetList<Icon>(find.descendant(
            of: find.byType(PopupMenuItem<void>),
            matching: find.byType(Icon)))) {
          expect(icon.size, 20);
        }
        expect(tester.widget<Icon>(find.byIcon(Icons.block)).color,
            Theme.of(tester.element(find.text('Block'))).colorScheme.error);
        await tester.runAsync(() async {
          await tester.tap(find.text(action));
          await app.chatNotificationPreferences.drain;
        });
        await tester.pumpAndSettle();
        expect(
            app.chatNotificationPreferences
                .roomOverride(notification.meId, _FavoritesApi.room.id),
            !global);
        expect(app.chatNotificationPreferences.globalEnabled(notification.meId),
            global);
        expect(
            app.chatNotificationPreferences
                .roomOverride(notification.otherId, _FavoritesApi.room.id),
            isNull);
        await openSavedRoomMenu(tester, rightClick: rightClick);
        expect(
            find.text(
                global ? 'Enable Notifications' : 'Disable Notifications'),
            findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets('Favorites route can add a saved chat to a custom section',
      (tester) async {
    app.accountPreferencesDatabase = app.settingsDatabase;
    addTearDown(() => app.accountPreferencesDatabase = null);
    final sections = ChatSections.capture();
    final id = await tester.runAsync(() => sections.create('Engineering'));
    await openFavoritesRoute(tester);
    await openSavedRoomMenu(tester);
    final action = find.text('Add to section');
    expect(action, findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(PopupMenuItem<void>),
            matching: find.byIcon(Icons.folder_outlined)),
        findsOneWidget);
    await tester.tap(action);
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Engineering')));
    await tester.pumpAndSettle();
    expect(
        sections.sections
            .singleWhere((section) => section.id == id)
            .rooms
            .map((room) => room.id),
        [_FavoritesApi.room.id]);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Favorites route has no decorative row star and opens saved chat',
      (tester) async {
    await openFavoritesRoute(tester);
    expect(find.byIcon(Icons.star), findsNothing);
    expect(find.byIcon(Icons.star_rounded), findsNothing);
    await tester.tap(find.text(_FavoritesApi.room.title));
    await tester.pumpAndSettle();
    final messages = tester.widget<MessagesPage>(find.byType(MessagesPage));
    expect(messages.roomId, _FavoritesApi.room.id);
    expect(messages.roomTitle, _FavoritesApi.room.title);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final action in ['Remove from Favorites', 'Block']) {
    testWidgets('Favorites route preserves $action', (tester) async {
      await openFavoritesRoute(tester);
      await openSavedRoomMenu(tester);
      await tester.runAsync(() async {
        await tester.tap(find.text(action));
        await app.blockDatabase!.flush();
        // Block first persists its flag, then removes the saved favorite.
        // Drain in that same order before checking the asynchronously reloaded UI.
        await app.favoritesDatabase!.flush();
      });
      await finishFavoriteAction(
          tester, () => find.text(_FavoritesApi.room.title).evaluate().isEmpty);
      await tester.pumpAndSettle();
      expect(
          app.favoritesDatabase!.containsKey(_FavoritesApi.room.id), isFalse);
      expect(app.blockDatabase!.containsKey(_FavoritesApi.room.id),
          action == 'Block');
      expect(find.text(_FavoritesApi.room.title), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Favorites ignores late identity from an earlier account',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    final selected = await openFavoritesRoute(tester,
        selectedApi: _FavoritesApi(pendingIdentity: pending));
    final next = _FavoritesApi(personId: notification.otherId);
    app.currentAccountGeneration++;
    await bindNotifications(tester, next);
    selected.value = next;
    await tester.pumpAndSettle();
    pending.complete({'id': notification.meId});
    await tester.pumpAndSettle();
    await openSavedRoomMenu(tester);
    expect(find.text('Disable Notifications'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('Disable Notifications'));
      await app.chatNotificationPreferences.drain;
    });
    expect(
        app.chatNotificationPreferences
            .roomOverride(notification.otherId, _FavoritesApi.room.id),
        isFalse);
    expect(
        app.chatNotificationPreferences
            .roomOverride(notification.meId, _FavoritesApi.room.id),
        isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final action in [
    'Disable Notifications',
    'Remove from Favorites',
    'Block'
  ]) {
    testWidgets('Favorites stale $action menu cannot mutate next account',
        (tester) async {
      final selected = await openFavoritesRoute(tester);
      await openSavedRoomMenu(tester);
      expect(find.text(action), findsOneWidget);
      final next = _FavoritesApi(personId: notification.otherId);
      app.currentAccountGeneration++;
      await bindNotifications(tester, next);
      selected.value = next;
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text(action));
        await app.chatNotificationPreferences.drain;
        await app.favoritesDatabase!.flush();
        await app.blockDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(app.favoritesDatabase!.containsKey(_FavoritesApi.room.id), isTrue);
      expect(app.blockDatabase!.containsKey(_FavoritesApi.room.id), isFalse);
      expect(
          app.chatNotificationPreferences
              .roomOverride(notification.meId, _FavoritesApi.room.id),
          isNull);
      expect(
          app.chatNotificationPreferences
              .roomOverride(notification.otherId, _FavoritesApi.room.id),
          isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final secondaryClick in [false, true]) {
    testWidgets(
        'room padding opens menu with ${secondaryClick ? 'right click' : 'long press'}',
        (tester) async {
      var opened = 0;
      await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: MaterialApp(
            home: Scaffold(body: RoomsPage(onRoomSelected: (_) => opened++)),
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
