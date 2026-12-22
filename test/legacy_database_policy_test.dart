import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/services/legacy_account_migration.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/services/recovery_profiles.dart';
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
  Future<void> signOut() async => token = null;
  @override
  void setToken(Token value) => token = value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final key = List<int>.filled(32, 7);
  const exporter = DatabaseBackupExporter();
  final legacySnapshot = {
    for (final name in DatabaseBackupV2.legacyNames)
      name: <dynamic, dynamic>{'retained': name},
  };

  setUp(() async {
    root = await Directory.systemTemp.createTemp('legacy-database-policy-');
    Hive.init(root.path);
  });

  tearDown(() async {
    useLegacyDatabases = false;
    await app.accountCoordinator?.close();
    app.accountCoordinator = null;
    app.activeWebexApi.value = null;
    app.settingsDatabase = null;
    app.accountsDatabase = null;
    app.restoreControlDatabase = null;
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('canonical startup and V2 restore leave unscoped stores untouched',
      () async {
    expect(useLegacyDatabases, isFalse);
    final source = fixture.accountSnapshot();
    final settings = await Hive.openBox<dynamic>('settings');
    await settings.putAll({
      ...source['settings']!,
      'Token': {'accessToken': 'obsolete'},
      'legacyAccountHandoff': {'uid': fixture.uidB},
      LegacyAccountMigration.importCompatibilityKey: true,
    });
    await settings.close();
    final control = await Hive.openBox<dynamic>('restore_control');
    await control.put('clear_downloaded_chat_cache_v1', 'legacy');
    await control.close();
    Future<Box<dynamic>> openCatalog() =>
        Hive.openBox<dynamic>('accounts', encryptionCipher: HiveAesCipher(key));
    final catalog = await openCatalog();
    await catalog.putAll(source['accounts']!);
    await catalog.close();

    // Invalid journals would fail loudly if a fallback tried to open them.
    final legacyNames = {...DatabaseBackupV2.legacyNames, 'rooms_inbox'}
      ..remove('settings');
    const sentinel = [255, 0, 1, 42];
    for (final name in legacyNames) {
      await File('${root.path}/$name.hive').writeAsBytes(sentinel);
    }

    var opens = 0;
    var verifications = 0;
    await app.openStartupDatabases(
        directory: root.path,
        catalogOpener: openCatalog,
        legacyBoxOpener: (_) async {
          opens++;
          throw StateError('Unexpected legacy open');
        });
    await app.initializeAccountServices(
        verifyCandidate: (_) async {
          verifications++;
          throw StateError('Unexpected credential verification');
        },
        sessionFactory: (_) => WebexServiceSession(createApi: _Api.new));
    final coordinator = app.accountCoordinator!;
    expect(coordinator.activeUid, fixture.uidA);
    expect(coordinator.currentContext?.uid, fixture.uidA);
    expect(coordinator.migrateLegacy, isNull);
    expect(coordinator.captureLegacyHandoff, isNull);
    expect(app.settingsDatabase!.get('Token'), {'accessToken': 'obsolete'});

    final backup = AppDatabaseBackup();
    final userName = AccountStorage.namespace(fixture.uidA, 'currentuser');
    final draftsName = AccountStorage.namespace(fixture.uidA, 'drafts');
    expect(backup.canImport, isTrue);
    final archived = backup.inspectBackup(await backup.exportBackup());
    expect(
        archived['accounts']!.keys, containsAll([fixture.uidA, fixture.uidB]));
    for (final name in DatabaseBackupV2.legacyNames) {
      expect(archived['quarantine_$name'], isEmpty);
    }

    final previousSettings = app.settingsDatabase!.toMap();
    final previousCatalog = app.accountsDatabase!.toMap();
    final previousControl = app.restoreControlDatabase!.toMap();
    final previousContext = coordinator.currentContext;
    expect(() => backup.inspectBackup(exporter.encode(legacySnapshot)),
        throwsFormatException);
    await expectLater(
        backup.restoreBackup(legacySnapshot), throwsFormatException);
    expect(app.settingsDatabase!.toMap(), previousSettings);
    expect(app.accountsDatabase!.toMap(), previousCatalog);
    expect(app.restoreControlDatabase!.toMap(), previousControl);
    expect(coordinator.currentContext, same(previousContext));

    archived[userName]!['me'] = {'id': 'person-${fixture.uidA}'};
    archived[draftsName]!['synthetic-room'] = {'version': 1, 'text': 'Draft'};
    archived['quarantine_currentuser']!['me'] = {'id': 'unscoped'};
    archived['quarantine_settings']!['old-setting'] = true;
    await backup.restoreBackup(archived);
    expect(coordinator.currentContext!.uid, fixture.uidA);
    expect(app.settingsDatabase!.get('Token'), previousSettings['Token']);
    expect(app.currentUserDatabase!.get('me'), archived[userName]!['me']);
    expect(app.currentUserDatabase!.name, userName);
    final exported = backup.inspectBackup(await backup.exportBackup());
    expect(exported[draftsName], archived[draftsName]);
    expect(exported['quarantine_currentuser'], isEmpty);
    expect(exported['quarantine_settings'], isEmpty);
    await expectLater(app.openLegacyBackupBoxes(), throwsStateError);
    expect(opens, 0);
    expect(verifications, 0);
    for (final name in legacyNames) {
      expect(Hive.isBoxOpen(name), isFalse, reason: name);
      expect(await File('${root.path}/$name.hive').readAsBytes(), sentinel,
          reason: name);
    }
  });

  test('enabled startup opens legacy identity and runs credential migration',
      () async {
    useLegacyDatabases = true;
    final settings = await Hive.openBox<dynamic>('settings');
    final token = Token(
      accessToken: 'synthetic-legacy',
      refreshToken: 'synthetic-refresh',
      expiresIn: DateTime.utc(2035),
    );
    await settings.put('Token', token.toJson());
    await settings.close();
    final opened = <String>[];
    final verified = <String>[];
    await app.openStartupDatabases(
      directory: root.path,
      catalogOpener: () => Hive.openBox<dynamic>('accounts'),
      legacyBoxOpener: (name) {
        opened.add(name);
        return Hive.openBox<dynamic>(name);
      },
    );
    await app.initializeAccountServices(
      verifyCandidate: (candidate) async {
        verified.add(candidate.accessToken);
        return VerifiedAccount(token: candidate, userId: 'legacy-user');
      },
      sessionFactory: (_) => WebexServiceSession(createApi: _Api.new),
    );
    expect(opened, ['currentuser']);
    expect(verified, ['synthetic-legacy']);
    expect(
        app.accountCoordinator!.currentContext!.account.userId, 'legacy-user');
    expect(app.settingsDatabase!.get('Token'), isNull);
  });

  test('recovery rejects disabled legacy ZIPs and stages only canonical stores',
      () async {
    final bytes = exporter.encode(legacySnapshot);
    expect(() => RecoveryBackupPreview.inspect(bytes), throwsFormatException);
    useLegacyDatabases = true;
    final oldPreview = RecoveryBackupPreview.inspect(bytes);
    expect(oldPreview.canonical, isFalse);
    useLegacyDatabases = false;
    await expectLater(oldPreview.apply(root.path, catalogKey: (_) async => key),
        throwsFormatException);
    expect(await root.list().toList(), isEmpty);

    final source = fixture.accountSnapshot();
    source['quarantine_currentuser']!['me'] = {'id': 'unscoped'};
    source['quarantine_rooms']!['old'] = 'unscoped';
    source['quarantine_settings']!['old-setting'] = true;
    source[AccountStorage.namespace(fixture.uidA, 'currentuser')]!['me'] = {
      'id': 'canonical'
    };
    final preview = RecoveryBackupPreview.inspect(exporter.encode(source));
    await preview.apply(root.path, catalogKey: (_) async => key);
    final staged = await resolveRecoveryProfile(root.path);
    expect(staged, isNot(root.path));
    final names = await Directory(staged)
        .list()
        .map((file) => file.uri.pathSegments.last)
        .toList();
    expect(
        names,
        containsAll([
          'settings.hive',
          'accounts.hive',
          '${AccountStorage.namespace(fixture.uidA, 'currentuser')}.hive',
        ]));
    expect(names.any((name) => name.startsWith('currentuser.')), isFalse);
    expect(names.any((name) => name.startsWith('rooms.')), isFalse);
    final settings = await Hive.openBox<dynamic>('settings', path: staged);
    expect(
        settings.containsKey(DatabaseBackupV2.quarantineSettingsKey), isFalse);
  });
}
