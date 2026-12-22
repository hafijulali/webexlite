import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/main.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';

import 'message_notifications_test.dart' as fixture;
import 'notification_navigation_test.dart' show LoadedRooms, SettingsBox;
import 'redesign_login_test.dart' show MemoryLoginGateway;

class _Preferences extends SettingsBox {
  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream.empty();
}

class _Owner extends Fake implements AccountContext {
  _Owner(this.api, this.epoch);
  @override
  final WebexApis api;
  @override
  final int epoch;
  @override
  final AccountBoxes storage = AccountBoxes({'preferences': _Preferences()});
  @override
  final AccountRecord account = AccountRecord(
      uid: '11111111-1111-4111-8111-111111111111',
      userId: 'synthetic-user',
      token: Token(
          accessToken: 'synthetic-test-token',
          refreshToken: '',
          expiresIn: DateTime.utc(2030)),
      authState: AccountAuthState.signedIn);
  @override
  String get uid => account.uid;
}

class _Accounts extends ChangeNotifier implements AccountCoordinator {
  _Accounts(WebexApis api) : owner = _Owner(api, 1);
  _Owner owner;
  @override
  AccountContext get currentContext => owner;
  @override
  List<AccountRecord> get accounts => const [];
  @override
  bool get pendingCredentialRecovery => false;
  @override
  String get activeUid => owner.uid;
  @override
  bool get busy => false;

  @override
  void startActiveConnection(WebexApis api) {}

  void replace(WebexApis api) {
    owner = _Owner(api, owner.epoch + 1);
    app.activeWebexApi.value = api;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late fixture.NotificationApi api;
  late MessageNotifications notifications;
  late _Accounts accounts;
  late LoginController login;
  late List<MethodCall> platformCalls;

  setUp(() {
    api = fixture.NotificationApi();
    notifications =
        MessageNotifications(platform: fixture.FakeNotificationPlatform())
          ..bind(api);
    accounts = _Accounts(api);
    login = LoginController(gateway: MemoryLoginGateway());
    app.accountCoordinator = accounts;
    app.activeWebexApi.value = api;
    app.settingsDatabase = _Preferences();
    app.restoreControlDatabase = null;
    app.databaseRestoreInProgress.value = false;
    app.currentPageIndex = 0;
    platformCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      platformCalls.add(call);
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dev.fluttercommunity.plus/package_info'),
            (_) async => {
                  'appName': 'WebexLite',
                  'packageName': 'webexlite',
                  'version': '1.0',
                  'buildNumber': '1',
                  'buildSignature': '',
                });
  });

  tearDown(() {
    notifications.endSession();
    notifications.dispose();
    login.dispose();
    accounts.dispose();
    app.accountCoordinator = null;
    app.activeWebexApi.value = null;
    app.settingsDatabase = null;
    app.databaseRestoreInProgress.value = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('dev.fluttercommunity.plus/package_info'), null);
  });

  Future<void> mount(WidgetTester tester, {double width = 800}) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    tester.view.physicalSize = Size(width, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
    await tester.pumpWidget(AppSessionRoot(
        initialWebexApis: api,
        oauthController: login,
        authenticatedBuilder: (_, ownerApi) => MultiBlocProvider(providers: [
              BlocProvider<RoomsBloc>(create: (_) => LoadedRooms(ownerApi)),
              BlocProvider<SearchBloc>(
                  create: (_) => SearchBloc(webexApis: ownerApi)),
              BlocProvider<CallsBloc>(
                  create: (_) => CallsBloc(webexApis: ownerApi)),
            ], child: HomePage(notifications: notifications))));
    await tester.pumpAndSettle();
  }

  Iterable<MethodCall> exits() =>
      platformCalls.where((call) => call.method == 'SystemNavigator.pop');

  bool frameworkHandlesBack() => platformCalls
      .lastWhere(
          (call) => call.method == 'SystemNavigator.setFrameworkHandlesBack')
      .arguments as bool;

  Future<void> openSettings(WidgetTester tester) async {
    Navigator.of(tester.element(find.byType(HomePage)))
        .pushNamed(Constants().settingsPageRoute);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
  }

  testWidgets('canonical account system Back pops Settings without app exit',
      (tester) async {
    await mount(tester);
    await openSettings(tester);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();

    expect(find.byType(SettingsPage), findsNothing);
    expect(find.byType(HomePage), findsOneWidget);
    expect(exits(), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('mobile conversation system Back restores inbox before root exit',
      (tester) async {
    await mount(tester, width: 390);
    await tester.tap(find.widgetWithText(ChoiceChip, 'All'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('room-${fixture.roomId}')));
    await tester.pumpAndSettle();
    expect(find.byType(MessagesPage), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    expect(frameworkHandlesBack(), isTrue);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();

    expect(find.byType(MessagesPage, skipOffstage: false), findsNothing);
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(frameworkHandlesBack(), isFalse);
    expect(exits(), isEmpty);
    expect(await tester.binding.handlePopRoute(), isFalse);
    await tester.pump();
    expect(exits(), hasLength(1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets(
      'account replacement discards old stack and Back targets new owner',
      (tester) async {
    await mount(tester);
    await openSettings(tester);
    final oldNavigator =
        Navigator.of(tester.element(find.byType(SettingsPage)));

    accounts.replace(fixture.NotificationApi());
    await tester.pumpAndSettle();
    expect(oldNavigator.mounted, isFalse);
    expect(find.byType(SettingsPage), findsNothing);
    await openSettings(tester);
    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);
    expect(exits(), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('restore barrier removes Back owner until account UI returns',
      (tester) async {
    await mount(tester);
    await openSettings(tester);
    final oldNavigator =
        Navigator.of(tester.element(find.byType(SettingsPage)));

    app.databaseRestoreInProgress.value = true;
    await tester.pump();
    expect(find.byType(Navigator), findsNothing);
    expect(oldNavigator.mounted, isFalse);
    app.databaseRestoreInProgress.value = false;
    await tester.pumpAndSettle();
    await openSettings(tester);

    expect(await tester.binding.handlePopRoute(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);
    expect(exits(), isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
