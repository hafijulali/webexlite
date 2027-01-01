import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive_ce/hive.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import '../accounts/account_storage.dart';
import '../constants/constants.dart';
import 'database_backup_export.dart';
import 'account_catalog_key.dart';
import 'recovery_profiles.dart' show protectedCatalogExists;
import 'startup_failure.dart';

RandomAccessFile? _ownership;
Directory? _storageParent;
String? _storageRoot;

Future<String> nativeStorageRoot() async {
  await acquireStorageOwnership();
  final parent = _storageParent!;
  return _storageRoot ??= Platform.isMacOS && kReleaseMode
      ? await prepareMacDatabaseDirectory(parent)
      : parent.path;
}

Future<void>? _acquiring;
final _catalog = AccountCatalogLoader(_openEncryptedCatalog);
final accountCredentialVault = FlutterSecureStorage(
  aOptions: const AndroidOptions(resetOnError: false, migrateWithBackup: true),
  mOptions: macAccountKeychainOptions(),
);

@visibleForTesting
MacOsOptions macAccountKeychainOptions({
  bool debug = kDebugMode,
  bool loginKeychain =
      const bool.fromEnvironment('WEBEXLITE_MACOS_LOGIN_KEYCHAIN'),
}) =>
    MacOsOptions(usesDataProtectionKeychain: !debug && !loginKeychain);

Future<void> acquireStorageOwnership() => _acquiring ??= _acquire();

Future<void> _acquire() async {
  try {
    final directory = kReleaseMode
        ? await getApplicationDocumentsDirectory()
        : await getTemporaryDirectory();
    await directory.create(recursive: true);
    final file = File('${directory.path}/.webexlite-storage-writer.lock');
    final handle = await file.open(mode: FileMode.append);
    try {
      // Nonblocking OS lock: process exit releases it even after a crash.
      await handle.lock(FileLock.exclusive);
    } catch (error) {
      await handle.close();
      // Only known lock-conflict codes establish another writer. Permission,
      // unsupported filesystem and other failures must not make that claim.
      final conflictCode = Platform.isWindows
          ? 33
          : Platform.isMacOS
              ? 35
              : 11;
      final conflict = error is FileSystemException &&
          error.osError?.errorCode == conflictCode;
      throw StorageOwnershipFailure(
          conflict: conflict, sourceType: error.runtimeType.toString());
    }
    _storageParent = directory;
    _ownership = handle;
  } on StorageOwnershipFailure {
    rethrow;
  } catch (error) {
    throw StorageOwnershipFailure(
        conflict: false, sourceType: error.runtimeType.toString());
  }
}

Future<void> releaseStorageOwnership() async {
  // The application must stop services first. Keep the process lock until the
  // final Hive writer has closed, including inactive account stores.
  await Hive.close();
  final handle = _ownership;
  _ownership = null;
  _storageRoot = null;
  _storageParent = null;
  _acquiring = null;
  if (handle != null) {
    try {
      await handle.unlock();
    } finally {
      await handle.close();
    }
  }
}

Future<Box<dynamic>> openAccountCatalog() async {
  if (_ownership == null) throw StateError('Storage ownership is required.');
  return _catalog.open();
}

Future<Box<dynamic>> _openEncryptedCatalog() async {
  if (Hive.isBoxOpen('accounts')) {
    throw StateError(
        'Account catalog was opened outside its credential vault.');
  }
  final name = 'webexlite.account-catalog.key.v1.'
      '${kReleaseMode ? 'release' : 'debug'}';
  final key = await loadAccountCatalogKey(
      read: () => accountCredentialVault.read(key: name),
      write: (value) => accountCredentialVault.write(key: name, value: value),
      catalogExists: await protectedCatalogExists(await nativeStorageRoot()),
      operationTimeout: Platform.isMacOS ? const Duration(seconds: 15) : null);
  return Hive.openBox<dynamic>('accounts',
      encryptionCipher: HiveAesCipher(key),
      crashRecovery: false,
      compactionStrategy: (_, __) => false);
}

Future<void> resetNativeStorage() async {
  final parent = _storageParent;
  if (_ownership == null || parent == null) {
    throw StateError('Storage ownership is required.');
  }
  await deleteNativeDatabaseFiles(parent,
      macRelease: Platform.isMacOS && kReleaseMode);
}

