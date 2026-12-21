import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';

import 'history_storage.dart';
import '../../init.dart' as app;
import '../constants/constants.dart';
import '../accounts/accounts.dart';
import 'protected_database_box.dart';
import 'automatic_database_recovery.dart';
import 'database_backup_export.dart';
import 'database_backup_import.dart';
import 'database_restore_fence.dart';
import 'webex_service_session.dart';
import 'legacy_account_migration.dart';
import 'unread_room_snapshots.dart';

typedef DatabaseSnapshot = Map<String, Map<dynamic, dynamic>>;

abstract interface class DatabaseBackupOperations {
  bool get canImport;
  Future<Uint8List> exportBackup();
  DatabaseSnapshot inspectBackup(Uint8List bytes);
  Future<void> restoreBackup(DatabaseSnapshot snapshot);
}

/// Takes logical snapshots of the open boxes, never the documents directory or
/// live Hive files. Session credentials are deliberately part of the backup.
class AppDatabaseBackup implements DatabaseBackupOperations {
  AppDatabaseBackup(
      {WebexServiceSession? services, DatabaseBackupImporter? importer})
      : _services = services,
        _importer = importer ?? DatabaseBackupImporter();

  static bool _working = false;
  final _exporter = const DatabaseBackupExporter();
  final DatabaseBackupImporter _importer;
  final WebexServiceSession? _services;

  @override
  bool get canImport {
    if (_working || app.databaseRestoreInProgress.value) return false;
    try {
      final coordinator = app.accountCoordinator;
      if (coordinator != null) {
        if (coordinator.busy) return false;
        return coordinator.repository.accountsBox.isOpen &&
            coordinator.repository.settingsBox.isOpen;
      }
      _boxes();
      return true;
    } on StateError {
      return false;
    }
  }

  Future<Map<String, BoxBase<dynamic>>> _legacyBoxes() async {
    final boxes = await app.openLegacyBackupBoxes();
    if (boxes.length != DatabaseBackupV2.legacyNames.length ||
        !boxes.keys.every(DatabaseBackupV2.legacyNames.contains) ||
        boxes.entries.any(
            (entry) => !entry.value.isOpen || entry.value.name != entry.key)) {
      throw StateError('Retained legacy databases are not ready.');
    }
    return boxes;
  }

  DatabaseSnapshot _copy(DatabaseSnapshot snapshot) =>
      _importer.decode(_exporter.encode(snapshot));

  DatabaseSnapshot _critical(AccountCoordinator coordinator) {
    final settings = coordinator.repository.settingsBox;
    return {
      'accounts': coordinator.repository.accountsBox.toMap(),
      'settings': {
        for (final key in ['accountState', 'Token'])
          if (settings.containsKey(key)) key: settings.get(key)
      },
    };
  }

  DatabaseSnapshot _repositoryIdentity(AccountCoordinator coordinator) => {
        'accounts': coordinator.repository.snapshotRecords(),
        'settings': {'accountState': coordinator.repository.state.toMap()},
      };

  static bool _hasUnreadPointers(Map<dynamic, dynamic> values) => values.keys
      .whereType<String>()
      .any((key) => key.startsWith(UnreadRoomSnapshots.metadataPrefix));

  static bool _isAccountPreferences(String name) =>
      name.startsWith('acct_') && name.endsWith('_preferences');

  void _checkPortablePreferences(DatabaseSnapshot snapshot) {
    for (final entry in snapshot.entries) {
      if ((entry.key == 'settings' ||
              entry.key == 'quarantine_settings' ||
              _isAccountPreferences(entry.key)) &&
          _hasUnreadPointers(entry.value)) {
        throw const FormatException(
            'Portable backups cannot contain local unread room pointers.');
      }
    }
  }

  Uint8List _encodePortable(DatabaseSnapshot snapshot) {
    _checkPortablePreferences(snapshot);
    return _exporter.encode(snapshot);
  }

