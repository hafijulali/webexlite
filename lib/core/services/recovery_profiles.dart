import 'dart:io';
import 'dart:typed_data';

import 'package:hive_ce/hive.dart';
import 'package:collection/collection.dart';
import 'package:path/path.dart' as path;

import '../accounts/account_storage.dart';
import 'account_catalog_key.dart';
import 'database_backup_export.dart';
import 'database_backup_import.dart';
import 'database_capacity.dart';
import 'android_storage_budget.dart';
import 'history_segments_native.dart';
import 'history_storage_guard_native.dart';
import 'legacy_database_policy.dart';
import 'settings_issue.dart';
import 'startup_failure.dart';
import 'unread_room_snapshots.dart';

const _profileFolder = 'webexlite-profiles';
const _selector = 'active-data-profile';
final _profileName = RegExp(r'^profile-[A-Za-z0-9_-]{4,24}$');

Future<String> resolveRecoveryProfile(String root) async {
  final selector = File(path.join(root, _selector));
  final type = await FileSystemEntity.type(selector.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return root;
  try {
    if (type != FileSystemEntityType.file || await selector.length() > 40) {
      throw const FormatException();
    }
    final selected = await selector.readAsString();
    if (!_profileName.hasMatch(selected)) throw const FormatException();
    final profiles = path.join(root, _profileFolder);
    final directory = path.join(profiles, selected);
    if (await FileSystemEntity.type(profiles, followLinks: false) !=
            FileSystemEntityType.directory ||
        await FileSystemEntity.type(directory, followLinks: false) !=
            FileSystemEntityType.directory) {
      throw const FormatException();
    }
    return directory;
  } on FormatException {
    throw const SettingsIssue(SettingsStep.authority, SettingsReason.noPrimary);
  }
}

Future<bool> protectedCatalogExists(String root) async {
  if (await File(path.join(root, 'accounts.hive')).exists()) return true;
  final profiles = Directory(path.join(root, _profileFolder));
  if (!await profiles.exists()) return false;
  var count = 0;
  await for (final entry in profiles.list(followLinks: false)) {
    if (++count > 256) {
      throw CredentialVaultFailure(sourceType: 'ProfileLimit');
    }
    if (entry is Directory &&
        _profileName.hasMatch(path.basename(entry.path)) &&
        await File(path.join(entry.path, 'accounts.hive')).exists()) {
      return true;
    }
  }
  return false;
}

final _claimedRecoveryRoots = <String>{};

bool claimRecoveryRoot(String root) =>
    _claimedRecoveryRoots.add(path.normalize(path.absolute(root)));

void releaseRecoveryRoot(String root) =>
    _claimedRecoveryRoots.remove(path.normalize(path.absolute(root)));

/// The lock remains in the original documents directory across profile swaps.
Future<T> withRecoveryProfileLock<T>(String root, Future<T> Function() work,
    {bool createRoot = false}) async {
  if (!claimRecoveryRoot(root)) throw StorageOwnershipFailure(conflict: true);
  RandomAccessFile? lock;
  try {
    if (createRoot) await Directory(root).create(recursive: true);
    final file = File(path.join(root, '.webexlite-storage-writer.lock'));
    lock = await file.open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
    } on FileSystemException catch (error) {
      final busy = Platform.isWindows
          ? 33
          : Platform.isMacOS
              ? 35
              : 11;
      throw StorageOwnershipFailure(
          conflict: error.osError?.errorCode == busy,
          sourceType: 'FileSystemException');
    }
    return await work();
  } finally {
    try {
      await lock?.close();
    } finally {
      releaseRecoveryRoot(root);
    }
  }
}

class RecoveryBackupPreview {
  RecoveryBackupPreview._(this._snapshot);
  final Map<String, Map<dynamic, dynamic>> _snapshot;
  bool get canonical => DatabaseBackupV2.isSnapshot(_snapshot);
  int get stores => _snapshot.length - (canonical ? 1 : 0);
  bool get needsCatalogKey => canonical && _snapshot['accounts']!.isNotEmpty;

  static RecoveryBackupPreview inspect(List<int> bytes) {
    if (bytes.length > 64 * 1024 * 1024) {
      throw const FormatException('Backup exceeds its byte budget.');
    }
    final snapshot = DatabaseBackupImporter()
        .decode(bytes is Uint8List ? bytes : Uint8List.fromList(bytes));
    final v2 = DatabaseBackupV2.isSnapshot(snapshot);
    if (!v2) checkLegacyBackupAllowed();
    if (!v2 &&
        (snapshot.length != DatabaseBackupV2.legacyNames.length ||
            !snapshot.keys.every(DatabaseBackupV2.legacyNames.contains))) {
      throw const FormatException('Incomplete backup.');
    }
    for (final entry in snapshot.entries) {
      if ((entry.key == 'settings' ||
              entry.key == 'quarantine_settings' ||
              entry.key.endsWith('_preferences')) &&
          entry.value.keys.whereType<String>().any(
              (key) => key.startsWith(UnreadRoomSnapshots.metadataPrefix))) {
        throw const FormatException('Backup needs unavailable local sidecars.');
      }
    }
    return RecoveryBackupPreview._(snapshot);
  }

  /// Stage independent stores, verify each with Hive, then publish one pointer.
  /// A killed import leaves the complete former profile in its original place.
  Future<void> apply(String root,
          {required Future<List<int>> Function(bool existingCatalog) catalogKey,
          AndroidStorageBudget? storageBudget,
          Future<void> Function()? beforePublish}) async {
    if (!canonical) checkLegacyBackupAllowed();
    await _apply(root, catalogKey, storageBudget, beforePublish);
  }

