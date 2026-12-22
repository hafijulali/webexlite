@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'package:awesome_notifications/awesome_notifications_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/material.dart';
import 'package:webexlite/main.dart' as root;
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'redesign_login_test.dart' show MemoryLoginGateway;
import 'package:hive_ce/hive.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/history_snapshot_pages.dart';
import 'package:webexlite/core/services/person_cache.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/rooms_page/rooms_page.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_event.dart';
import 'package:webexlite/screens/search_page/bloc/search_state.dart';

class _ObservedPeopleBox extends Fake implements LazyBox<dynamic> {
  _ObservedPeopleBox(this.inner, this.reads);
  final LazyBox<dynamic> inner;
  final List<dynamic> reads;

  @override
  Iterable<dynamic> get keys => inner.keys;

  @override
  Future<dynamic> get(dynamic key, {dynamic defaultValue}) {
    reads.add(key);
    return inner.get(key, defaultValue: defaultValue);
  }
}

class _ObservedPeopleStorage extends HistoryStorage {
  _ObservedPeopleStorage(super.directory);
  final reads = <dynamic>[];

  @override
  Future<BoxBase<dynamic>> open(String name,
      {bool legacyMetadata = false}) async {
    final box = await super.open(name, legacyMetadata: legacyMetadata);
    return name.endsWith('_people') && box is LazyBox<dynamic>
        ? _ObservedPeopleBox(box, reads)
        : box;
  }
}

class _Api extends Fake implements WebexApis {
  _Api(this.token);
  @override
  Token? token;
  bool stopped = false;
  int connections = 0;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  @override
  Future<void> connectMercury() async {
    connections++;
  }

  @override
  Future<void> signOut() async {
    stopped = true;
  }

  @override
  void setToken(Token value) {
    token = value;
  }

  @override
  Future<Map<String, dynamic>> getRooms({
    int max = 10,
    String sortBy = 'lastactivity',
    String? search,
    String? teamId,
    String? type,
  }) async =>
      {
        'items': [
          {
            'id': 'synthetic-favorite',
            'title': 'Restart favorite',
            'type': 'group',
            'creatorId': 'synthetic-person',
            'created': '2026-11-29T00:00:00Z',
          }
        ]
      };
}

class _HoldingSession extends WebexServiceSession {
  _HoldingSession() : super(createApi: (token) => _Api(token));
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<WebexApis?> prepare(Token token) async {
    entered.complete();
    await release.future;
    return super.prepare(token);
  }
}

class _HoldingRetirementSettings extends Fake implements Box<dynamic> {
  _HoldingRetirementSettings(this.delegate);
  final Box<dynamic> delegate;
  final entered = Completer<void>();
  final release = Completer<void>();
  bool retired = false, held = false;
  @override
  bool get isOpen => delegate.isOpen;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      delegate.get(key, defaultValue: defaultValue);
  @override
  Future<void> put(dynamic key, dynamic value) => delegate.put(key, value);
  @override
  Future<void> delete(dynamic key) async {
    await delegate.delete(key);
    if (key == 'Token') retired = true;
  }