  Future<Map<dynamic, dynamic>> _portableNamespace(
      MapEntry<String, BoxBase<dynamic>> entry,
      HistorySnapshotBudget budget,
      UnreadRoomSnapshots? unread) async {
    final values = await budget.read(entry.value);
    if (!_isAccountPreferences(entry.key) || !_hasUnreadPointers(values)) {
      return values;
    }
    if (unread == null) {
      throw const FormatException(
          'Unread room snapshot storage is unavailable.');
    }
    return unread.portableSnapshot(entry.key, values, budget);
  }

  Future<Uint8List> _exportAccounts(AccountCoordinator coordinator) =>
      coordinator.runSnapshot(() => coordinator.repository.runExclusive(() =>
          app.runHistorySnapshot(() async {
            if (app.databaseRestoreNeedsRecovery) {
              throw StateError(
                  'An interrupted restore must be recovered before exporting.');
            }
            final legacy = await _legacyBoxes();
            final history = HistorySnapshotBudget();
            final repository = coordinator.repository;
            final globalSettings = repository.settingsBox;
            if (globalSettings.get('Token') != null &&
                repository.accounts.isNotEmpty) {
              throw StateError(
                  'Finish preparing saved sign-in before exporting all accounts.');
            }
            if (globalSettings.get('Token') != null ||
                (repository.accounts.isEmpty &&
                    globalSettings
                            .get(DatabaseBackupV2.quarantineSettingsKey) ==
                        null)) {
              for (final box in legacy.values) {
                await box.flush();
              }
              return _encodePortable({
                for (final entry in legacy.entries)
                  entry.key: await history.read(entry.value)
              });
            }
            final namespaces = <String, BoxBase<dynamic>>{};
            for (final account in repository.accounts) {
              final opened = await coordinator.storage.openAll(account.uid);
              for (final entry in opened.entries) {
                namespaces[AccountStorage.namespace(account.uid, entry.key)] =
                    entry.value;
              }
            }
            for (final box in {
              ...legacy.values,
              ...namespaces.values,
              repository.accountsBox,
              globalSettings
            }) {
              await box.flush();
            }
            final rawSettings = globalSettings.toMap();
            final retained =
                globalSettings.get(DatabaseBackupV2.quarantineSettingsKey);
            final quarantineSettings = <dynamic, dynamic>{
              if (retained is Map) ...retained,
              for (final entry in rawSettings.entries)
                if (!DatabaseBackupV2.devicePreferenceKeys
                        .contains(entry.key) &&
                    !DatabaseBackupV2.transientKeys.contains(entry.key) &&
                    !{
                      'accountState',
                      DatabaseBackupV2.quarantineSettingsKey,
                      DatabaseBackupV2.restoreIntentKey
                    }.contains(entry.key))
                  entry.key: entry.value,
            };
            final retainedUpdatePreferences = <String, bool>{};
            for (final key
                in DatabaseBackupV2.legacyQuarantinedUpdatePreferenceKeys) {
              final value = quarantineSettings[key];
              if (value is bool) {
                retainedUpdatePreferences[key] = value;
                quarantineSettings.remove(key);
              }
            }
            final storage = coordinator.storage.historyStorage;
            final unread =
                storage == null ? null : UnreadRoomSnapshots(storage);
            return _encodePortable({
              DatabaseBackupV2.metadataBox: {
                'manifest': DatabaseBackupV2.manifestFor(
                    repository.accounts.map((account) => account.uid))
              },
              'settings': {
                for (final key in DatabaseBackupV2.devicePreferenceKeys)
                  if (globalSettings.containsKey(key) ||
                      retainedUpdatePreferences.containsKey(key))
                    key: globalSettings.containsKey(key)
                        ? globalSettings.get(key)
                        : retainedUpdatePreferences[key],
                'accountState': repository.state.toMap(),
                if (globalSettings
                    .containsKey(DatabaseBackupV2.restoreIntentKey))
                  DatabaseBackupV2.restoreIntentKey:
                      globalSettings.get(DatabaseBackupV2.restoreIntentKey),
              },
              'accounts': repository.snapshotRecords(),
              for (final entry in namespaces.entries)
                entry.key: await _portableNamespace(entry, history, unread),
              for (final entry in legacy.entries)
                'quarantine_${entry.key}': entry.key == 'settings'
                    ? quarantineSettings
                    : await history.read(entry.value),
            });
          })));

