@TestOn('vm')
library;

import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/services/database_backup_import.dart';
import 'package:webexlite/core/services/legacy_account_migration.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;

import 'account_backup_codec_test.dart' as fixture;

class _Api extends Fake implements WebexApis {
  _Api(this.token);
  @override
  Token? token;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  @override
  Future<void> connectMercury() async {}
  @override
  Future<void> signOut() async => token = null;
  @override
  void setToken(Token value) => token = value;
}

class _HoldingImporter extends DatabaseBackupImporter {
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> restoreAll(Map<String, Map<dynamic, dynamic>> snapshot,
      Map<String, Box<dynamic>> boxes,
      {required String settingsBoxName,
      required String catalogBoxName,
      void Function()? checkAuthority,
      void Function()? beforePublish}) async {
    entered.complete();
    await release.future;
    await super.restoreAll(snapshot, boxes,
        settingsBoxName: settingsBoxName,
        catalogBoxName: catalogBoxName,
        checkAuthority: checkAuthority,
        beforePublish: beforePublish);
  }
}

class _FailingBox extends Fake implements Box<dynamic> {
  _FailingBox(this.delegate, {required this.always});
  final Box<dynamic> delegate;
  final bool always;
  var failed = false;
  @override
  bool get isOpen => delegate.isOpen;
  @override
  Map<dynamic, dynamic> toMap() => delegate.toMap();
  @override
  Future<int> clear() => delegate.clear();
  @override
  Future<void> flush() => delegate.flush();
  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) {
    if (always || !failed) {
      failed = true;
      throw StateError('Synthetic disk failure');
    }
    return delegate.putAll(entries);
  }
}

class _FailingImporter extends DatabaseBackupImporter {
  _FailingImporter({required this.always});
  final bool always;
  @override
  Future<void> restoreAll(Map<String, Map<dynamic, dynamic>> snapshot,
          Map<String, Box<dynamic>> boxes,
          {required String settingsBoxName,
          required String catalogBoxName,
          void Function()? checkAuthority,
          void Function()? beforePublish}) =>
      super.restoreAll(
          snapshot,
          {
            ...boxes,
            AccountStorage.namespace(fixture.uidA, 'messages'): _FailingBox(
                boxes[AccountStorage.namespace(fixture.uidA, 'messages')]!,
                always: always),
          },
          settingsBoxName: settingsBoxName,
          catalogBoxName: catalogBoxName,
          checkAuthority: checkAuthority,
          beforePublish: beforePublish);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Box<dynamic> catalog, settings;
  late Box<dynamic> control;
  late AccountRepository repository;
  late AccountStorage storage;
  late AccountCoordinator coordinator;
  late Map<String, Box<dynamic>> legacy;
  var cancellations = 0;
  var verifications = 0;
  final localKey = List<int>.filled(32, 7);