@visibleForTesting
Future<void> deleteNativeDatabaseFiles(Directory parent,
    {required bool macRelease}) async {
  // Remove migratable legacy files before the destination so a retry cannot
  // migrate already-reset data back into a new database directory.
  await for (final entry in parent.list(followLinks: false)) {
    final name = path.basename(entry.path);
    final folder = name == 'history-segments-v1' ||
        name == 'webexlite-profiles' ||
        name.startsWith('.settings-recovery-') ||
        name.startsWith('.settings-repair-') ||
        (macRelease && name.startsWith('.webexlite-storage-'));
    if (folder && entry is Directory) {
      await entry.delete(recursive: true);
    } else if (entry is File &&
        (_legacyStorageFile(name) ||
            (name.endsWith('.lock') &&
                _legacyStorageFile(
                    '${name.substring(0, name.length - 5)}.hive')))) {
      await entry.delete();
    }
  }
  if (macRelease) {
    final target = path.join(parent.path, Constants().appName);
    final type = await FileSystemEntity.type(target, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      await Directory(target).delete(recursive: true);
    } else if (type != FileSystemEntityType.notFound) {
      throw StateError('Database destination is not a directory.');
    }
  }
}

// The caller holds the original writer lock across copying and normal use.
@visibleForTesting
Future<String> prepareMacDatabaseDirectory(Directory parent) async {
  final target = path.join(parent.path, Constants().appName);
  final type = await FileSystemEntity.type(target, followLinks: false);
  if (type == FileSystemEntityType.directory) {
    if (!await File(path.join(target, '.storage-ready')).exists()) {
      throw StateError(
          'Database destination already exists without a migration marker.');
    }
    return target;
  }
  if (type != FileSystemEntityType.notFound) {
    throw StateError('Database destination is not a directory.');
  }

  final staging = await parent.createTemp('.webexlite-storage-');
  try {
    await for (final entry in parent.list(followLinks: false)) {
      final name = path.basename(entry.path);
      if (name == 'history-segments-v1' || name == 'webexlite-profiles') {
        if (entry is! Directory) {
          throw StateError('Invalid database directory.');
        }
        await _copyStorageTree(entry, Directory(path.join(staging.path, name)));
      } else if (_legacyStorageFile(name)) {
        if (entry is! File) throw StateError('Invalid database file.');
        await _copyStorageFile(entry, path.join(staging.path, name));
      }
    }
    await File(path.join(staging.path, '.storage-ready'))
        .writeAsString('1', flush: true);
    await staging.rename(target);
    return target;
  } finally {
    if (await staging.exists()) await staging.delete(recursive: true);
  }
}

bool _legacyStorageFile(String name) {
  if (name == 'active-data-profile') return true;
  final parts = RegExp(
          r'^(.+)\.hive(?:c(?:\.interrupted-[0-9]+)?|\.pre-recovery|\.before-repair-[a-zA-Z0-9._-]+)?$')
      .firstMatch(name);
  if (parts == null) return false;
  final box = parts[1]!;
  if (DatabaseBackupV2.legacyNames.contains(box) ||
      const {'accounts', 'restore_control', 'secure'}.contains(box)) {
    return true;
  }
  final account = RegExp(r'^acct_[a-f0-9]{32}_(.+)$').firstMatch(box);
  return account != null &&
      (AccountStorage.logicalNames.contains(account[1]) ||
          account[1] == AccountStorage.roomsInboxName ||
          account[1] == AccountStorage.teamsCacheName);
}

Future<void> _copyStorageFile(File source, String destination) async {
  final copy = await source.copy(destination);
  if (await copy.length() != await source.length()) {
    throw StateError('Incomplete database copy.');
  }
}

Future<void> _copyStorageTree(Directory source, Directory destination) async {
  await destination.create();
  await for (final entry in source.list(followLinks: false)) {
    final target = path.join(destination.path, path.basename(entry.path));
    if (entry is Directory) {
      await _copyStorageTree(entry, Directory(target));
    } else if (entry is File) {
      await _copyStorageFile(entry, target);
    } else {
      throw StateError('Invalid entry in database directory.');
    }
  }
}