  @override
  Future<void> flush() async {
    if (retired && !held) {
      held = true;
      entered.complete();
      await release.future;
    }
    await delegate.flush();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late AccountStorage storage;
  final apis = <_Api>[];
  Token token(String value) => Token(
      accessToken: value,
      refreshToken: 'refresh-$value',
      expiresIn: DateTime.utc(2035));
  Future<VerifiedAccount> verify(Token value) async => VerifiedAccount(
      token: value,
      userId: value.accessToken,
      userEmail: '${value.accessToken}@example.invalid');
  Future<void> initialize() => app.initializeAccountServices(
      storage: storage,
      verifyCandidate: verify,
      sessionFactory: (record) => WebexServiceSession(createApi: (token) {
            final api = _Api(token);
            apis.add(api);
            return api;
          }));

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('account-runtime-');
    Hive.init(directory.path);
    app.settingsDatabase = await Hive.openBox<dynamic>('settings');
    app.accountsDatabase = await Hive.openBox<dynamic>('accounts');
    app.legacyDatabaseBoxes['settings'] = app.settingsDatabase!;
    storage = AccountStorage();
    apis.clear();
  });
  tearDown(() async {
    await app.accountCoordinator?.close();
    app.accountCoordinator = null;
    app.accountsDatabase = null;
    app.restoreControlDatabase = null;
    app.settingsDatabase = null;
    app.accountPreferencesDatabase = null;
    app.legacyDatabaseBoxes.clear();
    app.activeWebexApi.value = null;
    app.databaseRestoreInProgress.value = false;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('iOS account publication follows channel readiness, prefs and restore',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    AwesomeNotificationsPlatform.operatingSystem = 'ios';
    AwesomeNotificationsPlatform.resetInstance();
    const alerts = MethodChannel('webexlite/apple_message_alert_ui_v1');
    const notifications = MethodChannel('awesome_notifications');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final ready = Completer<bool>();
    final refreshed = Completer<Map>();
    final publications = <Object?>[];
    final pluginCalls = <String>[];
    messenger.setMockMethodCallHandler(alerts, (call) async {
      if (call.method == 'publish') {
        final lease = call.arguments;
        publications.add(lease);
        if (lease is Map && lease['access'] == 'renewed' && !refreshed.isCompleted) {
          refreshed.complete(lease);
        }
      }
      return null;
    });
    messenger.setMockMethodCallHandler(notifications, (call) async {
      pluginCalls.add(call.method);
      return switch (call.method) {
        'getLocalTimeZoneIdentifier' || 'getUtcTimeZoneIdentifier' => 'UTC',
        'getInitialAction' => null,
        'initialize' => ready.future,
        'requestNotifications' => <String>[],
        _ => true,
      };
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      AwesomeNotificationsPlatform.resetInstance();
      messenger.setMockMethodCallHandler(alerts, null);
      messenger.setMockMethodCallHandler(notifications, null);
    });

    await initialize();
    final coordinator = app.accountCoordinator!;
    await coordinator.addAccount(token('A'));
    await coordinator.addAccount(token('B'));
    expect(publications.whereType<Map>(), isEmpty);
    ready.complete(true);
    await app.messageNotifications.initialize();
    await Future<void>.delayed(Duration.zero);
    final active = coordinator.currentContext!.account;
    final published = publications.whereType<Map>().toList();
    expect(published, isNotEmpty);
    expect(published.every((lease) => lease['uid'] == active.uid), isTrue);
    expect(published.last['epoch'], active.notificationEpoch);
    expect(published.last['access'], 'B');
    expect(published.last.keys.toSet(),
        {'uid', 'epoch', 'person', 'access', 'expiry', 'enabled', 'rooms'});
    expect(pluginCalls, isNot(contains('requestNotifications')));
    final beforeEnable = publications.length;
    await app.messageNotifications.enable();
    await Future<void>.delayed(Duration.zero);
    expect(pluginCalls.where((call) => call == 'requestNotifications'),
        hasLength(1));
    expect(publications.length, greaterThan(beforeEnable));

    expect(await coordinator.repository.persistRefresh(
        active.uid, active.credentialRevision, token('renewed')), isTrue);
    final renewed = await refreshed.future.timeout(const Duration(seconds: 5));
    expect(renewed['uid'], active.uid);
    expect(renewed['epoch'], active.notificationEpoch);

    await app.chatNotificationPreferences.setGlobalEnabled(active.userId, false);
    await Future<void>.delayed(Duration.zero);
    expect(publications.last, isNull);
    await app.chatNotificationPreferences.setRoomEnabled(active.userId, 'room', true);
    await Future<void>.delayed(Duration.zero);
    expect((publications.last as Map)['rooms'], {'room': true});
    app.databaseRestoreInProgress.value = true;
    await Future<void>.delayed(Duration.zero);
    expect(publications.last, isNull);
    app.databaseRestoreInProgress.value = false;
    await Future<void>.delayed(Duration.zero);
    expect((publications.last as Map)['uid'], active.uid);
    app.activeWebexApi.value = null;
    await Future<void>.delayed(Duration.zero);
    expect(publications.last, isNull);
  });

  test("Android cold startup without a canonical account revokes old work", () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel("webexlite/message_alert_work");
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return true;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    await initialize();
    await Future<void>.delayed(Duration.zero);
    expect(app.accountCoordinator!.currentContext, isNull);
    expect(calls, contains("disable"));
  });

  test("Android cold startup suspends old work while account activation is unresolved", () async {
    final repository = AccountRepository(
        accountsBox: app.accountsDatabase!, settingsBox: app.settingsDatabase!);
    await repository.recover();
    final saved = await repository.upsertVerified(await verify(token("saved")));
    await repository.select(saved.uid);
    repository.dispose();
    final boxes = await storage.open(saved.uid);
    await boxes.preferences.put('chat_notification_preferences_v1', {
      saved.userId: {'enabled': false, 'rooms': <String, bool>{}},
    });

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel("webexlite/message_alert_work");
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == "activate" ? "test-scope" : true;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    final session = _HoldingSession();
    final startup = app.initializeAccountServices(
        storage: storage, verifyCandidate: verify, sessionFactory: (_) => session);
    await session.entered.future.timeout(const Duration(seconds: 5));
    addTearDown(() => TestWidgetsFlutterBinding.instance
        .handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final callsWhilePending = List<String>.of(calls);
    session.release.complete();
    await startup;
    expect(callsWhilePending, contains("pause"));
    expect(callsWhilePending, isNot(contains("activate")));
    expect(callsWhilePending, isNot(contains("schedule")));
    expect(calls, contains("disable"));
    expect(calls, isNot(contains("schedule")));

    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });

  test('Android account recovery failure revokes suspended alert work', () async {
    await app.settingsDatabase!.put(AccountRepository.stateKey, 'invalid');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const channel = MethodChannel('webexlite/message_alert_work');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return true;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(channel, null);
    });
    await expectLater(initialize(), throwsA(isA<StartupFailure>()));
    expect(calls, ['pause', 'disable']);
  });

  test('Android cold startup does not cancel the selected account alert job',
      () async {
    final repository = AccountRepository(
        accountsBox: app.accountsDatabase!, settingsBox: app.settingsDatabase!);
    await repository.recover();
    final saved = await repository.upsertVerified(await verify(token('saved')));
    await repository.select(saved.uid);
    repository.dispose();

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    FlutterSecureStorage.setMockInitialValues({});
    const alerts = MethodChannel('webexlite/message_alert_work');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final scheduled = Completer<void>();
    messenger.setMockMethodCallHandler(alerts, (call) async {
      calls.add(call);
      if (call.method == 'activate') return 'test-scope';
      if (call.method == 'schedule' && !scheduled.isCompleted) scheduled.complete();
      return true;
    });
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      messenger.setMockMethodCallHandler(alerts, null);
    });

    await initialize();
    await scheduled.future.timeout(const Duration(seconds: 5));
    expect(calls.map((call) => call.method), isNot(contains('disable')));
    expect(calls.first.method, 'pause');
    expect(calls.singleWhere((call) => call.method == 'prepareStartup').arguments,
        '${saved.uid}/${saved.notificationEpoch}');

    app.databaseRestoreInProgress.value = true;
    expect(calls.map((call) => call.method), contains('disable'));
    app.databaseRestoreInProgress.value = false;
    calls.clear();
    await app.accountCoordinator!.signOut(saved.uid);
    expect(calls.map((call) => call.method), contains('disable'));
  });

  test('switch publishes only its UID stores and leaves global settings intact',
      () async {
    await app.settingsDatabase!.put('theme', 'dark');
    await initialize();
    final coordinator = app.accountCoordinator!;
    await coordinator.addAccount(token('A'));
    final a = coordinator.currentContext!;
    await app.messagesDatabase!.put('private', 'A');
    await app.accountPreferencesDatabase!.put('unread', 3);
    await coordinator.addAccount(token('B'));
    expect(apis.first.stopped, isTrue);
    expect(app.activeWebexApi.value, same(apis.last));
    expect(app.messagesDatabase!.name,
        AccountStorage.namespace(coordinator.activeUid!, 'messages'));
    expect(app.messagesDatabase!.get('private'), isNull);
    expect(app.accountPreferencesDatabase!.get('unread'), isNull);
    expect(app.settingsDatabase!.get('theme'), 'dark');
    expect(app.settingsDatabase!.get('Token'), isNull);
    await coordinator.switchTo(a.uid);
    expect(app.messagesDatabase!.get('private'), 'A');
    expect(app.accountPreferencesDatabase!.get('unread'), 3);
    expect(app.currentUserEmail, 'A@example.invalid');
  });

  testWidgets(
      'UI favorite survives Hive close reopen and canonical account publication',
      (tester) async {
    await tester.runAsync(() async {
      await initialize();
      await app.accountCoordinator!.addAccount(token('A'));
    });
    final uid = app.accountCoordinator!.activeUid!;
    final originalFavorites = app.favoritesDatabase!;
    RoomsBloc? rooms;
    addTearDown(() async {
      await rooms?.close();
      await tester.pumpWidget(const SizedBox.shrink());
    });
    Future<void> mount({bool favoritesOnly = false}) async {
      final selectedApi = app.activeWebexApi.value!;
      await tester.runAsync(() async {
        rooms = RoomsBloc(webexApis: selectedApi);
        final loaded =
            rooms!.stream.firstWhere((state) => state is RoomsLoaded);
        rooms!.add(const LoadRooms());
        await loaded;
      });
      await tester.pumpWidget(Provider<WebexApis?>.value(
        value: selectedApi,
        child: BlocProvider<RoomsBloc>.value(
          value: rooms!,
          child: MaterialApp(
              home: Scaffold(
            body: RoomsPage(favoritesOnly: favoritesOnly),
          )),
        ),
      ));
      await tester.pumpAndSettle();
    }

    await mount();
    await tester
        .longPress(find.byKey(const ValueKey('room-synthetic-favorite')));
    await tester.pumpAndSettle();
    await tester.runAsync(() => tester.tap(find.text('Add to Favorites')));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await rooms!.close();
      rooms = null;
      await app.accountCoordinator!.close();
      app.accountCoordinator = null;
      await Hive.close();
      Hive.init(directory.path);
      app.settingsDatabase = await Hive.openBox<dynamic>('settings');
      app.accountsDatabase = await Hive.openBox<dynamic>('accounts');
      app.legacyDatabaseBoxes['settings'] = app.settingsDatabase!;
      storage = AccountStorage();
      await initialize();
    });
    expect(app.accountCoordinator!.activeUid, uid);
    expect(app.favoritesDatabase, isNot(same(originalFavorites)));
    expect(app.favoritesDatabase!.name,
        AccountStorage.namespace(uid, 'favorites'));
    expect(app.favoritesDatabase!.get('synthetic-favorite'),
        containsPair('title', 'Restart favorite'));
    await mount(favoritesOnly: true);
    expect(find.text('Restart favorite'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('retiring legacy Token event cannot disconnect the selected account',
      () async {
    await initialize();
    await app.accountCoordinator!.addAccount(token('A'));
    final api = app.activeWebexApi.value;
    await app.applyStoredToken(null);
    expect(app.activeWebexApi.value, same(api));
    expect(app.token!.accessToken, 'A');
    await app.signOutServices();
    expect(app.accountCoordinator!.currentContext, isNull);
    expect(app.accountCoordinator!.accounts.single.token, isNull);
    expect(app.activeWebexApi.value, isNull);
  });

  test('interrupted restore never recovers or activates partial catalog data',
      () async {
    app.restoreControlDatabase = await Hive.openBox<dynamic>('restore_control');
    await app.restoreControlDatabase!
        .put('pending', {'schemaVersion': 1, 'uids': <String>[]});
    await app.accountsDatabase!.put('partial-row', {'not': 'an account'});
    await initialize();
    expect(app.databaseRestoreNeedsRecovery, isTrue);
    expect(app.accountCoordinator!.accounts, isEmpty);
    expect(app.accountCoordinator!.currentContext, isNull);
    expect(app.activeWebexApi.value, isNull);
    expect(apis, isEmpty);
    expect(app.accountsDatabase!.get('partial-row'), {'not': 'an account'});
    expect(await app.applyStoredToken(token('unverified').toJson()), isNull);
    expect(app.activeWebexApi.value, isNull);
    await expectLater(app.signOutServices(), throwsStateError);
  });

  test(
      'legacy credential without cached identity stays bounded and cannot bypass coordinator',
      () async {
    final pending = token('unverified');
    await app.settingsDatabase!.put('Token', pending.toJson());
    await app.initializeAccountServices(
      storage: storage,
      verifyCandidate: (_) async => throw StateError('offline'),
      sessionFactory: (_) => throw StateError('Unverified session'),
    );
    expect(app.accountCoordinator!.legacyMode, isTrue);
    expect(app.accountCoordinator!.currentContext, isNull);
    var connections = 0;
    final legacyServices = WebexServiceSession(createApi: (value) {
      connections++;
      return _Api(value);
    });
    addTearDown(() => legacyServices.update(null));

    expect(
        await app.applyStoredToken(pending.toJson(), services: legacyServices),
        isNull);
    expect(connections, 0);
    expect(app.activeWebexApi.value, isNull);
    expect(app.settingsDatabase!.get('Token'), isNotNull);
  });

  testWidgets('restored root opens cached content before connecting',
      (tester) async {
    late _Api api;
    await tester.runAsync(() async {
      final messages = await Hive.openBox<dynamic>('messages');
      await messages.put('cached', 'restored conversation');
      app.legacyDatabaseBoxes['messages'] = messages;
      await app.settingsDatabase!.put('Token', token('saved').toJson());
      final services = WebexServiceSession(createApi: (token) => _Api(token));
      await initialize();
      api = await app.initServices(services: services) as _Api;
    });
    final login = LoginController(gateway: MemoryLoginGateway());
    var builds = 0;
    app.databaseRestoreInProgress.value = true;
    await tester.pumpWidget(root.AppSessionRoot(
        initialWebexApis: api,
        oauthController: login,
        authenticatedBuilder: (_, __) {
          builds++;
          expect(api.connections, 0);
          return Scaffold(body: Text(app.messagesDatabase!.get('cached')));
        }));
    expect(builds, 0);
    expect(api.connections, 0);
    app.databaseRestoreInProgress.value = false;
    await tester.pump();
    expect(find.text('restored conversation'), findsOneWidget);
    expect(builds, 1);
    expect(api.connections, 1);
    await tester.pumpWidget(const SizedBox());
    login.dispose();
  });

  for (final cachedPerson in [false, true]) {
    test(
        'cold restored legacy session mounts caches before network: $cachedPerson',
        () async {
      final messages = await Hive.openBox<dynamic>('messages');
      final currentuser = await Hive.openBox<dynamic>('currentuser');
      await messages.put('cached', 'original');
      if (cachedPerson) await currentuser.put('me', {'id': 'legacy-person'});
      app.legacyDatabaseBoxes
          .addAll({'messages': messages, 'currentuser': currentuser});
      await app.settingsDatabase!.put('legacyImportCompatibility', true);
      await app.settingsDatabase!.put('Token', token('saved').toJson());
      final services = WebexServiceSession(createApi: (token) => _Api(token));
      final api = await app.initServices(services: services) as _Api;
      expect(app.accountCoordinator!.accounts, isEmpty);
      expect(app.accountCoordinator!.currentContext, isNull);
      expect(app.messagesDatabase, same(messages));
      expect(app.messagesDatabase!.get('cached'), 'original');
      expect(app.accountPreferencesDatabase, same(app.settingsDatabase));
      expect(api.connections, 0);
      app.startRestoredLegacySession(api);
      expect(api.connections, 1);
      app.startRestoredLegacySession(api);
      expect(api.connections, 1);
      await app.accountCoordinator!.close();
      expect(api.stopped, isTrue);
      expect(app.accountPreferencesDatabase, isNull);
      app.accountCoordinator = null;
      final restarted = WebexServiceSession(createApi: (token) => _Api(token));
      final next = await app.initServices(services: restarted) as _Api;
      expect(next, isNot(same(api)));
      expect(next.connections, 0);
      expect(app.messagesDatabase!.get('cached'), 'original');
      expect(app.accountPreferencesDatabase, same(app.settingsDatabase));
      expect(app.accountCoordinator!.accounts, isEmpty);
    });
  }

  for (final replaceSelection in [false, true]) {
    test('legacy setup rejects concurrent ownership change: $replaceSelection',
        () async {
      final saved = token('saved').toJson();
      await app.settingsDatabase!.put('Token', saved);
      await initialize();
      final coordinator = app.accountCoordinator!;
      final services = _HoldingSession();
      final opening = app.resumeLegacyAccountServices(
          coordinator: coordinator,
          expectedCredential: saved,
          expectedState: coordinator.repository.state,
          services: services);
      final rejected = expectLater(opening, throwsStateError);
      await services.entered.future;
      await expectLater(
          coordinator.addAccount(token('OAuth')), throwsStateError);
      if (replaceSelection) {
        await coordinator.repository.replaceRecords(
            {},
            AccountState(
                selectionRevision:
                    coordinator.repository.state.selectionRevision + 1));
      } else {
        await app.settingsDatabase!.put('Token', token('replacement').toJson());
      }
      services.release.complete();
      await rejected;
      expect(app.activeWebexApi.value, isNull);
      expect(services.current, isNull);
      expect(coordinator.accounts, isEmpty);
    });
  }

  test('busy listener cannot replace credential before legacy setup', () async {
    final saved = token('saved').toJson();
    await app.settingsDatabase!.put('Token', saved);
    await initialize();
    final coordinator = app.accountCoordinator!;
    final replacement = token('replacement').toJson();
    Future<void>? changed;
    void replace() {
      if (coordinator.busy && changed == null) {
        changed = app.settingsDatabase!.put('Token', replacement);
      }
    }

    coordinator.addListener(replace);
    var created = 0;
    final services = WebexServiceSession(createApi: (token) {
      created++;
      return _Api(token);
    });
    try {
      await expectLater(
          app.resumeLegacyAccountServices(
              coordinator: coordinator,
              expectedCredential: saved,
              expectedState: coordinator.repository.state,
              services: services),
          throwsStateError);
      await changed;
      expect(created, 0);
      expect(app.settingsDatabase!.get('Token'), replacement);
    } finally {
      coordinator.removeListener(replace);
    }
  });

  test(
      'credential replacement before first open cannot release stale transport',
      () async {
    final saved = token('saved').toJson();
    await app.settingsDatabase!.put('Token', saved);
    await initialize();
    final services = WebexServiceSession(createApi: (token) => _Api(token));
    final api = await app.initServices(services: services) as _Api;
    await app.settingsDatabase!.put('Token', token('replacement').toJson());
    app.startRestoredLegacySession(api);
    expect(api.connections, 0);
  });

  test('superseded coordinator cleanup leaves newer runtime untouched',
      () async {
    final saved = token('saved').toJson();
    await app.settingsDatabase!.put('Token', saved);
    await initialize();
    final coordinator = app.accountCoordinator!;
    final services = _HoldingSession();
    final opening = app.resumeLegacyAccountServices(
        coordinator: coordinator,
        expectedCredential: saved,
        expectedState: coordinator.repository.state,
        services: services);
    final rejected = expectLater(opening, throwsStateError);
    await services.entered.future;
    final newerApi = _Api(token('new-owner'));
    app.accountCoordinator = null;
    app.activeWebexApi.value = newerApi;
    services.release.complete();
    try {
      await rejected;
      expect(app.activeWebexApi.value, same(newerApi));
      expect(services.current, isNull);
    } finally {
      app.accountCoordinator = coordinator;
    }
  });

  test('legacy cached person resumes without remote identity initialization',
      () async {
    final currentuser = await Hive.openBox<dynamic>('currentuser');
    await currentuser.put('me', {
      'id': 'saved-A',
      'emails': ['saved@example.invalid']
    });
    app.legacyDatabaseBoxes['currentuser'] = currentuser;
    await app.settingsDatabase!.put('Token', token('saved').toJson());
    await app.initializeAccountServices(
      storage: storage,
      verifyCandidate: (_) async => throw StateError('No saved preflight'),
      sessionFactory: (_) =>
          WebexServiceSession(createApi: (value) => _Api(value)),
    );
    expect(app.accountCoordinator!.currentContext!.account.userId, 'saved-A');
    expect(app.currentUserEmail, 'saved@example.invalid');
    expect(app.settingsDatabase!.get('Token'), isNull);
    expect(app.currentUserDatabase!.get('me'), isNull,
        reason: 'Unbound cached profile rows are not copied into the new UID');
  });

  test(
      'new OAuth recovers missing legacy identity without clearing unbound data',
      () async {
    final saved = token('old-legacy');
    await app.settingsDatabase!.put('Token', saved.toJson());
    await app.settingsDatabase!.put('unbound-draft', 'keep');
    await initialize();
    expect(app.accountCoordinator!.legacyMode, isTrue);
    final legacyServices =
        WebexServiceSession(createApi: (token) => _Api(token));
    final legacyApi = await app.initServices(services: legacyServices) as _Api;
    expect(legacyApi.connections, 0);
    app.startRestoredLegacySession(legacyApi);
    expect(legacyApi.connections, 1);
    await app.accountCoordinator!.addAccount(token('new-OAuth'));
    expect(legacyApi.stopped, isTrue);
    expect(app.activeWebexApi.value, same(apis.last));
    expect(app.accountCoordinator!.legacyMode, isFalse);
    expect(app.accountCoordinator!.currentContext!.account.userId, 'new-OAuth');
    expect(app.settingsDatabase!.get('Token'), isNull);
    expect(app.settingsDatabase!.get('unbound-draft'), 'keep');
  });

  test('canceled new OAuth preserves the exact pending legacy credential',
      () async {
    final saved = token('old-legacy');
    await app.settingsDatabase!.put('Token', saved.toJson());
    final result = Completer<VerifiedAccount>();
    final entered = Completer<void>();
    await app.initializeAccountServices(
        storage: storage,
        verifyCandidate: (value) {
          entered.complete();
          return result.future;
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    var authorized = true;
    final adding = app.accountCoordinator!
        .addAccount(token('new-OAuth'), canActivate: () => authorized);
    // Baseline may reject before the verifier, rather than hanging this test.
    final outcome =
        adding.then<Object?>((_) => null, onError: (Object error) => error);
    await Future.any([entered.future, outcome]);
    expect(entered.isCompleted, isTrue);
    authorized = false;
    result.complete(await verify(token('new-OAuth')));
    expect(await outcome, isStateError);
    expect(app.settingsDatabase!.get('Token'), saved.toJson());
    expect(app.accountCoordinator!.accounts, isEmpty);
  });

  test(
      'cancel during new session activation rolls back legacy credential and selection',
      () async {
    final saved = token('old-legacy');
    await app.settingsDatabase!.put('Token', saved.toJson());
    var authorized = true;
    await app.initializeAccountServices(
        storage: storage,
        verifyCandidate: verify,
        sessionFactory: (_) => WebexServiceSession(createApi: (value) {
              authorized = false;
              return _Api(value);
            }));
    await expectLater(
        app.accountCoordinator!
            .addAccount(token('new-OAuth'), canActivate: () => authorized),
        throwsStateError);
    expect(app.accountCoordinator!.currentContext, isNull);
    expect(app.accountCoordinator!.activeUid, isNull);
    expect(app.accountCoordinator!.legacyMode, isTrue);
    expect(app.settingsDatabase!.get('Token'), saved.toJson());
  });

  test('replacement legacy credential during new OAuth is never retired',
      () async {
    final saved = token('old-legacy');
    final newer = token('newer-owner');
    await app.settingsDatabase!.put('Token', saved.toJson());
    final result = Completer<VerifiedAccount>();
    final entered = Completer<void>();
    await app.initializeAccountServices(
        storage: storage,
        verifyCandidate: (_) {
          entered.complete();
          return result.future;
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    final adding = app.accountCoordinator!.addAccount(token('new-OAuth'));
    await entered.future;
    await app.settingsDatabase!.put('Token', newer.toJson());
    result.complete(await verify(token('new-OAuth')));
    await expectLater(adding, throwsStateError);
    expect(app.accountCoordinator!.accounts, isEmpty);
    expect(app.accountCoordinator!.currentContext, isNull);
    expect(app.settingsDatabase!.get('Token'), newer.toJson());
  });

  test('foreign selection during legacy retirement keeps its ownership',
      () async {
    final settings = _HoldingRetirementSettings(app.settingsDatabase!);
    app.settingsDatabase = settings;
    app.legacyDatabaseBoxes['settings'] = settings;
    await settings.put('Token', token('old-legacy').toJson());
    await initialize();
    final coordinator = app.accountCoordinator!;
    final foreign =
        await coordinator.repository.upsertVerified(await verify(token('B')));
    final resumed = Completer<void>();
    void checkResumed() {
      if (!coordinator.busy &&
          coordinator.currentContext?.uid == foreign.uid &&
          !resumed.isCompleted) {
        resumed.complete();
      }
    }

    coordinator.addListener(checkResumed);
    addTearDown(() => coordinator.removeListener(checkResumed));
    final adding = coordinator.addAccount(token('new-OAuth'));
    final outcome =
        adding.then<Object?>((_) => null, onError: (Object error) => error);
    await settings.entered.future;
    await coordinator.repository.select(foreign.uid);
    settings.release.complete();
    expect(await outcome, isStateError);
    await resumed.future;
    expect(coordinator.activeUid, foreign.uid);
    expect(settings.get('Token'), isNull,
        reason:
            'Rollback must not restore a raw credential over newer account ownership');
    expect(
        coordinator.repository.accounts.map((record) => record.userId), ['B']);
  });

  test(
      'display names read one summary and local search completes bounded batches',
      () async {
    final observed = _ObservedPeopleStorage(directory.path);
    storage = AccountStorage(historyStorage: observed);
    await initialize();
    final coordinator = app.accountCoordinator!;
    await coordinator.addAccount(token('A'));
    final peopleName =
        AccountStorage.namespace(coordinator.activeUid!, 'people');
    const email = 'visible@example.invalid';
    final person = await Hive.openBox<dynamic>(peopleName);
    await person.putAll({
      for (var i = 0; i < 25; i++)
        'p${i.toString().padLeft(2, '0')}': {
          'id': 'p$i',
          'displayName': i == 24 ? 'needle in final page' : 'other person',
        },
      PersonCache.displayKey(email): {
        'email': email,
        'id': 'p0',
        'displayName': 'visible label',
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
      }
    });
    await person.close();

    final api = coordinator.currentContext!.api;
    expect(Hive.isBoxOpen(peopleName), isFalse);
    expect((await PersonCache(api).readDisplayName(email))?.data['displayName'],
        'visible label');
    expect(observed.reads, [PersonCache.displayKey(email)]);
    observed.reads.clear();

    final bloc = SearchBloc(webexApis: api);
    addTearDown(bloc.close);
    Future<SearchLoaded> settled() async =>
        await bloc.stream.firstWhere((state) =>
            state is SearchLoaded &&
            !state.isRefreshing &&
            !state.isLoadingMore) as SearchLoaded;
    final completion = settled();
    bloc.add(const PerformSearch('needle'));
    final state = await completion;
    expect(observed.reads, hasLength(25));
    expect(state.results.single.data['id'], 'p24');
  });

  test('native room search reaches a direct chat past the first twelve rows',
      () async {
    final history = HistoryStorage(directory.path);
    storage = AccountStorage(historyStorage: history);
    await initialize();
    final coordinator = app.accountCoordinator!;
    await coordinator.addAccount(token('A'));
    expect(app.roomsDatabase, isNull);
    await app.roomsStore!.putAll({
      for (var i = 0; i < 13; i++)
        RoomInboxCache.fullRoomKey('r$i'): {
          'id': 'r$i',
          'title': i == 12 ? 'Maya Chen' : 'Other room',
          'type': i == 12 ? 'direct' : 'group',
        }
    });
    final bloc = SearchBloc(webexApis: coordinator.currentContext!.api);
    addTearDown(bloc.close);
    final result = bloc.stream
        .firstWhere((state) => state is SearchLoaded && !state.isRefreshing);
    bloc.add(const PerformSearch('maya'));
    final loaded =
        await result.timeout(const Duration(seconds: 5)) as SearchLoaded;
    expect(loaded.results.single.data['id'], 'r12');
    final context = coordinator.currentContext!;
    await context.storage.preferences.put('roomParticipants.v1', {
      'r12': {
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
        'people': [
          {'personId': context.account.userId, 'name': 'Self', 'email': ''},
          {
            'personId': 'maya',
            'name': 'Maya Chen',
            'email': 'maya@example.invalid'
          },
        ],
      }
    });
    final alias = bloc.stream
        .firstWhere((state) => state is SearchLoaded && !state.isRefreshing);
    bloc.add(const PerformSearch('maya@example.invalid'));
    final byAlias =
        await alias.timeout(const Duration(seconds: 5)) as SearchLoaded;
    expect(byAlias.results.single.data['id'], 'r12');
  });

  test('native recent search metadata avoids opening its legacy journal',
      () async {
    final history = HistoryStorage(directory.path, segmentRecords: true);
    storage = AccountStorage(historyStorage: history);
    await initialize();
    final coordinator = app.accountCoordinator!;
    await coordinator.addAccount(token('A'));
    final name = AccountStorage.namespace(coordinator.activeUid!, 'search');
    final raw = File('${directory.path}/$name.hive');
    final cache = history.scope(name, isCurrent: () => true);
    await cache.putAll({
      'search.v2:recent': ['new query'],
      'search.v2:legacy-recent': ['retained query'],
    });
    await HistorySnapshotPages(cache, 'search.v2:previous').write([
      {
        'type': 'room',
        'data': {'id': 'native-result', 'title': 'Needle segment'},
      },
    ], {
      'query': 'previous'
    }, isCurrent: () => true);
    await raw.writeAsBytes([255, 255, 255, 255]);
    final search = SearchBloc(webexApis: coordinator.currentContext!.api);
    addTearDown(search.close);
    final loaded = search.stream.firstWhere((state) => state is SearchLoaded);
    search.add(const LoadRecentSearches());
    expect(
        (await loaded.timeout(const Duration(seconds: 3)) as SearchLoaded)
            .recentSearches,
        ['retained query', 'new query']);
    expect(Hive.isBoxOpen(name), isFalse);
    final results = search.stream.firstWhere((state) =>
        state is SearchLoaded &&
        state.query == 'needle' &&
        !state.isRefreshing);
    search.add(const PerformSearch('needle'));
    expect(
        (await results.timeout(const Duration(seconds: 3)) as SearchLoaded)
            .results
            .map((row) => row.data['id']),
        contains('native-result'));
    final cleared = search.stream
        .firstWhere((state) => state is SearchLoaded && state.query.isEmpty);
    search.add(const ClearRecentSearches());
    expect(
        (await cleared.timeout(const Duration(seconds: 3)) as SearchLoaded)
            .recentSearches,
        isEmpty);
    expect(await cache.keys((_) => true), isEmpty);
    expect(Hive.isBoxOpen(name), isFalse);
    expect(await raw.readAsBytes(), [255, 255, 255, 255]);
  });

  test('people and search open on demand and stay inside their account',
      () async {
    storage = AccountStorage(historyStorage: HistoryStorage(directory.path));
    await initialize();
    final coordinator = app.accountCoordinator!;
    await coordinator.addAccount(token('A'));
    final uid = coordinator.activeUid!;
    final peopleName = AccountStorage.namespace(uid, 'people');
    final searchName = AccountStorage.namespace(uid, 'search');
    expect(Hive.isBoxOpen(peopleName), isFalse);
    expect(Hive.isBoxOpen(searchName), isFalse);

    final people = await Hive.openBox<dynamic>(peopleName);
    const email = 'stored@example.invalid';
    final person = {
      'id': 'old-person',
      'displayName': 'Stored person',
      'emails': [email],
    };
    await people.putAll({
      email: person,
      '_personCacheTimes.v1': {email: DateTime.now().millisecondsSinceEpoch},
    });
    await people.close();
    final searches = await Hive.openBox<dynamic>(searchName);
    await searches.put('stored', [
      {
        'type': 'room',
        'data': {'id': 'old-search-room', 'title': 'Stored room'},
      },
    ]);
    await searches.close();

    final api = coordinator.currentContext!.api;
    final cache = PersonCache(api);
    final search = SearchBloc(webexApis: api);
    addTearDown(search.close);
    expect(Hive.isBoxOpen(peopleName), isFalse);
    expect(Hive.isBoxOpen(searchName), isFalse);
    expect(await cache.load(email: email), person);
    expect(Hive.lazyBox<dynamic>(peopleName).lazy, isTrue);
    expect(Hive.isBoxOpen(searchName), isFalse);

    final loaded = search.stream.firstWhere((state) =>
        state is SearchLoaded &&
        state.query == 'Stored' &&
        !state.isRefreshing);
    search.add(const PerformSearch('Stored'));
    final state = await loaded as SearchLoaded;
    expect(state.results.map((result) => result.data['id']),
        unorderedEquals(['old-person', 'old-search-room']));
    expect(state.recentSearches, ['stored']);
    expect(Hive.lazyBox<dynamic>(searchName).lazy, isTrue);

    await coordinator.addAccount(token('B'));
    expect(await cache.readDeferred(email: email), isNull);
    await expectLater(cache.load(email: email), throwsStateError);
    final currentUid = coordinator.activeUid!;
    expect(Hive.isBoxOpen(AccountStorage.namespace(currentUid, 'people')),
        isFalse);
    expect(Hive.isBoxOpen(AccountStorage.namespace(currentUid, 'search')),
        isFalse);
    final opened = await storage.openAll(uid);
    expect(await readBoxValue(opened['people']!, email), person);
    expect(await readBoxValue(opened['search']!, 'stored'), isA<List>());
  });

  test('compatible legacy runtime defers retained people and search', () async {
    final old = await Hive.openBox<dynamic>('people');
    const email = 'legacy@example.invalid';
    final person = {
      'id': 'retained-person',
      'displayName': 'Retained person',
      'emails': [email],
    };
    await old.put(email, person);
    await old.close();
    final recent = await Hive.openBox<dynamic>('search');
    await recent.put('legacy query', const []);
    await recent.close();
    await app.openStartupDatabases(
      directory: directory.path,
      catalogOpener: () => Hive.openBox<dynamic>('accounts'),
    );
    await app.settingsDatabase!.put('Token', token('legacy').toJson());
    await initialize();
    final legacy = WebexServiceSession(createApi: (value) => _Api(value));
    final api = await app.initServices(services: legacy);
    expect(api, isNotNull);
    expect(app.accountCoordinator!.legacyMode, isTrue);
    expect(Hive.isBoxOpen('people'), isFalse);
    expect(Hive.isBoxOpen('search'), isFalse);
    expect((await PersonCache(api!).readDeferred(email: email))?.data, person);
    expect(Hive.lazyBox<dynamic>('people').lazy, isTrue);
    expect(Hive.isBoxOpen('search'), isFalse);
    final backup = await app.openLegacyBackupBoxes();
    expect(await readBoxValue(backup['people']!, email), person);
    expect(await readBoxValue(backup['search']!, 'legacy query'), isEmpty);
  });
}