  setUp(() async {
    cancellations = 0;
    verifications = 0;
    directory = await Directory.systemTemp.createTemp('account-backup-');
    Hive.init(directory.path);
    catalog = await Hive.openBox<dynamic>('accounts',
        encryptionCipher: HiveAesCipher(localKey));
    settings = await Hive.openBox<dynamic>('settings');
    control =
        await Hive.openBox<dynamic>('restore_control', crashRecovery: false);
    legacy = {'settings': settings};
    for (final name
        in fixture.legacyNames.where((name) => name != 'settings')) {
      legacy[name] = await Hive.openBox<dynamic>(name);
    }
    repository = AccountRepository(accountsBox: catalog, settingsBox: settings);
    storage = AccountStorage();
    await repository.recover();
    final source = fixture.accountSnapshot();
    await repository.replaceRecords(
        Map<String, dynamic>.from(source['accounts']!),
        AccountState(activeUid: fixture.uidA));
    for (final uid in [fixture.uidA, fixture.uidB]) {
      final boxes = await storage.open(uid);
      await boxes.boxes['messages']!.put('owner', uid);
      await boxes.preferences.put('account-setting', uid);
    }
    coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async {
          verifications++;
          throw StateError('offline');
        },
        migrateLegacy: LegacyAccountMigration(
                repository: repository, storage: storage, legacyBoxes: legacy)
            .run,
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (token) => _Api(token)),
        cancelPendingOAuth: () async => cancellations++);
    await coordinator.initialize();
    app.accountCoordinator = coordinator;
    app.accountsDatabase = catalog;
    app.restoreControlDatabase = control;
    app.settingsDatabase = settings;
    app.legacyDatabaseBoxes
      ..clear()
      ..addAll(legacy);
    app.databaseRestoreInProgress.value = false;
  });

  tearDown(() async {
    await coordinator.close();
    app.accountCoordinator = null;
    app.accountsDatabase = null;
    app.restoreControlDatabase = null;
    app.settingsDatabase = null;
    app.legacyDatabaseBoxes.clear();
    app.databaseRestoreInProgress.value = false;
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('export captures closed inactive namespaces, preferences and quarantine',
      () async {
    await settings.put('AppTheme', 'Dark');
    await settings.put('unowned-draft', {'text': 'retained draft'});
    await settings.put('oauth_pending_login', {'state': 'obsolete'});
    await legacy['webexlite']!.put('unowned', 'never account-owned');
    final inactive = await storage.open(fixture.uidB);
    for (final box in inactive.boxes.values) {
      await box.close();
    }
    final zip = await AppDatabaseBackup().exportBackup();
    final decoded = DatabaseBackupImporter().decode(zip);
    expect(fixture.envelope(zip)['version'], 2);
    expect(decoded['accounts']!.keys.toSet(), {fixture.uidA, fixture.uidB});
    expect(
        decoded[AccountStorage.namespace(fixture.uidB, 'messages')]!['owner'],
        fixture.uidB);
    expect(
        decoded[AccountStorage.namespace(fixture.uidB, 'preferences')]![
            'account-setting'],
        fixture.uidB);
    expect(decoded['quarantine_settings']!['unowned-draft'],
        {'text': 'retained draft'});
    expect(decoded['quarantine_settings']!.containsKey('oauth_pending_login'),
        isFalse);
    expect(decoded['quarantine_webexlite']!['unowned'], 'never account-owned');
    expect(decoded['accounts']!.containsKey(AccountRepository.journalKey),
        isFalse);
    expect(cancellations, 0,
        reason: 'Export cannot cancel OAuth or tear down UI');
  });

  test('deferred sole legacy credential still exports complete v1', () async {
    await coordinator
        .runRestore(() => repository.replaceRecords({}, const AccountState()));
    await settings.put('Token', {'accessToken': 'legacy-fixture'});
    await legacy['messages']!.put('retained', 'legacy history');
    final zip = await AppDatabaseBackup().exportBackup();
    expect(fixture.envelope(zip)['version'], 1);
    final decoded = DatabaseBackupImporter().decode(zip);
    expect(decoded.keys.toSet(), fixture.legacyNames);
    expect(decoded['settings']!['Token'], {'accessToken': 'legacy-fixture'});
    expect(decoded['messages']!['retained'], 'legacy history');
  });

  test('mixed staged catalog and legacy Token cannot export a lossy v1',
      () async {
    await settings.put('Token', {'accessToken': 'legacy-fixture'});
    await expectLater(
        AppDatabaseBackup().exportBackup(),
        throwsA(isA<StateError>().having(
            (error) => error.message, 'message', contains('saved sign-in'))));
    expect(repository.accounts, hasLength(2));
    expect(settings.get('Token'), isNotNull);
  });

  test('refresh queued during raw restore cannot resurrect the old catalog',
      () async {
    final revision = repository.get(fixture.uidA)!.credentialRevision;
    final importer = _HoldingImporter();
    final restore = AppDatabaseBackup(importer: importer)
        .restoreBackup(fixture.accountSnapshot());
    await importer.entered.future;
    final refresh = repository.persistRefresh(
        fixture.uidA,
        revision,
        Token(
            accessToken: 'late-refresh',
            refreshToken: 'late-refresh',
            expiresIn: DateTime.utc(2035)));
    importer.release.complete();
    await restore;
    expect(await refresh, isFalse);
    expect(repository.state.activeUid, fixture.uidA);
    expect(repository.get(fixture.uidA)!.authState, AccountAuthState.signedIn);
    expect(repository.get(fixture.uidA)!.token!.accessToken,
        isNot('late-refresh'));
  });

  test('raw namespace writes are fenced separately until durable commit',
      () async {
    final importer = _HoldingImporter();
    final restore = AppDatabaseBackup(importer: importer)
        .restoreBackup(fixture.accountSnapshot());
    await importer.entered.future;
    final marker = control.get('pending');
    importer.release.complete();
    await restore;
    expect(marker, isA<Map>());
    expect((marker as Map)['uids'], containsAll([fixture.uidA, fixture.uidB]));
    expect(control.get('pending'), isNull);
    expect(fixture.envelope(await AppDatabaseBackup().exportBackup())['boxes'],
        isNot(contains('restore_control')));
  });

  test(
      'interrupted restore blocks export and reimport clears marker-owned orphan namespaces',
      () async {
    const orphan = '33333333-3333-4333-8333-333333333333';
    final orphanBoxes = await storage.open(orphan);
    await orphanBoxes.boxes['messages']!.put('interrupted', 'never display');
    await control.put('pending', {
      'schemaVersion': 1,
      'uids': [fixture.uidA, fixture.uidB, orphan]
    });
    await control.flush();
    await expectLater(AppDatabaseBackup().exportBackup(), throwsStateError);
    await AppDatabaseBackup().restoreBackup(fixture.accountSnapshot());
    expect(control.get('pending'), isNull);
    expect(orphanBoxes.boxes['messages']!.isEmpty, isTrue);
    expect(repository.state.activeUid, fixture.uidA);
  });

  test('interrupted restore refuses export before coordinator availability',
      () async {
    await control.put('pending', {
      'schemaVersion': 1,
      'uids': [fixture.uidA]
    });
    app.accountCoordinator = null;
    await expectLater(
        AppDatabaseBackup().exportBackup(),
        throwsA(isA<StateError>().having((error) => error.message, 'message',
            contains('interrupted restore'))));
  });

  test(
      'complete rollback restores namespaces and clears the durable recovery fence',
      () async {
    final originalCatalog = repository.snapshotRecords();
    final originalState = repository.state.toMap();
    await expectLater(
        AppDatabaseBackup(importer: _FailingImporter(always: false))
            .restoreBackup(fixture.accountSnapshot()),
        throwsA(isA<DatabaseRestoreFailure>()
            .having((error) => error.rolledBack, 'rolledBack', isTrue)));
    expect(repository.snapshotRecords(), originalCatalog);
    expect(repository.state.toMap(), originalState);
    expect((await storage.open(fixture.uidA)).boxes['messages']!.get('owner'),
        fixture.uidA);
    expect(control.get('pending'), isNull);
  });

  test(
      'incomplete rollback keeps the durable fence and requires explicit recovery',
      () async {
    await expectLater(
        AppDatabaseBackup(importer: _FailingImporter(always: true))
            .restoreBackup(fixture.accountSnapshot()),
        throwsA(isA<DatabaseRestoreFailure>()
            .having((error) => error.rolledBack, 'rolledBack', isFalse)));
    expect(control.get('pending'), isNotNull);
    await expectLater(AppDatabaseBackup().exportBackup(), throwsStateError);
    await AppDatabaseBackup().restoreBackup(fixture.accountSnapshot());
    expect(control.get('pending'), isNull);
    expect(repository.state.activeUid, fixture.uidA);
    expect(repository.get(fixture.uidA)!.authState, AccountAuthState.signedIn);
  });

  test(
      'v2 replace resumes exported selection without preflight and invalidates old refresh',
      () async {
    final oldRevision = repository.get(fixture.uidA)!.credentialRevision;
    final incoming = fixture.accountSnapshot();
    incoming['quarantine_webexlite']!['unbound-draft'] = 'recoverable';
    final snapshot = AppDatabaseBackup()
        .inspectBackup(const DatabaseBackupExporter().encode(incoming));
    await AppDatabaseBackup().restoreBackup(snapshot);
    expect(cancellations, 1);
    expect(verifications, 0, reason: 'Saved credentials do not require getMe');
    expect(repository.state.activeUid, fixture.uidA);
    expect(coordinator.currentContext!.uid, fixture.uidA);
    expect(coordinator.currentContext!.api.token!.accessToken,
        'fixture-${fixture.uidA}');
    expect(control.get('pending'), isNull);
    expect(repository.accounts, hasLength(2));
    expect(repository.get(fixture.uidA)!.authState, AccountAuthState.signedIn);
    expect(repository.get(fixture.uidA)!.credentialRevision,
        greaterThan(oldRevision));
    expect(
        await repository.persistRefresh(
            fixture.uidA,
            oldRevision,
            Token(
                accessToken: 'stale',
                refreshToken: 'stale',
                expiresIn: DateTime.utc(2035))),
        isFalse);
    expect(legacy['webexlite']!.get('unbound-draft'), 'recoverable');
    await coordinator.close();
    await catalog.close();
    catalog = await Hive.openBox<dynamic>('accounts',
        encryptionCipher: HiveAesCipher(localKey));
    expect(catalog.containsKey(fixture.uidA), isTrue);
  });

  test(
      'v2 retains quarantined settings without mounting them as global preferences',
      () async {
    final incoming = fixture.accountSnapshot();
    incoming['quarantine_settings']!['unbound-draft'] = {'text': 'recoverable'};
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(settings.get('unbound-draft'), isNull);
    final reexported = DatabaseBackupImporter()
        .decode(await AppDatabaseBackup().exportBackup());
    expect(reexported['quarantine_settings']!['unbound-draft'],
        {'text': 'recoverable'});
  });

  test('explicitly disconnected v2 selection ignores stale restore intent',
      () async {
    final incoming = fixture.accountSnapshot();
    incoming['settings']!['accountState'] = const AccountState().toMap();
    incoming['settings']![DatabaseBackupV2.restoreIntentKey] = {
      'schemaVersion': 1,
      'preferredUid': fixture.uidA
    };
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(coordinator.activeUid, isNull);
    expect(coordinator.currentContext, isNull);
    expect(repository.get(fixture.uidA)!.token, isNotNull);
    expect(verifications, 0);
  });

  test('historically staged v2 preferred account resumes without preflight',
      () async {
    final incoming = fixture.accountSnapshot();
    incoming['settings']!['accountState'] = const AccountState().toMap();
    incoming['settings']![DatabaseBackupV2.restoreIntentKey] = {
      'schemaVersion': 1,
      'preferredUid': fixture.uidA
    };
    (incoming['accounts']![fixture.uidA] as Map)['authState'] =
        AccountAuthState.verificationRequired.name;
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(coordinator.currentContext!.uid, fixture.uidA);
    expect(repository.get(fixture.uidA)!.authState, AccountAuthState.signedIn);
    expect(settings.get(DatabaseBackupV2.restoreIntentKey), isNull);
    expect(verifications, 0);
  });

  test('tokenless restored accounts stay signed out', () async {
    final incoming = fixture.accountSnapshot();
    incoming['settings']!['accountState'] = const AccountState().toMap();
    (incoming['accounts']![fixture.uidA] as Map)
      ..['token'] = null
      ..['authState'] = AccountAuthState.signInRequired.name;
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(repository.get(fixture.uidA)!.token, isNull);
    expect(repository.get(fixture.uidA)!.authState,
        AccountAuthState.signInRequired);
    expect(coordinator.currentContext, isNull);
    expect(verifications, 0);
  });

  test('v1 replacement adopts saved identity and resumes without preflight',
      () async {
    final incoming = {
      for (final name in fixture.legacyNames) name: <dynamic, dynamic>{}
    };
    incoming['settings']!['Token'] = Token(
            accessToken: 'legacy-fixture',
            refreshToken: 'legacy-refresh',
            expiresIn: DateTime.utc(2000))
        .toJson();
    incoming['currentuser']!['me'] = {'id': 'saved-person'};
    incoming['webexlite']!['unowned-draft'] = 'retained';
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(repository.accounts.single.userId, 'saved-person');
    expect(repository.state.activeUid, repository.accounts.single.uid);
    expect(coordinator.currentContext!.account.userId, 'saved-person');
    expect(
        coordinator.currentContext!.api.token!.accessToken, 'legacy-fixture');
    expect(verifications, 0);
    expect(settings.get('Token'), isNull);
    expect(legacy['webexlite']!.get('unowned-draft'), 'retained');
    expect(
        (await storage.open(fixture.uidB)).boxes['messages']!.isEmpty, isTrue);
    expect(
        coordinator.currentContext!.storage.boxes['messages']!.isEmpty, isTrue);
  });

  test(
      'v1 token without saved person stays preserved and does not fabricate identity',
      () async {
    final incoming = {
      for (final name in fixture.legacyNames) name: <dynamic, dynamic>{}
    };
    final saved = Token(
            accessToken: 'legacy-no-person',
            refreshToken: 'refresh',
            expiresIn: DateTime.utc(2035))
        .toJson();
    incoming['settings']!['Token'] = saved;
    incoming['messages']!['unbound'] = 'retained';
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(coordinator.accounts, isEmpty);
    expect(coordinator.currentContext, isNull);
    expect(coordinator.legacyMode, isTrue);
    expect(settings.get('Token'), saved);
    expect(legacy['messages']!.get('unbound'), 'retained');
    expect(control.get('pending'), isNull);
    expect(verifications, 0);
  });
}
