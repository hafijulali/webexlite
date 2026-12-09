@TestOn('vm')
library;

import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/dart.dart' show DartSha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/chat_sections.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/core/services/history_segments.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/history_storage_limits.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/services/database_backup_import.dart';
import 'package:webexlite/core/services/legacy_account_migration.dart';
import 'package:webexlite/core/services/message_drafts.dart';
import 'package:webexlite/core/services/unread_room_snapshots.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;

import 'account_backup_codec_test.dart' as fixture;

class _Api extends Fake implements WebexApis {
  _Api(this.token);
  @override
  Token? token;
  int connections = 0;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  @override
  Future<void> connectMercury() async {
    connections++;
  }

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
      Map<String, BoxBase<dynamic>> boxes,
      {required String settingsBoxName,
      required String catalogBoxName,
      Map<String, Map<dynamic, dynamic>> historyOriginals = const {},
      void Function()? checkAuthority,
      void Function()? beforePublish}) async {
    entered.complete();
    await release.future;
    await super.restoreAll(snapshot, boxes,
        settingsBoxName: settingsBoxName,
        catalogBoxName: catalogBoxName,
        historyOriginals: historyOriginals,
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
          Map<String, BoxBase<dynamic>> boxes,
          {required String settingsBoxName,
          required String catalogBoxName,
          Map<String, Map<dynamic, dynamic>> historyOriginals = const {},
          void Function()? checkAuthority,
          void Function()? beforePublish}) =>
      super.restoreAll(
          snapshot,
          {
            ...boxes,
            AccountStorage.namespace(fixture.uidA, 'messages'): _FailingBox(
                (boxes[AccountStorage.namespace(fixture.uidA, 'messages')]!
                    as Box<dynamic>),
                always: always),
          },
          settingsBoxName: settingsBoxName,
          catalogBoxName: catalogBoxName,
          historyOriginals: historyOriginals,
          checkAuthority: checkAuthority,
          beforePublish: beforePublish);
}

class _UnchangedSegmentCheckpoint implements SegmentedHistoryCheckpoint {
  final releaseRequests = <bool>[];

  @override
  Future<void> rollback(bool Function() isCurrent) async {
    fail('Unchanged namespace must not be rolled back.');
  }

  @override
  Future<void> release({required bool reclaim}) async {
    releaseRequests.add(reclaim);
    throw StateError('Synthetic optional reclamation failure');
  }
}

class _FailingSegment extends Fake implements SegmentedHistoryBox {
  _FailingSegment(this.beforeFailure);
  final Future<void> Function() beforeFailure;
  final checkpoint = _UnchangedSegmentCheckpoint();
  int attempts = 0;

  @override
  bool get isOpen => true;

  @override
  bool get lazy => true;

  @override
  Future<SegmentedHistoryCheckpoint> captureRestoreRollback() async =>
      checkpoint;

  @override
  Future<void> publish(Map<dynamic, dynamic> values,
      {bool replace = false, bool Function()? isCurrent}) async {
    attempts++;
    expect(replace, isTrue);
    expect(isCurrent?.call(), isTrue);
    await beforeFailure();
    throw StateError('Synthetic failure before manifest publication');
  }
}

class _RollbackFailureCheckpoint implements SegmentedHistoryCheckpoint {
  _RollbackFailureCheckpoint(this.delegate);
  final SegmentedHistoryCheckpoint delegate;

  @override
  Future<void> rollback(bool Function() isCurrent) async {
    expect(isCurrent(), isTrue);
    throw StateError(
        'Synthetic failure restoring the original namespace index');
  }

  @override
  Future<void> release({required bool reclaim}) =>
      delegate.release(reclaim: reclaim);
}

class _RollbackFailingSegment extends Fake implements SegmentedHistoryBox {
  _RollbackFailingSegment(this.delegate);
  final SegmentedHistoryBox delegate;

  @override
  bool get isOpen => delegate.isOpen;

  @override
  bool get lazy => delegate.lazy;

  @override
  Future<SegmentedHistoryCheckpoint> captureRestoreRollback() async =>
      _RollbackFailureCheckpoint(await delegate.captureRestoreRollback());

  @override
  Future<void> publish(Map<dynamic, dynamic> values,
          {bool replace = false, bool Function()? isCurrent}) =>
      delegate.publish(values, replace: replace, isCurrent: isCurrent);
}

class _SegmentRestoreFailure extends DatabaseBackupImporter {
  _SegmentRestoreFailure(this.beforeFailure,
      {this.failMessagesRollback = false});
  final Future<void> Function(SegmentedHistoryBox) beforeFailure;
  final bool failMessagesRollback;
  late final _FailingSegment failing;

