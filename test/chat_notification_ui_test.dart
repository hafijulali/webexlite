import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';
import 'package:webexlite/core/services/important_updates_interval.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';
import 'package:webexlite/screens/settings_page/settings_choice_tile.dart';

import 'message_notifications_test.dart' as navigation_fixture;
import 'support/notification_test_fakes.dart' as fixture;

class _SettingsBox extends Fake implements Box<dynamic> {
  final reads = <dynamic>[];

  @override
  bool get isOpen => true;

  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream<BoxEvent>.empty();

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads.add(key);
    return const {'MessageOverlay', 'Subtitle'}.contains(key)
        ? true
        : defaultValue;
  }
}

class _IntervalStore extends Fake implements Box<dynamic> {
  final changes = StreamController<BoxEvent>.broadcast();
  final saved = <dynamic, dynamic>{};

  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      saved[key] ?? defaultValue;
  @override
  Stream<BoxEvent> watch({dynamic key}) => changes.stream;
  @override
  Future<void> put(dynamic key, dynamic value) async {
    saved[key] = value;
    changes.add(BoxEvent(key, value, false));
  }
}

class _OfflineRoomsApi extends fixture.NotificationApi {
  @override
  Future<Map<String, dynamic>> getRooms({
    int max = 10,
    String sortBy = 'lastactivity',
    String? search,
    String? teamId,
    String? type,
  }) async =>
      throw StateError('Offline fixture');
}

class _LoadedRooms extends RoomsBloc {
  _LoadedRooms(WebexApis api, {String type = 'group'}) : super(webexApis: api) {
    emit(RoomsLoaded(rooms: [
      Room(
          id: fixture.roomId,
          title: 'Room for alerts',
          type: type,
          creatorId: fixture.meId,
          created: '')
    ], hasMore: false));
  }
}

