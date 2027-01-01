import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/notification_platform_native.dart';
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';
import 'message_notifications_test.dart' as fixture;

class LoadedRooms extends RoomsBloc {
  LoadedRooms(WebexApis api) : super(webexApis: api) {
    emit(RoomsLoaded(rooms: [
      Room(
          id: fixture.roomId,
          title: 'Manual space',
          type: 'group',
          creatorId: '',
          created: '')
    ], hasMore: false));
  }
}

class SettingsBox extends Fake implements Box<dynamic> {
  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream<BoxEvent>.empty();

  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => defaultValue;
}

void main() {
  late fixture.NotificationApi api;
  late fixture.FakeNotificationPlatform platform;
  late MessageNotifications notifications;
  setUp(() {
    app.currentPageIndex = 0;
    api = fixture.NotificationApi();
    platform = fixture.FakeNotificationPlatform();
  });
  tearDown(() {
    notifications.endSession();
    notifications.dispose();
  });
  Future<void> mount(WidgetTester tester, double width,
      {bool queued = false}) async {
    if (!queued) {
      notifications = MessageNotifications(platform: platform)..bind(api);
    }
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: MultiBlocProvider(
            providers: [
              BlocProvider<RoomsBloc>(create: (_) => LoadedRooms(api)),
              BlocProvider<SearchBloc>(
                  create: (_) => SearchBloc(webexApis: api)),
              BlocProvider<CallsBloc>(create: (_) => CallsBloc(webexApis: api)),
            ],
            child: MaterialApp(
                home: HomePage(notifications: notifications),
                routes: {
                  Constants().settingsPageRoute: (_) => Scaffold(
                      appBar: AppBar(), body: const Text('Covering Settings')),
                }))));
    await tester.pumpAndSettle();
    // The inbox starts on Favorites. Use the All filter for this unstarred room.
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
  }

  Finder railSettings() => find.descendant(
      of: find.byType(NavigationRail), matching: find.byTooltip('Settings'));

  Future<void> click() async {
    await notifications.handleEvent(fixture.event());
    platform.shown.last.onClick!();
  }

  for (final width in [390.0, 1440.0]) {
    testWidgets(
        '$width click selects canonical room in existing shell and back preserves inbox',
        (tester) async {
      await mount(tester, width);
      await click();
      await tester.pumpAndSettle();
      expect(find.byType(HomePage), findsOneWidget);
      expect(find.byType(MessagesPage), findsOneWidget);
      expect(tester.widget<MessagesPage>(find.byType(MessagesPage)).roomTitle,
          'Verified space');
      if (width < 700) {
        expect(find.byType(NavigationBar), findsNothing);
        await tester.tap(find.byTooltip('Back to messages'));
        await tester.pumpAndSettle();
        expect(find.text('Manual space'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets(
      'click closes covering settings and switches from Calls to Messages',
      (tester) async {
    await mount(tester, 1440);
    await tester.tap(find.text('Calls'));
    await tester.pumpAndSettle();
    await tester.tap(railSettings());
    await tester.pumpAndSettle();
    expect(find.text('Covering Settings'), findsOneWidget);
    await click();
    await tester.pumpAndSettle();
    expect(find.text('Covering Settings'), findsNothing);
    expect(find.byType(MessagesPage), findsOneWidget);
    expect(
        tester
            .widget<NavigationRail>(find.byType(NavigationRail))
            .selectedIndex,
        0);
  });
  testWidgets('queued click waits for shell mount', (tester) async {
    notifications = MessageNotifications(platform: platform)..bind(api);
    await click();
    await mount(tester, 1440, queued: true);
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsOneWidget);
    expect(notifications.pending, isNull);
  });
  testWidgets('early Linux cold tap opens the room once after account bind',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    const uid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
    const channel = MethodChannel('webexlite/desktop_message_alerts');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final now = DateTime.utc(2026, 12, 1);
    final envelope = {
      'tap': {
        'version': '1',
        'roomId': fixture.roomId,
        'accountUid': uid,
        'notificationEpoch': '2',
        'eventId': 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
      },
      'expiresAt': now.add(const Duration(minutes: 1)).millisecondsSinceEpoch,
    };
    messenger.setMockMethodCallHandler(channel, (call) async {
      return switch (call.method) {
        'capability' || 'permission' => true,
        'initialTap' => envelope,
        _ => null,
      };
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      channel.setMethodCallHandler(null);
    });
    try {
      notifications = MessageNotifications(
          platform: NativeNotificationPlatform(), clock: () => now);
      await notifications.initialize();
      await mount(tester, 1440, queued: true);
      expect(find.byType(MessagesPage), findsNothing);

      notifications.bind(api, accountUid: uid, notificationEpoch: 2);
      await tester.pumpAndSettle();
      expect(tester.widget<MessagesPage>(find.byType(MessagesPage)).roomTitle,
          'Verified space');
      expect(notifications.pending, isNull);

      await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall('tap', envelope)),
          (_) {});
      await tester.pumpAndSettle();
      expect(api.requestedRooms.where((room) => room == fixture.roomId),
          hasLength(1));
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
  testWidgets('manual room selection wins over slow notification lookup',
      (tester) async {
    await mount(tester, 1440);
    await notifications.handleEvent(fixture.event());
    final pending = Completer<Map<String, dynamic>>();
    api.roomResponse = (_) => pending.future;
    platform.shown.last.onClick!();
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('room-${fixture.roomId}')));
    await tester.pumpAndSettle();
    pending.complete({
      'id': fixture.roomId,
      'title': 'Late notification title',
      'type': 'group'
    });
    await tester.pumpAndSettle();
    expect(tester.widget<MessagesPage>(find.byType(MessagesPage)).roomTitle,
        'Manual space');
  });
  testWidgets('logout and inaccessible room cannot select a conversation',
      (tester) async {
    await mount(tester, 1440);
    await notifications.handleEvent(fixture.event());
    final oldClick = platform.shown.last.onClick!;
    notifications.endSession();
    oldClick();
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsNothing);
    notifications.bind(api);
    await notifications.handleEvent(fixture.event());
    api.inaccessible = true;
    platform.shown.last.onClick!();
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsNothing);
    expect(find.text('Could not open this conversation.'), findsOneWidget);
  });
  testWidgets('newest notification click wins a slow earlier lookup',
      (tester) async {
    await mount(tester, 1440);
    await notifications.handleEvent(fixture.event());
    final first = Completer<Map<String, dynamic>>();
    var requests = 0;
    api.roomResponse = (_) => requests++ == 0
        ? first.future
        : Future.value(
            {'id': fixture.roomId, 'title': 'Newest click', 'type': 'group'});
    platform.shown.last.onClick!();
    await tester.pump();
    platform.shown.last.onClick!();
    await tester.pumpAndSettle();
    first.complete(
        {'id': fixture.roomId, 'title': 'Stale click', 'type': 'group'});
    await tester.pumpAndSettle();
    expect(tester.widget<MessagesPage>(find.byType(MessagesPage)).roomTitle,
        'Newest click');
  });
  testWidgets(
      'only actually visible conversation suppresses, not Calls or Settings',
      (tester) async {
    await mount(tester, 1440);
    await click();
    await tester.pumpAndSettle();
    await notifications
        .handleEvent(fixture.event(id: '44444444-4444-4444-8444-444444444444'));
    expect(platform.shown, hasLength(1));
    await tester.tap(railSettings());
    await tester.pumpAndSettle();
    await notifications
        .handleEvent(fixture.event(id: '55555555-5555-4555-8555-555555555555'));
    expect(platform.shown, hasLength(2));
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Calls'));
    await tester.pumpAndSettle();
    await notifications
        .handleEvent(fixture.event(id: '66666666-6666-4666-8666-666666666666'));
    expect(platform.shown, hasLength(3));
  });
  testWidgets(
      'mobile Back makes retained offstage chat eligible for notifications',
      (tester) async {
    await mount(tester, 390);
    await click();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Back to messages'));
    await tester.pumpAndSettle();
    await notifications
        .handleEvent(fixture.event(id: '44444444-4444-4444-8444-444444444444'));
    expect(platform.shown, hasLength(2));
  });
  testWidgets(
      'Settings actions request permission explicitly and report denial truthfully',
      (tester) async {
    app.settingsDatabase = SettingsBox();
    app.maxItems = 20;
    addTearDown(() => app.settingsDatabase = null);
    notifications = MessageNotifications(platform: platform)..bind(api);
    platform.permission = NotificationPermission.denied;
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
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dev.fluttercommunity.plus/package_info'),
            null));
    await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: MaterialApp(home: SettingsPage(notifications: notifications))));
    await tester.pumpAndSettle();
    expect(platform.permissionRequests, 0);
    expect(find.text('Enable notifications'), findsNothing);
    await tester.scrollUntilVisible(find.text('Notifications'), 250,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Notifications'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Enable notifications'), 400,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Enable notifications'));
    await tester.pumpAndSettle();
    expect(platform.permissionRequests, 1);
    expect(
        find.text(
            'Notifications are blocked. Allow them in browser or system settings.'),
        findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Send Test Notification'), 200,
        scrollable: find.byType(Scrollable).first);
    expect(
        find.text('Show a local notification on this device.'), findsOneWidget);
    await tester.tap(find.text('Send Test Notification'));
    await tester.pumpAndSettle();
    expect(platform.shown, isEmpty);
    expect(find.textContaining('Notification submitted'), findsNothing);
  });
}
