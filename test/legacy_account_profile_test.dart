@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/legacy_account_profile.dart';
import 'package:webexlite/core/services/legacy_account_migration.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;

class _ProfileApi extends Fake implements WebexApis {
  _ProfileApi(this.token);
  @override
  Token? token;
  var reply = Completer<Map<String, dynamic>>();
  int requests = 0;
  int connections = 0;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  @override
  Future<void> connectMercury() async {
    connections++;
  }

  @override
  Future<void> signOut() async {
    token = null;
  }

  @override
  void setToken(Token value) {
    token = value;
  }

  @override
  Future<Map<String, dynamic>> getMe() {
    requests++;
    return reply.future;
  }
}

class _ObservedSettings extends Fake implements Box<dynamic> {
  _ObservedSettings(this.delegate);
  final Box<dynamic> delegate;
  int subscriptions = 0;
  int peak = 0;
  @override
  bool get isOpen => delegate.isOpen;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      delegate.get(key, defaultValue: defaultValue);
  @override
  Stream<BoxEvent> watch({dynamic key}) => Stream<BoxEvent>.multi((controller) {
        subscriptions++;
        if (subscriptions > peak) peak = subscriptions;
        final subscription = delegate.watch(key: key).listen(controller.add,
            onError: controller.addError, onDone: controller.close);
        controller.onCancel = () {
          subscriptions--;
          unawaited(subscription.cancel());
        };
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Box<dynamic> settings, people, messages, favorites;
  late _ProfileApi api;
  late LegacyAccountProfileHydrator hydrator;
  var current = true;
  Token credential(String suffix) => Token(
      accessToken: 'synthetic-$suffix',
      refreshToken: 'synthetic-refresh-$suffix',
      expiresIn: DateTime.utc(2035));
  const me = {
    'id': 'synthetic-self',
    'displayName': 'Verified synthetic person',
    'emails': ['person@example.invalid']
  };

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('legacy-profile-test-');
    Hive.init(directory.path);
    settings = await Hive.openBox<dynamic>('settings');
    people = await Hive.openBox<dynamic>('currentuser');
    messages = await Hive.openBox<dynamic>('messages');
    favorites = await Hive.openBox<dynamic>('favorites');
    api = _ProfileApi(credential('original'));
    await settings.put('Token', api.token!.toJson());
    await settings.put('legacyImportCompatibility', true);
    await people.put('me', {'id': 'untrusted-cached-person'});
    await messages.put('unowned', {'text': 'Retained imported message'});
    await favorites.put('synthetic-room', {'id': 'synthetic-room'});
    current = true;
    hydrator = LegacyAccountProfileHydrator(
        currentSession: () => LegacyProfileSession(
              api: api,
              settings: settings,
              profileBox: people,
              isCurrent: () => current,
              commit: (write) => write(),
            ));
  });
  tearDown(() async {
    hydrator.dispose();
    if (app.accountCoordinator != null) await app.stopServicesForStartupExit();
    app.activeWebexApi.value = null;
    app.accountsDatabase = null;
    app.settingsDatabase = null;
    app.restoreControlDatabase = null;
    app.currentUserDatabase = null;
    app.favoritesDatabase = null;
    app.messagesDatabase = null;
    app.accountPreferencesDatabase = null;
    app.legacyDatabaseBoxes.clear();
    app.databaseRestoreInProgress.value = false;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test(
      'authoritative profile is persisted without adopting caches or credentials',
      () async {
    final savedSettings = settings.toMap();
    final savedMessages = messages.toMap();
    final savedFavorites = favorites.toMap();
    final refresh = hydrator.refresh();
    expect(hydrator.loading.value, isTrue);
    expect(hydrator.profile.value, isNull,
        reason: 'Cached identity is not verified');
    api.reply.complete(me);
    await refresh;
    expect(hydrator.profile.value, me);
    expect(people.get(LegacyAccountProfileHydrator.cacheKey), me);
    expect(people.get('me'), {'id': 'untrusted-cached-person'});
    expect(settings.toMap(), savedSettings);
    expect(messages.toMap(), savedMessages);
    expect(favorites.toMap(), savedFavorites);
    expect(hydrator.loading.value, isFalse);
    expect(await Hive.boxExists('accounts'), isFalse);
  });

  test('offline failure is sanitized and leaves imported storage unchanged',
      () async {
    final previous = people.toMap();
    final refresh = hydrator.refresh();
    api.reply.completeError(StateError('private synthetic diagnostic'));
    await expectLater(
        refresh,
        throwsA(isA<StateError>().having(
            (error) => error.message, 'message', isNot(contains('private')))));
    expect(people.toMap(), previous);
    expect(hydrator.profile.value, isNull);
    expect(hydrator.verifiedChatIdentity(api), isNull);
    expect(settings.get('legacyImportCompatibility'), isTrue);
  });

  test('concurrent retries share one request', () async {
    final first = hydrator.refresh();
    final second = hydrator.refresh();
    expect(api.requests, 1);
    api.reply.complete(me);
    await Future.wait([first, second]);
    expect(people.get(LegacyAccountProfileHydrator.cacheKey), me);
  });

  test('normal same-client credential refresh remains eligible', () async {
    final refresh = hydrator.refresh();
    api.token = credential('refreshed');
    await settings.put('Token', api.token!.toJson());
    api.reply.complete(me);
    await refresh;
    expect(hydrator.profile.value, me);
    expect(settings.get('Token'), api.token!.toJson());
    expect(hydrator.verifiedChatIdentity(api), isNull,
        reason:
            'The credential changed while the identity request was pending');
  });

  test('changing away and back cannot bind a pending response', () async {
    final original = api.token!;
    final refresh = hydrator.refresh();
    api.token = credential('intervening');
    await settings.put('Token', api.token!.toJson());
    api.token = original;
    await settings.put('Token', original.toJson());
    api.reply.complete(me);
    await refresh;
    expect(hydrator.profile.value, me);
    expect(hydrator.verifiedChatIdentity(api), isNull);
  });

  test('verified chat identity survives reopening for the same credential',
      () async {
    await people.put(LegacyAccountProfileHydrator.cacheKey, me);
    expect(hydrator.verifiedChatIdentity(api), isNull);
    final refresh = hydrator.refresh();
    api.reply.complete(me);
    await refresh;
    expect(hydrator.verifiedChatIdentity(api), me);
    hydrator.invalidate();
    await people.close();
    people = await Hive.openBox<dynamic>('currentuser');
    expect(hydrator.verifiedChatIdentity(api), me);
    expect(api.requests, 1);
  });

  test('verified chat identity requires current settings and the same API',
      () async {
    final refresh = hydrator.refresh();
    api.reply.complete(me);
    await refresh;
    expect(hydrator.verifiedChatIdentity(_ProfileApi(api.token)), isNull);
    await settings.put('oauth_pending_login', {});
    expect(hydrator.verifiedChatIdentity(api), isNull);
    await settings.delete('oauth_pending_login');
    current = false;
    expect(hydrator.verifiedChatIdentity(api), isNull);
    current = true;
    api.token = credential('foreign');
    await settings.put('Token', api.token!.toJson());
    expect(hydrator.verifiedChatIdentity(api), isNull);
  });

  for (final interruption in [
    'replacement',
    'signout',
    'oauth',
    'oauth-roundtrip',
    'restore-or-switch',
    'disposed'
  ]) {
    test('$interruption fences late self response', () async {
      final previous = people.toMap();
      final refresh = hydrator.refresh();
      switch (interruption) {
        case 'replacement':
          await settings.put('Token', credential('foreign').toJson());
        case 'signout':
          await settings.delete('Token');
        case 'oauth':
          await settings
              .put('oauth_pending_login', {'state': 'synthetic-attempt'});
        case 'oauth-roundtrip':
          await settings
              .put('oauth_pending_login', {'state': 'synthetic-attempt'});
          await settings.delete('oauth_pending_login');
        case 'restore-or-switch':
          current = false;
        case 'disposed':
          hydrator.dispose();
      }
      api.reply.complete(me);
      await refresh;
      expect(people.toMap(), previous);
      if (interruption != 'disposed') expect(hydrator.profile.value, isNull);
    });
  }

  testWidgets('self lookup has a bounded timeout', (tester) async {
    final refresh = hydrator.refresh();
    final assertion = expectLater(refresh, throwsStateError);
    await tester.pump(const Duration(seconds: 21));
    await assertion;
    expect(hydrator.loading.value, isFalse);
    expect(people.get('me'), {'id': 'untrusted-cached-person'});
  });

  test('repeated retries retain only the current authority watchers', () async {
    hydrator.dispose();
    final observed = _ObservedSettings(settings);
    hydrator = LegacyAccountProfileHydrator(
        currentSession: () => LegacyProfileSession(
            api: api,
            settings: observed,
            profileBox: people,
            isCurrent: () => current,
            commit: (write) => write()));
    for (var i = 0; i < 3; i++) {
      api.reply = Completer<Map<String, dynamic>>();
      final request = hydrator.refresh();
      api.reply.complete(me);
      await request;
      await Future<void>.delayed(Duration.zero);
    }
    expect(observed.peak, 3);
    expect(observed.subscriptions, 3);
    hydrator.invalidate();
    await Future<void>.delayed(Duration.zero);
    expect(observed.subscriptions, 0);
  });

  test('display hydration cannot seed migration ownership on the next restart',
      () async {
    await settings.delete('legacyImportCompatibility');
    await people.delete('me');
    final refresh = hydrator.refresh();
    api.reply.complete(me);
    await refresh;
    expect(people.get('me'), isNull,
        reason: 'Display metadata must not seed automatic migration');
    hydrator.dispose();
    await Hive.close();
    Hive.init(directory.path);
    settings = await Hive.openBox<dynamic>('settings');
    people = await Hive.openBox<dynamic>('currentuser');
    messages = await Hive.openBox<dynamic>('messages');
    favorites = await Hive.openBox<dynamic>('favorites');
    final catalog = await Hive.openBox<dynamic>('accounts');
    final repository =
        AccountRepository(accountsBox: catalog, settingsBox: settings);
    await repository.recover();
    final legacy = await LegacyAccountMigration(
        repository: repository,
        storage: AccountStorage(),
        legacyBoxes: {
          'settings': settings,
          'currentuser': people,
          'messages': messages,
          'favorites': favorites
        }).run();
    expect(legacy, isTrue);
    expect(repository.accounts, isEmpty);
    expect(settings.get('Token'), api.token!.toJson());
    expect(favorites.get('synthetic-room'), {'id': 'synthetic-room'});
    expect(messages.get('unowned'), {'text': 'Retained imported message'});
  });

  test('malformed self response is never persisted', () async {
    final refresh = hydrator.refresh();
    api.reply.complete({'id': '   ', 'displayName': 'Not verified'});
    await expectLater(refresh, throwsStateError);
    expect(people.get('me'), {'id': 'untrusted-cached-person'});
  });

  Future<WebexServiceSession> publishLegacySession() async {
    app.settingsDatabase = settings;
    app.accountsDatabase = await Hive.openBox<dynamic>('accounts');
    app.restoreControlDatabase = await Hive.openBox<dynamic>('restore_control');
    app.legacyDatabaseBoxes.addAll({
      'settings': settings,
      'currentuser': people,
      'messages': messages,
      'favorites': favorites
    });
    await app.initializeAccountServices(
        storage: AccountStorage(),
        verifyCandidate: (_) async =>
            throw StateError('No separate identity client'),
        sessionFactory: (_) => throw StateError('No canonical session'));
    final services = WebexServiceSession(createApi: (token) {
      api.token = token;
      return api;
    });
    await app.resumeLegacyAccountServices(
        coordinator: app.accountCoordinator!,
        expectedCredential: settings.get('Token'),
        expectedState: app.accountCoordinator!.repository.state,
        services: services);
    return services;
  }

  test(
      'first-frame connection hook starts profile lookup without waiting or adopting caches',
      () async {
    await publishLegacySession();
    expect(api.requests, 0);
    expect(app.legacyAccountProfile.value, isNull);
    expect(app.verifiedLegacyChatIdentity(api), isNull);
    Map<String, dynamic>? notifiedIdentity;
    void captureIdentity() {
      notifiedIdentity = app.verifiedLegacyChatIdentity(api);
    }

    app.legacyAccountProfile.addListener(captureIdentity);
    addTearDown(() => app.legacyAccountProfile.removeListener(captureIdentity));
    app.startRestoredLegacySession(api);
    expect(api.requests, 1);
    expect(app.legacyProfileLoading.value, isTrue);
    expect(people.get('me'), {'id': 'untrusted-cached-person'});
    expect(app.accountCoordinator!.accounts, isEmpty);
    api.reply.complete(me);
    await app.refreshLegacyAccountProfile();
    expect(app.legacyAccountProfile.value, me);
    expect(notifiedIdentity, me);
    expect(app.verifiedLegacyChatIdentity(api), me);
    expect(people.get(LegacyAccountProfileHydrator.cacheKey), me);
    expect(people.get('me'), {'id': 'untrusted-cached-person'});
    expect(app.accountCoordinator!.accounts, isEmpty);
    expect(app.accountCoordinator!.legacyMode, isTrue);
    expect(settings.get('legacyImportCompatibility'), isTrue);
    expect(messages.get('unowned'), {'text': 'Retained imported message'});
    expect(favorites.get('synthetic-room'), {'id': 'synthetic-room'});
    expect(app.accountsDatabase!.isEmpty, isTrue);
    await app.restoreControlDatabase!.put('pending', true);
    expect(app.verifiedLegacyChatIdentity(api), isNull);
    await app.restoreControlDatabase!.delete('pending');
    app.databaseRestoreInProgress.value = true;
    expect(app.verifiedLegacyChatIdentity(api), isNull);
  });

  test(
      'manual retry uses the already-published legacy client without another session',
      () async {
    final services = await publishLegacySession();
    services.connect();
    final first = app.refreshLegacyAccountProfile();
    api.reply.complete(me);
    await first;
    await Future<void>.delayed(Duration.zero);
    api.reply = Completer<Map<String, dynamic>>();
    final retry = app.refreshLegacyAccountProfile();
    expect(api.requests, 2);
    api.reply.complete({...me, 'displayName': 'Updated synthetic person'});
    await retry;
    expect(app.legacyAccountProfile.value!['displayName'],
        'Updated synthetic person');
    expect(api.connections, 1);
    expect(app.activeWebexApi.value, same(api));
    expect(app.accountCoordinator!.accounts, isEmpty);
    app.databaseRestoreInProgress.value = true;
    expect(app.legacyAccountProfile.value, isNull);
    app.databaseRestoreInProgress.value = false;
  });
  for (final transition in ['api', 'restore', 'coordinator-close']) {
    test('published legacy $transition transition revokes a pending profile',
        () async {
      await publishLegacySession();
      final pending = app.refreshLegacyAccountProfile();
      if (transition == 'api') {
        app.activeWebexApi.value = _ProfileApi(credential('other'));
      } else if (transition == 'restore') {
        app.databaseRestoreInProgress.value = true;
      } else {
        await app.accountCoordinator!.close();
      }
      api.reply.complete(me);
      await pending;
      expect(app.legacyAccountProfile.value, isNull);
      expect(people.get('me'), {'id': 'untrusted-cached-person'});
      expect(settings.get('legacyImportCompatibility'), isTrue);
      app.databaseRestoreInProgress.value = false;
    });
  }
}
