@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_repository.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/services/webex_service_session.dart';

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
    token = null;
  }

  @override
  void setToken(Token value) {
    token = value;
  }
}

void main() {
  late Directory directory;
  late Box<dynamic> catalog, settings;
  late AccountRepository repository;
  late AccountStorage storage;
  Token token(String value) => Token(
      accessToken: value,
      refreshToken: 'refresh-$value',
      expiresIn: DateTime.utc(2035));
  VerifiedAccount identity(String value) => VerifiedAccount(
      token: token(value), userId: value, userEmail: '$value@example.invalid');
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('accounts-core-');
    Hive.init(directory.path);
    catalog = await Hive.openBox('accounts');
    settings = await Hive.openBox('settings');
    repository = AccountRepository(accountsBox: catalog, settingsBox: settings);
    storage = AccountStorage();
    await repository.recover();
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('verified identity deduplicates independently of mutable email',
      () async {
    final first = await repository.upsertVerified(identity('A'));
    final second = await repository.upsertVerified(VerifiedAccount(
        token: token('new'),
        userId: 'A',
        userEmail: 'changed@example.invalid'));
    expect(second.uid, first.uid);
    expect(repository.accounts, hasLength(1));
    expect(second.credentialRevision, first.credentialRevision + 1);
    expect(settings.get('Token'), isNull);
    expect(repository.state.catalogRevision, 2);
  });

  test('notification login epoch survives refresh and changes on logout/login',
      () async {
    final first = await repository.upsertVerified(identity('A'));
    final epoch = first.toMap()['notificationEpoch'];
    expect(epoch, isA<int>());
    await repository.persistRefresh(
        first.uid, first.credentialRevision, token('A-refreshed'));
    expect(repository.get(first.uid)!.toMap()['notificationEpoch'], epoch);
    await repository.signOut(first.uid);
    expect(repository.get(first.uid)!.toMap()['notificationEpoch'],
        greaterThan(epoch as int));
    final next = await repository.upsertVerified(identity('A'));
    expect(next.toMap()['notificationEpoch'], greaterThan(epoch));
  });

  test('App Login recovery provenance survives reload and token changes',
      () async {
    final ordinary = await repository.upsertVerified(identity('ordinary'));
    final explicit = await repository.upsertVerified(identity('explicit'),
        requiresAppLoginSecret: true);
    expect(ordinary.toMap().containsKey('requiresAppLoginSecret'), isFalse);
    expect(explicit.toMap()['requiresAppLoginSecret'], isTrue);
    await repository.persistRefresh(
        explicit.uid, explicit.credentialRevision, token('refreshed'));
    await repository.reload();
    expect(repository.get(explicit.uid)!.requiresAppLoginSecret, isTrue);
    await repository.signOut(explicit.uid);
    expect(repository.get(explicit.uid)!.requiresAppLoginSecret, isTrue);
    final ordinaryReauth =
        await repository.upsertVerified(identity('explicit'));
    expect(ordinaryReauth.uid, explicit.uid);
    expect(ordinaryReauth.requiresAppLoginSecret, isFalse);
  });

  test('old account maps default notification epoch and reject invalid epoch',
      () async {
    final first = await repository.upsertVerified(identity('A'));
    final old = first.toMap()..remove('notificationEpoch');
    expect(AccountRecord.fromMap(old).toMap()['notificationEpoch'], 0);
    expect(() => AccountRecord.fromMap({...old, 'notificationEpoch': -1}),
        throwsFormatException);
    expect(() => AccountRecord.fromMap({...old, 'notificationEpoch': '1'}),
        throwsFormatException);
  });

  test('namespaces and preferences are isolated per immutable UID', () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(identity('B'));
    final boxesA = await storage.open(a.uid);
    final boxesB = await storage.open(b.uid);
    await boxesA.boxes['messages']!.put('private', 'A');
    await boxesA.preferences.put('unread', 4);
    expect(boxesB.boxes['messages']!.get('private'), isNull);
    expect(boxesB.preferences.get('unread'), isNull);
    expect(AccountStorage.namespace(a.uid, 'messages'),
        matches(r'^acct_[a-f0-9]{32}_messages$'));
    expect(() => AccountStorage.namespace('../bad', 'messages'),
        throwsFormatException);
  });

  test('refresh updates its owner and cannot resurrect signed-out credentials',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(identity('B'));
    await repository.select(b.uid);
    expect(
        await repository.persistRefresh(
            a.uid, a.credentialRevision, token('A2')),
        isTrue);
    expect(repository.get(b.uid)!.token!.accessToken, 'B');
    await repository.signOut(a.uid);
    expect(
        await repository.persistRefresh(
            a.uid, a.credentialRevision + 1, token('late')),
        isFalse);
    expect(repository.get(a.uid)!.token, isNull);
    expect(repository.state.activeUid, b.uid);
  });

  test('journal recovery completes account row and selection metadata together',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    await catalog.put(AccountRepository.journalKey, {
      'uid': a.uid,
      'record': a.toMap(),
      'state': AccountState(
              activeUid: a.uid, selectionRevision: 1, catalogRevision: 2)
          .toMap(),
    });
    await repository.recover();
    expect(repository.state.activeUid, a.uid);
    expect(catalog.containsKey(AccountRepository.journalKey), isFalse);
  });

  test('invalid replacement snapshot is rejected without changing the catalog',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    await repository.select(a.uid);
    final original = repository.snapshotRecords();
    await expectLater(
        repository.replaceRecords({'../bad': a.toMap()}, repository.state),
        throwsFormatException);
    expect(repository.snapshotRecords(), original);
    expect(repository.state.activeUid, a.uid);
    await expectLater(
        repository.replaceRecords({}, repository.state), throwsFormatException);
    expect(repository.snapshotRecords(), original);
  });

  test(
      'replacement preserves inactive accounts and independent snapshot copies',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(identity('B'));
    final snapshot = repository.snapshotRecords();
    await repository.signOut(a.uid);
    await repository.replaceRecords(snapshot, AccountState(activeUid: b.uid));
    expect(repository.accounts, hasLength(2));
    expect(repository.get(a.uid)!.token!.accessToken, 'A');
    (snapshot[a.uid] as Map)['userEmail'] = 'mutated';
    expect(repository.get(a.uid)!.userEmail, 'A@example.invalid');
    expect(catalog.containsKey(AccountRepository.journalKey), isFalse);
  });

  test('switch stops old API before rebinding boxes and creates fresh sessions',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(identity('B'));
    final clients = <_Api>[];
    var removed = false;
    AccountContext? context;
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (value) async => identity(value.accessToken),
        sessionFactory: (owner) => WebexServiceSession(createApi: (value) {
              if (clients.isNotEmpty) expect(clients.last.stopped, isTrue);
              final api = _Api(value);
              clients.add(api);
              return api;
            }),
        awaitUiDisposed: () async {
          removed = true;
        },
        onContext: (value) {
          context = value;
        });
    await coordinator.initialize();
    await coordinator.switchTo(a.uid);
    final old = clients.single;
    await coordinator.switchTo(b.uid);
    expect(removed, isTrue);
    expect(old.stopped, isTrue);
    expect(context!.uid, b.uid);
    expect(repository.state.activeUid, b.uid);
    await coordinator.switchTo(a.uid);
    expect(clients, hasLength(3));
    await coordinator.close();
  });

  test('failed candidate and canceled activation do not alter selection',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    await repository.select(a.uid);
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async => throw StateError('offline'),
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    await coordinator.initialize();
    await expectLater(coordinator.addAccount(token('B')), throwsStateError);
    expect(coordinator.activeUid, a.uid);
    expect(repository.accounts, hasLength(1));
    await coordinator.close();
  });

  test('App Login recovery rejects a different Webex identity', () async {
    final target = await repository.upsertVerified(identity('target'),
        requiresAppLoginSecret: true);
    await repository.select(target.uid);
    WebexServiceSession createSession(AccountRecord _) =>
        WebexServiceSession(createApi: _Api.new);
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (candidate) async =>
            identity(candidate.accessToken),
        sessionFactory: createSession);
    await coordinator.initialize();
    await expectLater(
        coordinator.addAppLoginAccount(token('other'),
            reauthUid: target.uid,
            canActivate: () => true,
            sessionFactory: createSession),
        throwsStateError);
    expect(repository.accounts.map((record) => record.uid), [target.uid]);
    expect(coordinator.currentContext?.uid, target.uid);
    await coordinator.close();
  });

  test(
      'superseded candidate never creates an account or stops the selected API',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    await repository.select(a.uid);
    final verification = Completer<VerifiedAccount>();
    var authorized = true;
    final clients = <_Api>[];
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) => verification.future,
        sessionFactory: (_) => WebexServiceSession(createApi: (value) {
              final api = _Api(value);
              clients.add(api);
              return api;
            }));
    await coordinator.initialize();
    final adding =
        coordinator.addAccount(token('B'), canActivate: () => authorized);
    authorized = false;
    verification.complete(identity('B'));
    await expectLater(adding, throwsStateError);
    expect(repository.accounts, hasLength(1));
    expect(coordinator.activeUid, a.uid);
    expect(clients.single.stopped, isFalse);
    await coordinator.close();
  });

  test(
      'restore action runs without a connected account and resumes persisted selection',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(identity('B'));
    await repository.select(a.uid);
    final clients = <_Api>[];
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (value) async => identity(value.accessToken),
        sessionFactory: (_) => WebexServiceSession(createApi: (value) {
              final api = _Api(value);
              clients.add(api);
              return api;
            }));
    await coordinator.initialize();
    await coordinator.runRestore(() async {
      expect(clients.single.stopped, isTrue);
      expect(coordinator.currentContext, isNull);
      expect(coordinator.busy, isTrue);
      await repository.select(b.uid);
    });
    expect(coordinator.activeUid, b.uid);
    expect(coordinator.currentContext!.uid, b.uid);
    expect(clients, hasLength(2));
    expect(coordinator.busy, isFalse);
    await coordinator.close();
  });

  test('saved verificationRequired account resumes without identity preflight',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(identity('B'));
    final records = repository.snapshotRecords();
    (records[b.uid] as Map)['authState'] = 'verificationRequired';
    await repository.replaceRecords(records, AccountState(activeUid: a.uid));
    final clients = <_Api>[];
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async => throw StateError('No saved preflight'),
        sessionFactory: (_) => WebexServiceSession(createApi: (value) {
              final api = _Api(value);
              clients.add(api);
              return api;
            }));
    await coordinator.initialize();
    await coordinator.switchTo(b.uid);
    expect(coordinator.activeUid, b.uid);
    expect(coordinator.currentContext!.account.userId, 'B');
    expect(clients.first.stopped, isTrue);
    expect(repository.get(b.uid)!.authState, AccountAuthState.signedIn);
    expect(repository.get(b.uid)!.token!.accessToken, 'B');
    expect(repository.get(b.uid)!.credentialRevision,
        greaterThan(b.credentialRevision));
    await coordinator.close();
  });

  test('expired saved target is handed to the SDK without identity preflight',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    final b = await repository.upsertVerified(VerifiedAccount(
        userId: 'B',
        token: Token(
            accessToken: 'B',
            refreshToken: 'refresh-B',
            expiresIn: DateTime.utc(2000))));
    await repository.select(a.uid);
    final clients = <_Api>[];
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async => throw StateError('offline'),
        sessionFactory: (_) => WebexServiceSession(createApi: (value) {
              final api = _Api(value);
              clients.add(api);
              return api;
            }));
    await coordinator.initialize();
    await coordinator.switchTo(b.uid);
    expect(coordinator.activeUid, b.uid);
    expect(coordinator.currentContext!.api.token!.accessToken, 'B');
    expect(clients.first.stopped, isTrue);
    await coordinator.close();
  });

  test(
      'historical selected credential resumes after repository reload without preflight',
      () async {
    final saved = await repository.upsertVerified(identity('A'));
    final records = repository.snapshotRecords();
    (records[saved.uid] as Map)['authState'] = 'verificationRequired';
    await repository.replaceRecords(
        records, AccountState(activeUid: saved.uid));
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async => throw StateError('No saved preflight'),
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    try {
      await coordinator.initialize();
      expect(coordinator.currentContext!.uid, saved.uid);
      expect(repository.get(saved.uid)!.authState, AccountAuthState.signedIn);
      expect(coordinator.currentContext!.api.token!.accessToken, 'A');
    } finally {
      await coordinator.close();
    }
  });

  test('local saved-state normalization cannot resurrect a queued sign-out',
      () async {
    final saved = await repository.upsertVerified(identity('A'));
    final records = repository.snapshotRecords();
    (records[saved.uid] as Map)['authState'] = 'verificationRequired';
    await repository.replaceRecords(records, const AccountState());
    final entered = Completer<void>();
    final release = Completer<void>();
    final exclusive = repository.runExclusive(() async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    final signingOut = repository.signOut(saved.uid);
    final normalizing =
        repository.resumeSavedCredential(saved.uid, saved.credentialRevision);
    final rejected = expectLater(normalizing, throwsStateError);
    release.complete();
    await exclusive;
    await signingOut;
    await rejected;
    expect(repository.get(saved.uid)!.token, isNull);
    expect(
        repository.get(saved.uid)!.authState, AccountAuthState.signInRequired);
  });

  test(
      'activation failure rolls back with a fresh API rather than stopped client',
      () async {
    final a = await repository.upsertVerified(VerifiedAccount(
        userId: 'A',
        token: Token(
            accessToken: 'A',
            refreshToken: 'refresh-A',
            expiresIn: DateTime.utc(2000))));
    final b = await repository.upsertVerified(identity('B'));
    await repository.select(a.uid);
    final clients = <_Api>[];
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async => throw StateError('No saved preflight'),
        sessionFactory: (owner) => WebexServiceSession(createApi: (value) {
              if (owner.uid == b.uid) throw StateError('activation failed');
              final api = _Api(value);
              clients.add(api);
              return api;
            }));
    await coordinator.initialize();
    final old = clients.single;
    await expectLater(coordinator.switchTo(b.uid), throwsStateError);
    expect(old.stopped, isTrue);
    expect(clients, hasLength(2));
    expect(coordinator.currentContext!.api, same(clients.last));
    expect(coordinator.activeUid, a.uid);
    expect(coordinator.busy, isFalse);
    await coordinator.close();
  });

  test(
      'pending legacy migration rejects candidate work before any catalog writes',
      () async {
    var pending = true;
    var verifications = 0;
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        migrateLegacy: () async => pending,
        verifyCandidate: (value) async {
          ++verifications;
          return identity(value.accessToken);
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    await coordinator.initialize();
    expect(coordinator.pendingCredentialRecovery, isTrue);
    await expectLater(coordinator.addAccount(token('B')), throwsStateError);
    expect(verifications, 0);
    expect(repository.accounts, isEmpty);
    expect(coordinator.currentContext, isNull);
    pending = false;
    await coordinator.addAccount(token('B'));
    expect(coordinator.pendingCredentialRecovery, isFalse);
    expect(coordinator.currentContext!.account.userId, 'B');
    await coordinator.close();
  });

  test('expired saved startup connects without any identity preflight or retry',
      () async {
    final expired = await repository.upsertVerified(VerifiedAccount(
        userId: 'A',
        token: Token(
            accessToken: 'expired',
            refreshToken: 'refresh',
            expiresIn: DateTime.utc(2000))));
    await repository.select(expired.uid);
    var verifications = 0;
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async {
          ++verifications;
          throw StateError('No saved preflight');
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    try {
      await coordinator.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(verifications, 0);
      expect(coordinator.currentContext!.uid, expired.uid);
      expect(coordinator.currentContext!.api.token!.accessToken, 'expired');
      expect(coordinator.busy, isFalse);
    } finally {
      await coordinator.close();
    }
  });

  test('throwing legacy migration retains its gate for later add and switch',
      () async {
    var migrations = 0;
    var pending = true;
    var verifications = 0;
    AccountRecord? staged;
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        migrateLegacy: () async {
          ++migrations;
          if (migrations == 1) {
            staged = await repository.upsertVerified(identity('A'));
            throw StateError('Legacy retirement failed');
          }
          return pending;
        },
        verifyCandidate: (value) async {
          ++verifications;
          return identity(value.accessToken);
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    await expectLater(coordinator.initialize(), throwsStateError);
    expect(coordinator.pendingCredentialRecovery, isTrue);
    expect(coordinator.busy, isFalse);
    await Future<void>.value();
    expect(migrations, 1);
    await expectLater(coordinator.addAccount(token('B')), throwsStateError);
    expect(migrations, 2);
    expect(verifications, 0);
    await expectLater(coordinator.switchTo(staged!.uid), throwsStateError);
    expect(migrations, 3);
    expect(coordinator.currentContext, isNull);
    expect(repository.accounts, hasLength(1));
    pending = false;
    await coordinator.switchTo(staged!.uid);
    expect(migrations, 4);
    expect(coordinator.currentContext!.uid, staged!.uid);
    await coordinator.close();
  });

  test(
      'snapshot holds transitions and serializes refresh without stopping session',
      () async {
    final a = await repository.upsertVerified(identity('A'));
    await repository.select(a.uid);
    final clients = <_Api>[];
    var cancellations = 0;
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (value) async => identity(value.accessToken),
        cancelPendingOAuth: () async {
          ++cancellations;
        },
        sessionFactory: (_) => WebexServiceSession(createApi: (value) {
              final api = _Api(value);
              clients.add(api);
              return api;
            }));
    await coordinator.initialize();
    final entered = Completer<void>();
    final release = Completer<void>();
    final snapshot =
        coordinator.runSnapshot(() => repository.runExclusive(() async {
              entered.complete();
              await release.future;
              return repository.snapshotRecords();
            }));
    await entered.future;
    var refreshed = false;
    final refresh = repository
        .persistRefresh(a.uid, a.credentialRevision, token('new'))
        .then((value) {
      refreshed = value;
    });
    expect(coordinator.busy, isTrue);
    expect(clients.single.stopped, isFalse);
    expect(cancellations, 0);
    expect(refreshed, isFalse);
    await expectLater(coordinator.switchTo(a.uid), throwsStateError);
    release.complete();
    final records = await snapshot;
    expect(((records[a.uid] as Map)['token'] as Map)['accessToken'], 'A');
    await refresh;
    expect(refreshed, isTrue);
    await coordinator.close();
  });

  test('exclusive repository callback rejects nested serialized writes',
      () async {
    await expectLater(repository.runExclusive(() => repository.select(null)),
        throwsStateError);
    // A rejected nested operation must not poison the outer serial queue.
    await repository.upsertVerified(identity('A'));
    expect(repository.accounts, hasLength(1));
  });

  test('queued refresh observes a raw restore before exclusive release',
      () async {
    final old = await repository.upsertVerified(identity('A'));
    await repository.select(old.uid);
    final entered = Completer<void>();
    final release = Completer<void>();
    final restored = AccountRecord(
        uid: old.uid,
        userId: old.userId,
        credentialRevision: old.credentialRevision + 1,
        authState: AccountAuthState.signInRequired);
    final restore = repository.runExclusive(() async {
      await catalog.put(old.uid, restored.toMap());
      await settings.put(
          AccountRepository.stateKey,
          const AccountState(selectionRevision: 10, catalogRevision: 10)
              .toMap());
      entered.complete();
      await release.future;
    }, reloadAfter: true);
    await entered.future;
    final refresh = repository.persistRefresh(
        old.uid, old.credentialRevision, token('obsolete'));
    release.complete();
    await restore;
    expect(await refresh, isFalse);
    expect(repository.get(old.uid)!.token, isNull);
    expect(repository.state.activeUid, isNull);
    expect((catalog.get(old.uid) as Map)['token'], isNull);
    expect(repository.state.catalogRevision, 10);
  });

  test('invalid raw restore fences queued writes until explicit recovery',
      () async {
    final old = await repository.upsertVerified(identity('A'));
    final entered = Completer<void>();
    final release = Completer<void>();
    final restore = repository.runExclusive(() async {
      await catalog.put(old.uid, {'invalid': true});
      entered.complete();
      await release.future;
    }, reloadAfter: true);
    final failedRestore = expectLater(restore, throwsFormatException);
    await entered.future;
    final refresh = repository.persistRefresh(
        old.uid, old.credentialRevision, token('obsolete'));
    final failedRefresh = expectLater(refresh, throwsStateError);
    release.complete();
    await failedRestore;
    await failedRefresh;
    expect(catalog.get(old.uid), {'invalid': true});
    await catalog.put(old.uid, old.toMap());
    await repository.recover();
    expect(
        await repository.persistRefresh(
            old.uid, old.credentialRevision, token('valid')),
        isTrue);
  });

  test('explicit restore retry reloads a fenced catalog before writes resume',
      () async {
    final old = await repository.upsertVerified(identity('A'));
    await expectLater(
        repository.runExclusive(() async {
          await catalog.put(old.uid, {'invalid': true});
        }, reloadAfter: true),
        throwsFormatException);
    await expectLater(
        repository.persistRefresh(
            old.uid, old.credentialRevision, token('obsolete')),
        throwsStateError);
    final entered = Completer<void>();
    final release = Completer<void>();
    final restored = AccountRecord(
        uid: old.uid,
        userId: old.userId,
        token: token('restored'),
        credentialRevision: old.credentialRevision + 1,
        authState: AccountAuthState.signedIn);
    final retry = repository.runExclusive(() async {
      await catalog.put(old.uid, restored.toMap());
      entered.complete();
      await release.future;
    }, reloadAfter: true, allowRecovery: true);
    await entered.future;
    final staleRefresh = repository.persistRefresh(
        old.uid, old.credentialRevision, token('obsolete'));
    release.complete();
    await retry;
    expect(await staleRefresh, isFalse);
    expect(
        await repository.persistRefresh(
            old.uid, restored.credentialRevision, token('valid')),
        isTrue);
  });

  test('legacy restore leaves migration gate active before any later add',
      () async {
    var pendingLegacy = false;
    var verifications = 0;
    final a = await repository.upsertVerified(identity('A'));
    await repository.select(a.uid);
    final coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        migrateLegacy: () async => pendingLegacy,
        verifyCandidate: (value) async {
          ++verifications;
          return identity(value.accessToken);
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (value) => _Api(value)));
    await coordinator.initialize();
    await coordinator.runRestore(() async {
      await repository.replaceRecords({}, const AccountState());
      pendingLegacy = true;
    }, pendingCredentialRecovery: true);
    expect(coordinator.pendingCredentialRecovery, isTrue);
    expect(coordinator.currentContext, isNull);
    await expectLater(coordinator.addAccount(token('B')), throwsStateError);
    expect(verifications, 0);
    expect(repository.accounts, isEmpty);
    await coordinator.close();
  });
}