  Future<void> _apply(
          String root,
          Future<List<int>> Function(bool existingCatalog) catalogKey,
          AndroidStorageBudget? storageBudget,
          Future<void> Function()? beforePublish) =>
      withRecoveryProfileLock(root, () async {
        await resolveRecoveryProfile(root);
        final budget = storageBudget ?? await androidBudgetFor(root);
        final profileParent = Directory(path.join(root, _profileFolder));
        final parentType =
            await FileSystemEntity.type(profileParent.path, followLinks: false);
        if (parentType != FileSystemEntityType.directory &&
            parentType != FileSystemEntityType.notFound) {
          throw const FormatException('Profile location is unavailable.');
        }
        await profileParent.create();
        final candidate = await profileParent.createTemp('profile-');
        var published = false;
        File? selector;
        final previousBudget = androidStorageBudget;
        if (budget != null) androidStorageBudget = budget;
        try {
          final liveCatalog = await protectedCatalogExists(root);
          final key = needsCatalogKey ? await catalogKey(liveCatalog) : null;
          final values = <String, Map<dynamic, dynamic>>{};
          if (canonical) {
            for (final entry in _snapshot.entries) {
              if (entry.key == DatabaseBackupV2.metadataBox) continue;
              if (entry.key.startsWith('quarantine_') &&
                  (!useLegacyDatabases || entry.key == 'quarantine_settings')) {
                continue;
              }
              final name = entry.key.startsWith('quarantine_')
                  ? entry.key.substring('quarantine_'.length)
                  : entry.key;
              values[name] = entry.value;
            }
            if (useLegacyDatabases) {
              values['settings'] = {
                ...values['settings']!,
                DatabaseBackupV2.quarantineSettingsKey:
                    _snapshot['quarantine_settings']!,
              };
            }
            // The existing vault will create an empty catalog on normal launch.
            if (key == null) values.remove('accounts');
          } else {
            values.addAll(_snapshot);
          }
          values['settings'] = Map<dynamic, dynamic>.of(values['settings']!)
            ..remove('oauth_pending_login')
            ..remove('code_verifier');
          for (final entry in values.entries) {
            await _stageStore(candidate.path, entry.key, entry.value, key);
          }
          await beforePublish?.call();
          final stagedSelector = selector = File(
              path.join(root, '.$_selector-${path.basename(candidate.path)}'));
          final selection = path.basename(candidate.path);
          await reserveAndroidStorage(selection.length, () async {
            final handle = await stagedSelector.open(mode: FileMode.write);
            try {
              await handle.writeString(selection);
              await handle.flush();
            } finally {
              await handle.close();
            }
            await stagedSelector.rename(path.join(root, _selector));
          });
          published = true;
        } finally {
          androidStorageBudget = previousBudget;
          if (!published) {
            await selector?.delete().catchError((Object _) => selector!);
            await candidate.delete(recursive: true);
          }
        }
      }, createRoot: true);

  static Future<void> _stageStore(String directory, String name,
      Map<dynamic, dynamic> values, List<int>? key) async {
    if (values.isEmpty) return;
    final logical = name.replaceFirst(RegExp(r'^acct_[a-f0-9]{32}_'), '');
    if (AccountStorage.deferredNames.contains(logical)) {
      final segments = openSegmentedHistory(directory, name, () async => null);
      try {
        await segments.publish(values, replace: true);
        for (final id in values.keys) {
          if (!const DeepCollectionEquality()
              .equals(await segments.get(id), values[id])) {
            throw const FormatException('Staged history was not verified.');
          }
        }
      } finally {
        await segments.close();
      }
      return;
    }

    final cap = name == 'settings' ? 64 * 1024 * 1024 : activeDatabaseByteLimit;
    final projected = projectedHiveAppend(values, cap);
    if (name == 'settings') {
      for (final entry in values.entries) {
        projectedHiveAppend({entry.key: entry.value}, 40 * 1024 * 1024);
      }
    }
    final cipher = name == 'accounts' ? HiveAesCipher(key!) : null;
    Future<Box<dynamic>> open() => Hive.openBox<dynamic>(name,
        path: directory,
        encryptionCipher: cipher,
        crashRecovery: false,
        compactionStrategy: (_, __) => false);
    await reserveAndroidStorage(projected, () async {
      final box = await open();
      try {
        await box.putAll(values);
        await box.flush();
      } finally {
        await box.close();
      }
    });
    if (await File(path.join(directory, '$name.hive')).length() > cap) {
      throw const FormatException('Staged database exceeds the write limit.');
    }
    if (name == 'settings') {
      await validateHistoryFile(directory, name,
          fileBytes: cap,
          recordBytes: 40 * 1024 * 1024,
          maxValues: 2000000,
          checkChecksum: true);
    }
    final verified = await open();
    try {
      if (!const DeepCollectionEquality().equals(verified.toMap(), values)) {
        throw const FormatException('Staged database could not be verified.');
      }
    } finally {
      await verified.close();
    }
  }
}

Future<List<int>> recoveryCatalogKey({
  required Future<String?> Function() read,
  required Future<void> Function(String) write,
  required bool existingCatalog,
}) =>
    loadAccountCatalogKey(
        read: read, write: write, catalogExists: existingCatalog);