  @override
  Future<void> restoreAll(Map<String, Map<dynamic, dynamic>> snapshot,
      Map<String, BoxBase<dynamic>> boxes,
      {required String settingsBoxName,
      required String catalogBoxName,
      Map<String, Map<dynamic, dynamic>> historyOriginals = const {},
      void Function()? checkAuthority,
      void Function()? beforePublish}) {
    final messagesName = AccountStorage.namespace(fixture.uidA, 'messages');
    final messages = boxes[messagesName] as SegmentedHistoryBox;
    failing = _FailingSegment(() => beforeFailure(messages));
    return super.restoreAll(
        snapshot,
        {
          ...boxes,
          AccountStorage.namespace(fixture.uidA, 'calls'): failing,
          if (failMessagesRollback)
            messagesName: _RollbackFailingSegment(messages),
        },
        settingsBoxName: settingsBoxName,
        catalogBoxName: catalogBoxName,
        historyOriginals: historyOriginals,
        checkAuthority: checkAuthority,
        beforePublish: beforePublish);
  }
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
        verifyCandidate: (candidate) async {
          verifications++;
          throw StateError('offline');
        },
        migrateLegacy: LegacyAccountMigration(
                repository: repository, storage: storage, legacyBoxes: legacy)
            .run,
        captureLegacyHandoff: LegacyAccountMigration(
                repository: repository, storage: storage, legacyBoxes: legacy)
            .captureHandoff,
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