  Map<String, Box<dynamic>> _boxes() {
    final result = <String, Box<dynamic>>{};
    final boxes = [
      app.settingsDatabase,
      app.currentUserDatabase,
      app.blockDatabase,
      app.peopleDatabase,
      app.searchDatabase,
      app.roomsDatabase,
      app.messagesDatabase,
      app.meetingsDatabase,
      app.callsDatabase,
      app.favoritesDatabase,
    ];
    final legacy = Constants().appName;
    if (!Hive.isBoxOpen(legacy)) {
      throw StateError('Database is not ready. Restart the app and try again.');
    }
    boxes.add(guardEagerBox(Hive.box<dynamic>(legacy)));
    for (final box in boxes) {
      if (box == null || !box.isOpen || result.containsKey(box.name)) {
        throw StateError(
            'Database is not ready. Restart the app and try again.');
      }
      result[box.name] = box;
    }
    return result;
  }

  Future<T> _exclusive<T>(Future<T> Function() operation) async {
    if (_working) {
      throw StateError('Another database operation is in progress.');
    }
    _working = true;
    try {
      return await operation();
    } finally {
      _working = false;
    }
  }

  @override
  Future<Uint8List> exportBackup() => _exclusive(() async {
        if (app.databaseRestoreNeedsRecovery) {
          throw StateError(
              'An interrupted restore must be recovered before exporting.');
        }
        final coordinator = app.accountCoordinator;
        if (coordinator != null) return _exportAccounts(coordinator);
        final boxes = _boxes();
        for (final box in boxes.values) {
          await box.flush();
        }
        // No await between reading boxes and encoding: asynchronous writers
        // cannot interleave with this in-memory snapshot on the UI isolate.
        return _encodePortable({
          for (final entry in boxes.entries) entry.key: entry.value.toMap(),
        });
      });

  @override
  DatabaseSnapshot inspectBackup(Uint8List bytes) {
    final snapshot = _importer.decode(bytes);
    _checkPortablePreferences(snapshot);
    if (app.accountCoordinator != null) {
      if (DatabaseBackupV2.isSnapshot(snapshot)) return snapshot;
      if (snapshot.length != DatabaseBackupV2.legacyNames.length ||
          !snapshot.keys.every(DatabaseBackupV2.legacyNames.contains)) {
        throw const FormatException(
            'This ZIP does not contain all legacy databases.');
      }
      return snapshot;
    }
    final names = _boxes().keys.toSet();
    if (snapshot.length != names.length || !names.containsAll(snapshot.keys)) {
      throw const FormatException(
          'This ZIP does not contain all app databases.');
    }
    return snapshot;
  }

  void _refreshSettings() {
    final settings = app.settingsDatabase!;
    final constants = Constants();
    T read<T>(String key, T fallback) {
      final value = settings.get(key);
      return value is T ? value : fallback;
    }

    app.currentPageIndex = read(constants.landingPageSettingsKey, 0);
    app.useMaterial3 = read(constants.material3SettingsKey, true);
    final size = read<num>(constants.fontSizeSettingsKey, 10.0).toDouble();
    app.fontSize = size.isFinite && size > 0 ? size : 10.0;
    final limit = read(constants.maxItemsSettingsKey, 20);
    app.maxItems = limit > 0 ? limit : 20;
    app.appThemeNotifier.value =
        read(constants.appThemeSettingsKey, constants.systemTheme);
  }

  @override
  Future<void> restoreBackup(DatabaseSnapshot snapshot) =>
      withLocalDatabaseRecovery(() => _restoreBackup(snapshot));

