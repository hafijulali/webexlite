import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';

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

class _LoadedRooms extends RoomsBloc {
  _LoadedRooms(WebexApis api) : super(webexApis: api) {
    emit(RoomsLoaded(rooms: [
      Room(
          id: fixture.roomId,
          title: 'Room for alerts',
          type: 'group',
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

  testWidgets(
      'Settings omits obsolete Message Overlay without reading its preference',
      (tester) async {
    final prefs = preferences();
    await mountSettings(tester, prefs);

    expect(find.text('Use Message Overlay'), findsNothing);
    expect(find.text('Use overlay for sending messages instead of a new page'),
        findsNothing);
    expect(find.byKey(const ValueKey('chat-notifications-global')),
        findsOneWidget);
    expect(find.text('App Theme'), findsOneWidget);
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
    expect(find.text('App Theme'), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-notifications-global')),
        findsOneWidget);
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
    expect(tester.getTopLeft(viewLogs).dy,
        tester.getBottomLeft(debugSwitch).dy + 16);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Settings global Enabled Disabled dropdown persists account default',
      (tester) async {
    final prefs = preferences();
    await mountSettings(tester, prefs);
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
      WidgetTester tester, ChatNotificationPreferences prefs) async {
    app.settingsDatabase = null;
    final api = fixture.NotificationApi();
    final bloc = _LoadedRooms(api);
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