void main() {
  setUp(() {
    app.maxItems = 20;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dev.fluttercommunity.plus/package_info'),
            (_) async => {
                  'appName': 'WebexLite',
                  'packageName': 'webexlite',
                  'version': '1.0',
                  'buildNumber': '1',
                  'buildSignature': ''
                });
  });
  tearDown(() {
    app.settingsDatabase = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dev.fluttercommunity.plus/package_info'),
            null);
  });

  ChatNotificationPreferences preferences({bool failWrite = false}) {
    final storage = <String, Object>{};
    final result = ChatNotificationPreferences(
        read: (key) => storage[key],
        write: (key, value) async {
          if (failWrite) throw StateError('write failed');
          storage[key] = value;
        });
    addTearDown(result.dispose);
    return result;
  }

  Future<void> mountSettings(
      WidgetTester tester, ChatNotificationPreferences prefs) async {
    app.settingsDatabase = _SettingsBox();
    await tester.pumpWidget(MaterialApp(
        home: SettingsPage(
            notificationPreferences: prefs, accountId: fixture.meId)));
    await tester.pumpAndSettle();
  }

  Future<void> openNotifications(WidgetTester tester) async {
    final entry = find.text('Notifications');
    await tester.scrollUntilVisible(entry, 150);
    await tester.tap(entry);
    await tester.pumpAndSettle();
  }

  for (final width in [390.0, 1129.0]) {
    testWidgets('Important Updates Interval at ${width.toInt()}px',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 900);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final previous = app.accountPreferencesDatabase;
      final store = _IntervalStore();
      app.accountPreferencesDatabase = store;
      addTearDown(() async {
        app.accountPreferencesDatabase = previous;
        await store.changes.close();
      });
      await mountSettings(tester, preferences());
      final label = find.text('Important Updates Interval');
      await tester.scrollUntilVisible(label, 80);
      await tester.pumpAndSettle();
      final tile =
          find.ancestor(of: label, matching: find.byType(SettingsChoiceTile));
      await Scrollable.ensureVisible(tester.element(tile), alignment: 0.6);
      await tester.pumpAndSettle();
      final cache = find.text('Cache refresh interval');
      expect(cache, findsOneWidget);
      expect(tester.getTopLeft(label).dy,
          greaterThan(tester.getTopLeft(cache).dy));
      expect(find.text('Get regular updates from your favorite chats.'),
          findsOneWidget);
      final dropdown =
          find.descendant(of: tile, matching: find.byType(DropdownButton<int>));
      final control = tester.widget<DropdownButton<int>>(dropdown);
      expect(control.value, 300);
      expect(control.items!.map((item) => (item.child as Text).data),
          importantUpdatesIntervals.values);
      await tester.tap(find.descendant(
          of: tile, matching: find.byIcon(Icons.arrow_drop_down)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('30 seconds').hitTestable().last);
      await tester.pumpAndSettle();
      expect(store.saved, {importantUpdatesIntervalKey: 30});
      expect(find.text('30 seconds'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
      'Settings omits obsolete Message Overlay without reading its preference',
      (tester) async {
    final prefs = preferences();
    await mountSettings(tester, prefs);

    expect(find.text('Use Message Overlay'), findsNothing);
    expect(find.text('Use overlay for sending messages instead of a new page'),
        findsNothing);
    expect(find.text('Notifications'), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-notifications-global')), findsNothing);
    expect(find.text('App theme'), findsOneWidget);
    expect((app.settingsDatabase! as _SettingsBox).reads,
        isNot(contains('MessageOverlay')));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings omits obsolete subtitle preference without reading it',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await mountSettings(tester, preferences());

    expect(find.text('Show subtitle in list items'), findsNothing);
    expect(find.byIcon(Icons.subtitles_outlined), findsNothing);
    expect(find.text('App theme'), findsOneWidget);
    expect(find.text('Notifications'), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-notifications-global')), findsNothing);
    expect((app.settingsDatabase! as _SettingsBox).reads,
        isNot(contains('Subtitle')));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Settings debug logs switch appears once under Troubleshooting before View Logs',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 2400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await mountSettings(tester, preferences());

    final heading = find.text('Troubleshooting');
    final title = find.text('Enable app debug logs');
    final debugSwitch =
        find.ancestor(of: title, matching: find.byType(SwitchListTile));
    final viewLogs = find.ancestor(
        of: find.text('View Logs'), matching: find.byType(ListTile));
    expect(heading, findsOneWidget);
    expect(title, findsOneWidget);
    expect(debugSwitch, findsOneWidget);
    expect(viewLogs, findsOneWidget);
    expect(
        find.descendant(
            of: debugSwitch,
            matching: find.text('Warning, may contain sensitive data')),
        findsOneWidget);
    expect(tester.widget<SwitchListTile>(debugSwitch).onChanged, isNotNull);
    expect(tester.getBottomLeft(heading).dy,
        lessThan(tester.getTopLeft(debugSwitch).dy));
    expect(
        tester.getTopLeft(viewLogs).dy, tester.getBottomLeft(debugSwitch).dy);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Settings global Enabled Disabled dropdown persists account default',
      (tester) async {
    final prefs = preferences();
    await mountSettings(tester, prefs);
    await openNotifications(tester);
    final dropdown = find.byKey(const ValueKey('chat-notifications-global'));
    expect(dropdown, findsOneWidget);
    await tester.ensureVisible(dropdown);
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    expect(find.text('Enabled'), findsWidgets);
    await tester.tap(find.text('Disabled').last);
    await tester.pumpAndSettle();
    expect(prefs.globalEnabled(fixture.meId), isFalse);
    expect(prefs.globalEnabled(fixture.otherId), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Settings persistence error is visible and does not change default',
      (tester) async {
    final prefs = preferences(failWrite: true);
    await mountSettings(tester, prefs);
    await openNotifications(tester);
    final dropdown = find.byKey(const ValueKey('chat-notifications-global'));
    expect(dropdown, findsOneWidget);
    await tester.ensureVisible(dropdown);
    await tester.tap(dropdown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disabled').last);
    await tester.pumpAndSettle();
    expect(prefs.globalEnabled(fixture.meId), isTrue);
    expect(
        find.text('Could not save notification preferences.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  Future<void> mountRooms(
      WidgetTester tester, ChatNotificationPreferences prefs,
      {String type = 'group'}) async {
    app.settingsDatabase = null;
    final api =
        type == 'direct' ? _OfflineRoomsApi() : fixture.NotificationApi();
    api.roomList = {
      'items': [
        {
          'id': fixture.roomId,
          'title': 'Room for alerts',
          'type': type,
          'creatorId': fixture.meId,
          'created': ''
        },
      ],
    };
    final bloc = _LoadedRooms(api, type: type);
    addTearDown(bloc.close);
    await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: BlocProvider<RoomsBloc>.value(
            value: bloc,
            child: MaterialApp(
                home: Scaffold(
                    body: RoomsPage(
                        notificationPreferences: prefs,
                        accountId: fixture.meId,
                        onRoomSelected: (_) {}))))));
    await tester.pumpAndSettle();
  }

  for (final type in ['direct', 'group']) {
    testWidgets('Block confirms $type and unblock restores the Chats row',
        (tester) async {
      final blocks = await Hive.openBox<dynamic>('blocks', bytes: Uint8List(0));
      app.blockDatabase = blocks;
      addTearDown(() async {
        app.blockDatabase = null;
        await blocks.close();
      });

      await mountRooms(tester, preferences(), type: type);
      final row = find.byKey(ValueKey('room-${fixture.roomId}'));
      Future<void> openConfirmation() async {
        if (type == 'direct') {
          await tester.longPress(row);
        } else {
          await tester.tap(row,
              kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
        }
        await tester.pumpAndSettle();
        await tester.tap(find.text('Block'));
        await tester.pumpAndSettle();
        expect(
          find.text(
              type == 'direct' ? 'Block this chat?' : 'Block this space?'),
          findsOneWidget,
        );
      }

      await openConfirmation();
      expect(blocks.containsKey(fixture.roomId), isFalse);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(row, findsOneWidget);

      await openConfirmation();
      await tester.tap(find.text('Block'));
      await tester.pumpAndSettle();
      expect(blocks.containsKey(fixture.roomId), isTrue);
      expect(row, findsNothing);

      // Restore the entry as Settings → Blocked List does.
      await blocks.delete(fixture.roomId);
      await tester.pumpAndSettle();
      expect(row, findsOneWidget);

      await openConfirmation();
      final generation = app.currentAccountGeneration;
      app.currentAccountGeneration++;
      try {
        await tester.tap(find.text('Block'));
        await tester.pumpAndSettle();
        expect(blocks.containsKey(fixture.roomId), isFalse);
      } finally {
        app.currentAccountGeneration = generation;
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
      'an already blocked room cannot show its direct conversation route',
      (tester) async {
    final blocks = await Hive.openBox<dynamic>('blocks', bytes: Uint8List(0));
    await blocks.put(fixture.roomId, '');
    app.blockDatabase = blocks;
    addTearDown(() async {
      app.blockDatabase = null;
      await blocks.close();
    });
    final api = navigation_fixture.NotificationApi();
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: BlocProvider<MessagesBloc>(
        create: (_) => MessagesBloc(webexApis: api),
        child: MaterialApp(
          home: MessagesPage(
            roomId: fixture.roomId,
            roomTitle: 'Direct-navigation fixture',
            roomType: 'direct',
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Direct-navigation fixture'), findsNothing);
    expect(find.byKey(const ValueKey('message-draft')), findsNothing);

    await blocks.delete(fixture.roomId);
    await tester.pumpAndSettle();
    expect(find.text('Direct-navigation fixture'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final global in [true, false]) {
    for (final override in [null, !global]) {
      testWidgets(
          'room menu toggles opposite effective state global=$global override=$override',
          (tester) async {
        final prefs = preferences();
        await prefs.setGlobalEnabled(fixture.meId, global);
        if (override != null) {
          await prefs.setRoomEnabled(fixture.meId, fixture.roomId, override);
        }
        await mountRooms(tester, prefs);
        final effective = override ?? global;
        final action =
            effective ? 'Disable Notifications' : 'Enable Notifications';
        await tester.longPress(find.byKey(ValueKey('room-${fixture.roomId}')));
        await tester.pumpAndSettle();
        expect(find.text('Add to Favorites'), findsOneWidget);
        expect(find.text('Block'), findsOneWidget);
        expect(find.text(action), findsOneWidget);
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
        expect(prefs.roomOverride(fixture.meId, fixture.roomId), !effective);
        expect(prefs.globalEnabled(fixture.meId), global);
        await tester.longPress(find.byKey(ValueKey('room-${fixture.roomId}')));
        await tester.pumpAndSettle();
        expect(
            find.text(
                effective ? 'Enable Notifications' : 'Disable Notifications'),
            findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }

  testWidgets(
      'room preference write error is surfaced without changing effective state',
      (tester) async {
    final prefs = preferences(failWrite: true);
    await mountRooms(tester, prefs);
    await tester.longPress(find.byKey(ValueKey('room-${fixture.roomId}')));
    await tester.pumpAndSettle();
    expect(find.text('Disable Notifications'), findsOneWidget);
    await tester.tap(find.text('Disable Notifications'));
    await tester.pumpAndSettle();
    expect(prefs.effectiveEnabled(fixture.meId, fixture.roomId), isTrue);
    expect(
        find.text('Could not save notification preferences.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