  Future<void> _restoreBackup(DatabaseSnapshot snapshot) =>
      _exclusive(() async {
        final coordinator = app.accountCoordinator;
        if (coordinator != null) {
          await _restoreAccounts(snapshot, coordinator);
          return;
        }
        final boxes = _boxes();
        // Validate every value and take independent copies before any await,
        // session change or UI disposal, including callers bypassing inspect.
        final replacement = inspectBackup(_exporter.encode(snapshot));
        final original = inspectBackup(_exporter.encode({
          for (final entry in boxes.entries) entry.key: entry.value.toMap(),
        }));
        for (final entry in boxes.entries) {
          preflightHiveReplacement(entry.value, original[entry.key]!);
          preflightHiveReplacement(entry.value, replacement[entry.key]!);
        }
        final settings = app.settingsDatabase!;
        final tokenKey = Constants().tokenSettingsKey;
        final originalCredential = settings.get(tokenKey);
        final activateSession = _services != null ||
            app.databaseRestoreUiBarrier != null ||
            app.activeWebexApi.value != null;
        var writesStarted = false;
        app.messageNotifications.discardPendingIntents();
        app.databaseRestoreInProgress.value = true;
        try {
          await app.pauseServicesForDatabaseRestore(services: _services);
          final currentCredential = settings.get(tokenKey);
          final unchanged =
              originalCredential is Map && currentCredential is Map
                  ? mapEquals(originalCredential, currentCredential)
                  : originalCredential == currentCredential;
          if (!unchanged) {
            throw StateError('The account changed while preparing the restore. '
                'No backup data was written.');
          }
          writesStarted = true;
          await settings.delete(tokenKey);
          await _importer.restore(replacement, boxes,
              settingsBoxName: settings.name,
              tokenKey: tokenKey,
              // Credentials are published last, after runtime preferences, so
              // explicit session activation observes a complete replacement.
              beforeTokenPublish: _refreshSettings);
        } catch (_) {
          // The low-level importer recovers its signed-out baseline. Recover
          // the pre-teardown account too, but never overwrite a newer login.
          if (writesStarted && settings.get(tokenKey) == null) {
            await _importer.restore(original, boxes,
                settingsBoxName: settings.name,
                tokenKey: tokenKey,
                beforeTokenPublish: _refreshSettings);
          }
          // A failed publication may roll storage back after refreshing caches.
          // Reflect whichever settings remain after recovery, not the snapshot.
          _refreshSettings();
          rethrow;
        } finally {
          try {
            if (activateSession) {
              await app.resumeServicesAfterDatabaseRestore(services: _services);
            }
          } finally {
            app.databaseRestoreInProgress.value = false;
          }
        }
      });