  Future<void> reopenSavedStores({
    HistoryStorage? historyStorage,
    bool initializeSession = true,
  }) async {
    await coordinator.close();
    await Hive.close();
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
    storage = AccountStorage(historyStorage: historyStorage);
    coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async {
          verifications++;
          throw StateError('offline');
        },
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (token) => _Api(token)),
        cancelPendingOAuth: () async => cancellations++);
    if (initializeSession) await coordinator.initialize();
    app.accountCoordinator = coordinator;
    app.accountsDatabase = catalog;
    app.settingsDatabase = settings;
    app.restoreControlDatabase = control;
    app.legacyDatabaseBoxes
      ..clear()
      ..addAll(legacy);
  }

  test(
      'all two-account stores survive ZIP replacement, disk reopen and switching',
      () async {
    const deviceSettings = <String, Object>{
      'AppTheme': 'Dark',
      'LandingPage': 2,
      'Material3': false,
      'FontSize': 13.5,
      'MaxItems': 37,
      'MessageOverlay': false,
      'Subtitle': true,
      'CacheExpiryTime': 12345,
      'app_update_automatic_checks': false,
      'app_update_automatic_downloads': false,
    };
    expect(deviceSettings.keys.toSet(), DatabaseBackupV2.devicePreferenceKeys);
    await settings.putAll(deviceSettings);
    await settings.put('oauth_pending_login', {'state': 'synthetic-ephemeral'});
    await settings.put('code_verifier', 'synthetic-ephemeral-verifier');
    await settings
        .put('unowned-local-note', {'text': 'Retained in quarantine'});
    final drafts = MessageDrafts();
    addTearDown(() async {
      drafts.detach();
      await drafts.drain;
    });
    for (final uid in [fixture.uidA, fixture.uidB]) {
      final stores = await storage.open(uid);
      expect(stores.boxes.keys.toSet(), AccountStorage.logicalNames);
      for (final entry in stores.boxes.entries) {
        await entry.value.put('retention-probe', {
          'owner': uid,
          'store': entry.key,
          'nested': {
            'values': [0, 1.5, false, null, 'Synthetic fixture']
          },
          'bytes': Uint8List.fromList([0, 7, 255]),
        });
        await entry.value.put(7, ['numeric key', uid, entry.key]);
      }
      final room = Room(
          id: 'retention-room-$uid',
          title: 'Synthetic $uid',
          type: 'group',
          creatorId: 'synthetic-person',
          created: '2026-12-01T00:00:00Z');
      await stores.boxes['favorites']!.put(room.id, room.toJson());
      await stores.preferences.put(ChatSections.storageKey, {
        'retained': {
          'name': 'Saved section $uid',
          'rooms': {room.id: room.toJson()},
          'incarnation': 'synthetic-$uid'
        }
      });
      drafts
          .bind(accountUid: uid, box: stores.boxes['drafts']!)
          .write(DraftTarget(room.id), {'text': 'Unsent room draft $uid'});
      drafts.bind(accountUid: uid, box: stores.boxes['drafts']!).write(
          DraftTarget(room.id, parentId: 'synthetic-parent'),
          {'text': 'Unsent thread draft $uid'});
    }
    await drafts.drain;
    drafts.detach();
    final zip = await AppDatabaseBackup().exportBackup();
    final archived = AppDatabaseBackup().inspectBackup(zip);
    for (final uid in [fixture.uidA, fixture.uidB]) {
      for (final name in AccountStorage.logicalNames) {
        expect(
            archived[AccountStorage.namespace(uid, name)]!['retention-probe'],
            containsPair('owner', uid));
      }
      final stores = await storage.open(uid);
      for (final box in stores.boxes.values) {
        await box.clear();
        await box.put('replace-me', 'post-backup mutation');
      }
    }
    await settings.put('AppTheme', 'Light');
    await AppDatabaseBackup().restoreBackup(archived);
    expect(settings.get('oauth_pending_login'), isNull);
    expect(settings.get('code_verifier'), isNull);
    for (final entry in deviceSettings.entries) {
      expect(settings.get(entry.key), entry.value, reason: entry.key);
    }
    expect(settings.get(DatabaseBackupV2.quarantineSettingsKey),
        archived['quarantine_settings']);
    for (final uid in [fixture.uidA, fixture.uidB]) {
      final before =
          Map<dynamic, dynamic>.from(archived['accounts']![uid] as Map);
      final after = Map<dynamic, dynamic>.from(repository.get(uid)!.toMap());
      for (final key in ['credentialRevision', 'notificationEpoch']) {
        expect(after.remove(key), greaterThan(before.remove(key) as int),
            reason: key);
      }
      expect(after, before,
          reason: 'Catalog identity and complete credentials for $uid');
    }
    final restoredCatalog = repository.snapshotRecords();
    final restoredSettings = settings.toMap();
    await reopenSavedStores();
    expect(repository.snapshotRecords(), restoredCatalog);
    expect(settings.toMap(), restoredSettings);
    expect(repository.state.activeUid, fixture.uidA);
    for (final uid in [fixture.uidA, fixture.uidB, fixture.uidA]) {
      await coordinator.switchTo(uid);
      final context = coordinator.currentContext!;
      expect(context.uid, uid);
      expect(context.api.token!.toJson(),
          (archived['accounts']![uid] as Map)['token']);
      for (final entry in context.storage.boxes.entries) {
        expect(entry.value.toMap(),
            archived[AccountStorage.namespace(uid, entry.key)],
            reason: 'Full persisted $uid/${entry.key}');
      }
      final roomId = 'retention-room-$uid';
      expect(
          Room.fromJson(Map<String, dynamic>.from(
                  context.storage.boxes['favorites']!.get(roomId) as Map))
              .id,
          roomId);
      final previousPreferences = app.accountPreferencesDatabase;
      try {
        app.accountPreferencesDatabase = context.storage.preferences;
        expect(
            ChatSections.capture().sections.single.name, 'Saved section $uid');
        expect(ChatSections.capture().sections.single.rooms.single.id, roomId);
      } finally {
        app.accountPreferencesDatabase = previousPreferences;
      }
      final lease =
          drafts.bind(accountUid: uid, box: context.storage.boxes['drafts']!);
      expect(lease.read(DraftTarget(roomId))!.snapshot['text'],
          'Unsent room draft $uid');
      expect(
          lease
              .read(DraftTarget(roomId, parentId: 'synthetic-parent'))!
              .snapshot['text'],
          'Unsent thread draft $uid');
      drafts.detach();
    }
    final reexported = AppDatabaseBackup()
        .inspectBackup(await AppDatabaseBackup().exportBackup());
    for (final uid in [fixture.uidA, fixture.uidB]) {
      for (final name in AccountStorage.logicalNames) {
        final namespace = AccountStorage.namespace(uid, name);
        expect(reexported[namespace], archived[namespace], reason: namespace);
      }
    }
    expect(verifications, 0,
        reason: 'Synthetic saved sessions never need an online request');
  });

  test(
      'disabled automatic update preferences survive ZIP restore and disk reopen as active settings',
      () async {
    const preferences = {
      'app_update_automatic_checks': false,
      'app_update_automatic_downloads': false
    };
    await settings.putAll(preferences);
    final snapshot = AppDatabaseBackup()
        .inspectBackup(await AppDatabaseBackup().exportBackup());
    await settings.putAll({for (final key in preferences.keys) key: true});
    await AppDatabaseBackup().restoreBackup(snapshot);
    await reopenSavedStores();
    for (final entry in preferences.entries) {
      expect(settings.get(entry.key), entry.value,
          reason:
              '${entry.key} must be an active setting, not only quarantined');
    }
  });

  test(
      'export promotes retained old update preferences without changing live stores',
      () async {
    final retained = {
      'app_update_automatic_checks': false,
      'app_update_automatic_downloads': false,
      'retained-note': 'Synthetic note'
    };
    await settings.put(DatabaseBackupV2.quarantineSettingsKey, retained);
    final before = settings.toMap();
    final decoded = AppDatabaseBackup()
        .inspectBackup(await AppDatabaseBackup().exportBackup());
    expect(decoded['settings']!['app_update_automatic_checks'], isFalse);
    expect(decoded['settings']!['app_update_automatic_downloads'], isFalse);
    expect(decoded['quarantine_settings'], {'retained-note': 'Synthetic note'});
    expect(settings.toMap(), before,
        reason: 'Export must not mutate live preferences');
  });

  test(
      'active update preferences override stale retained old preference values on export',
      () async {
    await settings.put(DatabaseBackupV2.quarantineSettingsKey, {
      'app_update_automatic_checks': false,
      'app_update_automatic_downloads': true,
      'retained-note': 'Synthetic note',
    });
    await settings.putAll({
      'app_update_automatic_checks': true,
      'app_update_automatic_downloads': false
    });
    final before = settings.toMap();
    final decoded = AppDatabaseBackup()
        .inspectBackup(await AppDatabaseBackup().exportBackup());
    expect(decoded['settings']!['app_update_automatic_checks'], isTrue);
    expect(decoded['settings']!['app_update_automatic_downloads'], isFalse);
    expect(decoded['quarantine_settings'], {'retained-note': 'Synthetic note'});
    expect(settings.toMap(), before);
  });

  test(
      'native segmented stores round trip through the existing portable format',
      () async {
    const historyNames = {
      'rooms',
      'messages',
      'people',
      'calls',
      'meetings',
      'search',
      'webexlite',
    };
    final oldJournals = <String, Uint8List>{};
    for (final uid in [fixture.uidA, fixture.uidB]) {
      final opened = await storage.open(uid);
      for (final logical in historyNames) {
        final legacy = opened.boxes[logical]!;
        await legacy.putAll({
          'legacy-row': {'owner': uid, 'store': logical},
          'masked-row': 'retained in the old journal',
        });
        await legacy.flush();
        oldJournals[legacy.path!] = await File(legacy.path!).readAsBytes();
      }
    }

    final native = HistoryStorage(directory.path, segmentRecords: true);
    await reopenSavedStores(historyStorage: native);
    for (final uid in [fixture.uidA, fixture.uidB]) {
      for (final logical in historyNames) {
        final cache = native.scope(AccountStorage.namespace(uid, logical),
            isCurrent: () => true);
        expect(
            await cache.read('legacy-row'), {'owner': uid, 'store': logical});
        await cache.putAll({
          'new-row': {
            'owner': uid,
            'store': logical,
            'bytes': Uint8List.fromList([0, 7, 255]),
          },
        });
        await cache.delete('masked-row');
      }
      final boxes = await storage.openAll(uid);
      await boxes['messages']!.putAll({
        7: ['numeric history key', uid],
        'null-history-value': null,
      });
    }

    final backup = AppDatabaseBackup();
    final zip = await backup.exportBackup();
    final portable = backup.inspectBackup(zip);
    expect(fixture.envelope(zip)['version'], 2);
    for (final uid in [fixture.uidA, fixture.uidB]) {
      for (final logical in historyNames) {
        final values = portable[AccountStorage.namespace(uid, logical)]!;
        expect(values['legacy-row'], {'owner': uid, 'store': logical});
        expect(values['new-row'], {
          'owner': uid,
          'store': logical,
          'bytes': Uint8List.fromList([0, 7, 255]),
        });
        expect(values.containsKey('masked-row'), isFalse);
        final cache = native.scope(AccountStorage.namespace(uid, logical),
            isCurrent: () => true);
        await cache.putAll({'after-export': true});
      }
      final values = portable[AccountStorage.namespace(uid, 'messages')]!;
      expect(values[7], ['numeric history key', uid]);
      expect(values.containsKey('null-history-value'), isTrue);
    }

    await backup.restoreBackup(portable);
    for (final entry in oldJournals.entries) {
      expect(await File(entry.key).readAsBytes(), entry.value,
          reason: 'A segmented restore keeps the old journal intact.');
    }

    final restarted = HistoryStorage(directory.path, segmentRecords: true);
    await reopenSavedStores(historyStorage: restarted);
    final ownerA = coordinator.currentContext!;
    final previousAccount = restarted.scope(
        AccountStorage.namespace(fixture.uidA, 'messages'),
        isCurrent: () => identical(ownerA, coordinator.currentContext));
    expect(
        (await previousAccount.read('new-row') as Map)['owner'], fixture.uidA);
    await coordinator.switchTo(fixture.uidB);
    expect(coordinator.currentContext!.uid, fixture.uidB);
    expect(await previousAccount.read('new-row'), isNull);
    final restored = await storage.openAll(fixture.uidB);
    for (final logical in historyNames) {
      expect(await HistorySnapshotBudget().read(restored[logical]!),
          portable[AccountStorage.namespace(fixture.uidB, logical)]);
    }

    // The same archive stays readable through unsegmented Hive, which is also
    // the compatibility path used on web.
    await reopenSavedStores(historyStorage: HistoryStorage(directory.path));
    await AppDatabaseBackup().restoreBackup(portable);
    for (final uid in [fixture.uidA, fixture.uidB]) {
      final restored = await storage.openAll(uid);
      for (final logical in historyNames) {
        expect(await HistorySnapshotBudget().read(restored[logical]!),
            portable[AccountStorage.namespace(uid, logical)]);
      }
    }
  });

  test('restore rolls back disjoint history at the namespace disk cap',
      () async {
    final messages = AccountStorage.namespace(fixture.uidA, 'messages');
    final legacy = Hive.box<dynamic>(messages);
    await legacy.flush();
    final journal = File(legacy.path!);
    final originalJournal = await journal.readAsBytes();

    final history = HistoryStorage(directory.path, segmentRecords: true);
    await reopenSavedStores(historyStorage: history);
    await history.scope(messages, isCurrent: () => true).putAll({
      'segment-before-restore': 'original',
    });
    final incoming = fixture.accountSnapshot();
    incoming[messages] = {'incoming-only': 'replacement'};
    File? capFiller;
    var fillerLength = 0;
    final importer = _SegmentRestoreFailure((published) async {
      expect(await published.logicalKeys(), ['incoming-only']);
      expect(await published.get('incoming-only'), 'replacement');
      final namespace = Directory(published.path!);
      var segmentBytes = 0;
      await for (final entity in namespace.list()) {
        if (entity is File &&
            (entity.path.endsWith('.hive') || entity.path.endsWith('.hivec'))) {
          segmentBytes += await entity.length();
        }
      }
      final filler = File('${namespace.path}/restore-fault.hive');
      final handle = await filler.open(mode: FileMode.write);
      try {
        await handle.writeFrom([0xfe, 0xed]);
        await handle.truncate(historyFileBytes - segmentBytes);
      } finally {
        await handle.close();
      }
      fillerLength = await filler.length();
      expect(fillerLength + segmentBytes, historyFileBytes);
      capFiller = filler;
    });
    await expectLater(
        AppDatabaseBackup(importer: importer).restoreBackup(incoming),
        throwsA(isA<DatabaseRestoreFailure>()
            .having((error) => error.rolledBack, 'verified rollback', isTrue)));
    expect(importer.failing.attempts, 1);
    expect(importer.failing.checkpoint.releaseRequests, [true]);
    expect(capFiller, isNotNull,
        reason: 'The later failure must occur after the disk cap is reached.');
    expect(await capFiller!.length(), fillerLength);
    expect(await capFiller!.openRead(0, 2).expand((chunk) => chunk).toList(),
        [0xfe, 0xed]);
    expect(control.get('pending'), isNull);
    expect(await journal.readAsBytes(), originalJournal);

    await reopenSavedStores(
        historyStorage: HistoryStorage(directory.path, segmentRecords: true));
    final stores = await storage.openAll(fixture.uidA);
    final messagesStore = stores['messages']! as SegmentedHistoryBox;
    expect(await messagesStore.logicalKeys(includeLegacy: false),
        ['segment-before-restore']);
    expect(await messagesStore.exists('incoming-only'), isFalse);
    expect(await HistorySnapshotBudget().read(messagesStore), {
      'owner': fixture.uidA,
      'segment-before-restore': 'original',
    });
  });

  test(
      'a fenced re-import recovers an overlapping key with both banks occupied',
      () async {
    final messages = AccountStorage.namespace(fixture.uidA, 'messages');
    const key = 'overlapping-history-key';
    final legacyBox = Hive.box<dynamic>(messages);
    await legacyBox.flush();
    final journal = File(legacyBox.path!);
    final journalBytes = await journal.readAsBytes();
    final history = HistoryStorage(directory.path, segmentRecords: true);
    await reopenSavedStores(historyStorage: history);

    final store = await history.openLogical(messages) as SegmentedHistoryBox;
    await store.publish({key: 'original segment'});
    final namespace = Directory(store.path!);
    final originalBank = await namespace
        .list()
        .where((entry) => entry is File && entry.path.endsWith('.hive'))
        .cast<File>()
        .single;
    final originalBytes = await originalBank.readAsBytes();
    final unrelated = File('${namespace.path}/operator-note.hive');
    final unrelatedBytes = Uint8List.fromList([0xf0, 0x0d, 1]);
    await unrelated.writeAsBytes(unrelatedBytes, flush: true);

    final interrupted = fixture.accountSnapshot();
    interrupted[messages] = {key: 'interrupted segment'};
    final importer = _SegmentRestoreFailure((published) async {
      expect(await published.get(key), 'interrupted segment');
    }, failMessagesRollback: true);
    await expectLater(
        AppDatabaseBackup(importer: importer).restoreBackup(interrupted),
        throwsA(isA<DatabaseRestoreFailure>().having(
            (error) => error.rolledBack, 'incomplete rollback', isFalse)));
    expect(importer.failing.attempts, 1);
    expect(importer.failing.checkpoint.releaseRequests, [false]);
    expect(control.get('pending'), isNotNull);
    List<String> bankPaths() => namespace
        .listSync()
        .where((entry) =>
            entry is File &&
            entry.path.endsWith('.hive') &&
            entry.path != unrelated.path)
        .map((entry) => entry.path)
        .toList();
    expect(bankPaths(), hasLength(2));
    expect(await originalBank.readAsBytes(), originalBytes);
    expect(await unrelated.readAsBytes(), unrelatedBytes);
    expect(await journal.readAsBytes(), journalBytes);
    expect(await store.get(key), 'interrupted segment');

    final restarted = HistoryStorage(directory.path, segmentRecords: true);
    await reopenSavedStores(
        historyStorage: restarted, initializeSession: false);
    expect(control.get('pending'), isNotNull);
    expect(coordinator.currentContext, isNull);
    await expectLater(AppDatabaseBackup().exportBackup(), throwsStateError);
    final reopened =
        await restarted.openLogical(messages) as SegmentedHistoryBox;
    expect(await reopened.get(key), 'interrupted segment');
    expect(await originalBank.readAsBytes(), originalBytes);
    expect(bankPaths(), hasLength(2));

    final recovery = fixture.accountSnapshot();
    recovery[messages] = {key: 'verified recovery segment'};
    await AppDatabaseBackup().restoreBackup(recovery);
    final recovered = HistoryStorage(directory.path, segmentRecords: true);
    await reopenSavedStores(historyStorage: recovered);
    final committed =
        await recovered.openLogical(messages) as SegmentedHistoryBox;
    expect(control.get('pending'), isNull);
    expect(coordinator.currentContext?.uid, fixture.uidA);
    expect(await committed.get(key), 'verified recovery segment');
    expect(await originalBank.readAsBytes(), originalBytes);
    expect(await committed.exists('owner'), isFalse);
    expect(await journal.readAsBytes(), journalBytes);
    expect(await unrelated.readAsBytes(), unrelatedBytes);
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

  test('export fails closed when a local unread pointer cannot be read',
      () async {
    const privateKey = 'local-unread-v3:unavailable';
    final inactive = (await storage.open(fixture.uidB)).preferences;
    final header = {'roomId': 'synthetic-room', 'revision': 'missing'};
    await inactive.put(privateKey, header);

    await expectLater(
        AppDatabaseBackup().exportBackup(), throwsFormatException);
    expect(inactive.get(privateKey), header);
    expect(coordinator.activeUid, fixture.uidA);
  });

  test('unread room sidecars round trip as portable exact-version records',
      () async {
    final history = HistoryStorage(directory.path);
    await reopenSavedStores(historyStorage: history);
    final owner = repository.get(fixture.uidB)!;
    final preferencesName = AccountStorage.namespace(owner.uid, 'preferences');
    final preferences = (await storage.open(owner.uid)).preferences;
    const roomId = 'synthetic-unread-room';
    const messageId = 'synthetic-unread-message';
    const created = '2026-12-01T00:00:00.000Z';
    const updated = '2026-12-01T00:01:00.000Z';
    String digest(String value) =>
        base64UrlEncode(const DartSha256().hashSync(utf8.encode(value)).bytes);
    final suffix = '${digest(owner.userId)}:${digest(roomId)}';
    final localKey = '${UnreadRoomSnapshots.metadataPrefix}$suffix';
    final portableKey = 'local-unread-v2:$suffix';
    final version = DateTime.parse(updated).microsecondsSinceEpoch;
    final original = <String, dynamic>{
      'version': 2,
      'roomId': roomId,
      'activity': created,
      'checked': 0,
      'read': 0,
      'incoming': 0,
      'seen': <String, int>{},
      'unread': <String, dynamic>{},
    };
    final payload = <String, dynamic>{
      ...original,
      'activity': updated,
      'incoming': version,
      'seen': <String, int>{messageId: version},
      'unread': {
        messageId: {
          'id': messageId,
          'roomId': roomId,
          'roomType': 'group',
          'personId': 'synthetic-colleague',
          'created': created,
          'updated': updated,
          'text': 'Synthetic exact-version preview',
        },
      },
    };
    await preferences.put(portableKey, original);
    await UnreadRoomSnapshots(history).publish(preferences, localKey, payload,
        hasUnread: true, isCurrent: () => true);
    final header = preferences.get(localKey);
    expect(header, isNotNull);

    final backup = AppDatabaseBackup();
    final archived = backup.inspectBackup(await backup.exportBackup());
    expect(archived[preferencesName]![portableKey], payload);
    expect(archived[preferencesName]!.containsKey(localKey), isFalse);
    expect(
        archived[AccountStorage.namespace(fixture.uidA, 'preferences')]!
            .containsKey(portableKey),
        isFalse);
    expect(preferences.get(localKey), header);
    expect(preferences.get(portableKey), original);

    await backup.restoreBackup(archived);
    await reopenSavedStores(historyStorage: HistoryStorage(directory.path));
    final restored = (await storage.open(owner.uid)).preferences;
    expect(restored.containsKey(localKey), isFalse);
    expect(restored.get(portableKey), payload);
    expect(control.get('pending'), isNull);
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
      'restore revokes notification epochs from both snapshot and current state',
      () async {
    final incoming = fixture.accountSnapshot();
    (incoming['accounts']![fixture.uidA] as Map)['notificationEpoch'] = 7;
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(repository.get(fixture.uidA)!.notificationEpoch, 8);
    await AppDatabaseBackup().restoreBackup(incoming);
    expect(repository.get(fixture.uidA)!.notificationEpoch, 9);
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

  test(
      'v1 replacement retains saved identity and original caches without preflight',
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
    incoming['messages']!['cached'] = 'original-cache';
    final services = WebexServiceSession(createApi: (token) => _Api(token));
    addTearDown(() => services.update(null));
    await AppDatabaseBackup(services: services).restoreBackup(incoming);
    expect(repository.accounts, isEmpty);
    expect(repository.state.activeUid, isNull);
    expect(coordinator.currentContext, isNull);
    expect(app.activeWebexApi.value?.token?.accessToken, 'legacy-fixture');
    expect(verifications, 0);
    expect(settings.get('Token'), incoming['settings']!['Token']);
    expect(app.currentUserDatabase!.get('me'), {'id': 'saved-person'});
    expect(app.messagesDatabase!.get('cached'), 'original-cache');
    expect(legacy['webexlite']!.get('unowned-draft'), 'retained');
    expect(
        (await storage.open(fixture.uidB)).boxes['messages']!.isEmpty, isTrue);
  });

  DatabaseSnapshot tokenOnlyBackup() => {
        for (final name in fixture.legacyNames) name: <dynamic, dynamic>{},
      }
        ..['settings']!['Token'] = Token(
                accessToken: 'legacy-no-person',
                refreshToken: 'refresh',
                expiresIn: DateTime.utc(2035))
            .toJson()
        ..['messages']!['unbound'] = 'retained';

  test('portable restore rejects local unread pointers before mutation',
      () async {
    const privateKey = 'local-unread-v3:forged';
    final accountPreferences =
        AccountStorage.namespace(fixture.uidA, 'preferences');
    final existing = (await storage.open(fixture.uidA)).preferences;
    final backup = AppDatabaseBackup();
    final original = existing.toMap();

    for (final (snapshot, box) in [
      (tokenOnlyBackup(), 'settings'),
      (fixture.accountSnapshot(), 'quarantine_settings'),
      (fixture.accountSnapshot(), accountPreferences),
    ]) {
      snapshot[box]![privateKey] = {'roomId': 'synthetic-room'};
      final bytes = const DatabaseBackupExporter().encode(snapshot);
      expect(() => backup.inspectBackup(bytes), throwsFormatException);
      await expectLater(backup.restoreBackup(snapshot), throwsFormatException);
      expect(existing.toMap(), original);
      expect(control.get('pending'), isNull);
      expect(coordinator.activeUid, fixture.uidA);
    }
  });

  test('rolled-back replacement reopens the exact previous legacy caches',
      () async {
    final services = WebexServiceSession(createApi: (token) => _Api(token));
    final original = tokenOnlyBackup();
    await AppDatabaseBackup(services: services).restoreBackup(original);
    final oldApi = services.current;
    await expectLater(
        AppDatabaseBackup(
                services: services, importer: _FailingImporter(always: false))
            .restoreBackup(fixture.accountSnapshot()),
        throwsA(isA<DatabaseRestoreFailure>()
            .having((error) => error.rolledBack, 'complete rollback', isTrue)));
    expect(control.get('pending'), isNull);
    expect(settings.get('Token'), original['settings']!['Token']);
    expect(app.messagesDatabase!.get('unbound'), 'retained');
    expect(services.current, isNotNull);
    expect(services.current, isNot(same(oldApi)));
    expect(app.activeWebexApi.value, same(services.current));
    expect((services.current as _Api).connections, 0);
  });

  test('preflight history budget failure resumes the unchanged legacy session',
      () async {
    await coordinator.close();
    for (final uid in [fixture.uidA, fixture.uidB]) {
      await Hive.box<dynamic>(AccountStorage.namespace(uid, 'messages'))
          .close();
    }
    storage = AccountStorage(historyStorage: HistoryStorage(directory.path));
    coordinator = AccountCoordinator(
        repository: repository,
        storage: storage,
        verifyCandidate: (_) async => throw StateError('offline'),
        migrateLegacy: LegacyAccountMigration(
                repository: repository, storage: storage, legacyBoxes: legacy)
            .run,
        sessionFactory: (_) =>
            WebexServiceSession(createApi: (token) => _Api(token)));
    await coordinator.initialize();
    app.accountCoordinator = coordinator;
    final services = WebexServiceSession(createApi: (token) => _Api(token));
    final original = tokenOnlyBackup();
    await AppDatabaseBackup(services: services).restoreBackup(original);
    final originalApi = services.current;
    final incoming = fixture.accountSnapshot();
    incoming[AccountStorage.namespace(fixture.uidA, 'messages')]!['oversized'] =
        'x' * (2 * 1024 * 1024);
    await expectLater(
        AppDatabaseBackup(services: services).restoreBackup(incoming),
        throwsFormatException);
    expect(control.get('pending'), isNull);
    expect(settings.get('Token'), original['settings']!['Token']);
    expect(app.messagesDatabase?.get('unbound'), 'retained');
    expect(services.current, isNotNull);
    expect(services.current, isNot(same(originalApi)));
    expect(app.activeWebexApi.value, same(services.current));
  });

  test('v1 token-only import opens restored caches without online identity',
      () async {
    final services = WebexServiceSession(createApi: (token) => _Api(token));
    addTearDown(() => services.update(null));
    await AppDatabaseBackup(services: services)
        .restoreBackup(tokenOnlyBackup());
    expect(verifications, 0);
    expect(coordinator.accounts, isEmpty);
    expect(coordinator.currentContext, isNull);
    expect(coordinator.legacyMode, isTrue);
    expect(app.activeWebexApi.value, same(services.current));
    expect(app.activeWebexApi.value, isNotNull);
    expect(app.messagesDatabase, same(legacy['messages']));
    expect(app.messagesDatabase!.get('unbound'), 'retained');
    expect((services.current as _Api).connections, 0);
    app.startRestoredLegacySession(services.current!);
    expect((services.current as _Api).connections, 1);
    expect(app.accountPreferencesDatabase, same(settings));
    expect(control.get('pending'), isNull);
  });

  test('restored legacy sections survive closing and reopening their storage',
      () async {
    final services = WebexServiceSession(createApi: (token) => _Api(token));
    addTearDown(() => services.update(null));
    await AppDatabaseBackup(services: services)
        .restoreBackup(tokenOnlyBackup());
    final store = ChatSections.capture();
    final id = await store.create(' Tech ');
    final room = Room(
        id: 'restored-room',
        title: 'Restored room',
        type: 'group',
        creatorId: 'person',
        created: '2026-12-01T00:00:00Z');
    await store.setRoom(id, room, included: true);
    await app.pauseServicesForDatabaseRestore(services: services);
    expect(app.accountPreferencesDatabase, isNull);
    await expectLater(store.create('Stale'), throwsStateError);
    await settings.close();
    settings = await Hive.openBox<dynamic>('settings');
    legacy['settings'] = settings;
    app.settingsDatabase = settings;
    app.legacyDatabaseBoxes['settings'] = settings;
    await app.resumeLegacyAccountServices(
        coordinator: coordinator,
        expectedCredential: settings.get('Token'),
        expectedState: repository.state,
        services: services);
    final reopened = ChatSections.capture();
    expect(reopened.sections.single.name, 'Tech');
    expect(reopened.sections.single.rooms.single.id, room.id);
    await reopened.create('Personal');
    await reopened.setRoom(id, room, included: false);
    expect(reopened.sections.first.rooms, isEmpty);
    await expectLater(store.create('Still stale'), throwsStateError);
    await coordinator.close();
    expect(app.accountPreferencesDatabase, isNull);
  });
}
