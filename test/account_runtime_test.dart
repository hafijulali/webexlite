@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;

class _Api extends Fake implements WebexApis {
  _Api(this.token);
  @override
  Token? token;
  bool stopped = false;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  @override
  Future<void> connectMercury() async {}
  @override
  Future<void> signOut() async {
    stopped = true;
  }

  @override
  void setToken(Token value) {
    token = value;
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
    await app.accountCoordinator!.addAccount(token('new-OAuth'));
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
}