  Future<void> _restoreAccounts(
      DatabaseSnapshot snapshot, AccountCoordinator coordinator) async {
    final replacement = inspectBackup(_exporter.encode(snapshot));
    final v2 = DatabaseBackupV2.isSnapshot(replacement);
    final repository = coordinator.repository;
    final rawOwner = _copy(_critical(coordinator));
    final repositoryOwner = _copy(_repositoryIdentity(coordinator));
    const equality = DeepCollectionEquality();
    void checkRepository() {
      if (!equality.equals(repositoryOwner, _repositoryIdentity(coordinator))) {
        throw StateError('The account changed while preparing the restore.');
      }
    }

    void checkOriginal() {
      checkRepository();
      if (!equality.equals(rawOwner, _critical(coordinator))) {
        throw StateError(
            'The account changed while preparing the restore. No backup data was written.');
      }
    }

    AccountState? restoredState;
    final originalState = repository.state;
    final previousLegacyMode = coordinator.legacyMode;
    final pendingLegacy = !v2 && replacement['settings']!['Token'] != null;
    final control = app.restoreControlDatabase;
    if (control == null || !control.isOpen) {
      throw StateError('Restore recovery storage is unavailable.');
    }
    final fence = DatabaseRestoreFence(control);
    final recoveryUids = fence.pendingUids;
    final recovering = fence.isPending;
    final legacy = await _legacyBoxes();
    checkOriginal();
    if (previousLegacyMode != coordinator.legacyMode ||
        !identical(app.accountCoordinator, coordinator) ||
        recovering != fence.isPending) {
      throw StateError('The account changed while preparing the restore.');
    }
    app.messageNotifications.discardPendingIntents();
    app.databaseRestoreInProgress.value = true;
    var enteredRestore = false;
    var attemptedFence = false;
    try {
      await app.chatNotificationPreferences.drain;
      // Let already-started lazy writes finish before reading rollback inputs.
      // New history work is fenced by databaseRestoreInProgress above.
      await app.runHistorySnapshot(() async {});
      await coordinator.runRestore(() async {
        enteredRestore = true;
        if (previousLegacyMode) {
          await app.pauseServicesForDatabaseRestore(services: _services);
        }
        try {
          await repository.runExclusive(() async {
            checkOriginal();
            final incoming =
                v2 ? replacement['accounts']! : <dynamic, dynamic>{};
            final uids = {
              ...recoveryUids,
              ...repository.accounts.map((account) => account.uid),
              ...incoming.keys.cast<String>()
            };
            final boxes = <String, BoxBase<dynamic>>{};
            final values = <String, Map<dynamic, dynamic>>{};
            for (final uid in uids) {
              final opened = await coordinator.storage.openAll(uid);
              checkOriginal();
              for (final entry in opened.entries) {
                final name = AccountStorage.namespace(uid, entry.key);
                boxes[name] = entry.value;
                values[name] = v2 ? replacement[name] ?? {} : {};
              }
            }
            for (final entry
                in legacy.entries.where((entry) => entry.key != 'settings')) {
              boxes['quarantine_${entry.key}'] = entry.value;
              values['quarantine_${entry.key}'] =
                  replacement[v2 ? 'quarantine_${entry.key}' : entry.key]!;
            }
            final oldState = repository.state;
            final archivedState = v2
                ? AccountState.fromMap(
                    replacement['settings']!['accountState'] as Map)
                : const AccountState();
            final restoreIntent =
                replacement['settings']![DatabaseBackupV2.restoreIntentKey];
            var preferredUid = archivedState.activeUid;
            if (v2 && preferredUid == null && restoreIntent is Map) {
              final historicalUid = restoreIntent['preferredUid'] as String?;
              final historical = incoming[historicalUid];
              // Only old staged imports used this intent to defer selection.
              // An explicit null selection of signed-in rows stays disconnected.
              if (historical is Map &&
                  historical['authState'] ==
                      AccountAuthState.verificationRequired.name) {
                preferredUid = historicalUid;
              }
            }
            final state = AccountState(
                activeUid: preferredUid != null &&
                        incoming[preferredUid] is Map &&
                        (incoming[preferredUid] as Map)['token'] != null
                    ? preferredUid
                    : null,
                selectionRevision: math.max(oldState.selectionRevision,
                        archivedState.selectionRevision) +
                    1,
                catalogRevision: math.max(oldState.catalogRevision,
                        archivedState.catalogRevision) +
                    1);
            restoredState = state;
            final records = <dynamic, dynamic>{};
            for (final entry in incoming.entries) {
              final record = AccountRecord.fromMap(entry.value as Map);
              records[entry.key] = AccountRecord(
                      uid: record.uid,
                      userId: record.userId,
                      webexEnvironment: record.webexEnvironment,
                      userEmail: record.userEmail,
                      displayName: record.displayName,
                      token: record.token,
                      credentialRevision: math.max(
                              record.credentialRevision,
                              repository.get(record.uid)?.credentialRevision ??
                                  -1) +
                          1,
                      notificationEpoch: math.max(
                              record.notificationEpoch,
                              repository.get(record.uid)?.notificationEpoch ??
                                  -1) +
                          1,
                      authState: record.token == null
                          ? AccountAuthState.signInRequired
                          : AccountAuthState.signedIn)
                  .toMap();
            }
            final restoredSettings = <dynamic, dynamic>{
              ...replacement['settings']!
            }
              ..remove('oauth_pending_login')
              ..remove('code_verifier')
              ..['accountState'] = state.toMap()
              ..remove(LegacyAccountMigration.importCompatibilityKey);
            if (pendingLegacy) {
              restoredSettings[LegacyAccountMigration.importCompatibilityKey] =
                  true;
            }
            if (v2) {
              restoredSettings.remove('Token');
              restoredSettings[DatabaseBackupV2.quarantineSettingsKey] =
                  replacement['quarantine_settings']!;
              if (state.activeUid != null) {
                restoredSettings.remove(DatabaseBackupV2.restoreIntentKey);
              }
            }
            boxes['accounts'] = repository.accountsBox;
            boxes['settings'] = repository.settingsBox;
            values['accounts'] = records;
            values['settings'] = restoredSettings;
            checkOriginal();
            final history = HistorySnapshotBudget();
            final historyOriginals = <String, Map<dynamic, dynamic>>{};
            for (final entry in boxes.entries) {
              if (!entry.value.lazy) continue;
              HistorySnapshotBudget.checkWritable(values[entry.key]!);
              final original = await history.read(entry.value);
              HistorySnapshotBudget.checkWritable(original);
              historyOriginals[entry.key] = original;
            }
            checkOriginal();
            // Invalidate derived indexes before replacing their source boxes.
            // Rollback retains the old source data and can recreate the index.
            await app.invalidateRoomsInboxForRestore(uids,
                accountStorage: coordinator.storage.historyStorage);
            checkOriginal();
            attemptedFence = true;
            await fence.begin(uids);
            checkOriginal();
            try {
              await _importer.restoreAll(values, boxes,
                  historyOriginals: historyOriginals,
                  settingsBoxName: 'settings',
                  catalogBoxName: 'accounts',
                  checkAuthority: checkRepository,
                  beforePublish: _refreshSettings);
            } finally {
              app.refreshHistoryWriteBudgets();
            }
          }, reloadAfter: true, allowRecovery: recovering);
        } on DatabaseRestoreFailure catch (error) {
          // The exclusive hook has already reloaded the fully recovered catalog
          // before releasing queued credential writers.
          if (error.rolledBack) await fence.clear();
          rethrow;
        }
        await fence.clear();
      }, legacyMode: pendingLegacy);
      if (pendingLegacy && coordinator.legacyMode) {
        await app.resumeLegacyAccountServices(
            coordinator: coordinator,
            expectedCredential: replacement['settings']!['Token'],
            expectedState: restoredState!,
            services: _services);
      }
    } catch (error) {
      // A failed read-only preflight or a verified rollback can resume the
      // same legacy runtime. An uncertain write or a new owner cannot.
      final storageUnchanged = enteredRestore && !attemptedFence;
      final rolledBack = error is DatabaseRestoreFailure && error.rolledBack;
      if ((storageUnchanged || rolledBack) &&
          previousLegacyMode &&
          coordinator.legacyMode &&
          originalState.activeUid == null &&
          !fence.isPending &&
          identical(app.accountCoordinator, coordinator) &&
          equality.equals(rawOwner, _critical(coordinator)) &&
          equality.equals(repositoryOwner, _repositoryIdentity(coordinator))) {
        try {
          await app.resumeLegacyAccountServices(
              coordinator: coordinator,
              expectedCredential: rawOwner['settings']!['Token'],
              expectedState: originalState,
              services: _services);
        } catch (_) {
          // Keep the original restore failure; never replace it with a failed
          // resume or activate a credential whose ownership changed meanwhile.
        }
      }
      rethrow;
    } finally {
      if (databaseRecovery?.requested != true) _refreshSettings();
      app.databaseRestoreInProgress.value = false;
    }
  }
}
