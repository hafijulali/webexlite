import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive_ce/hive.dart';
import 'package:path_provider/path_provider.dart';
import 'account_catalog_key.dart';
import 'recovery_profiles.dart' show protectedCatalogExists;
import 'startup_failure.dart';

RandomAccessFile? _ownership;
Future<void>? _acquiring;
final _catalog = AccountCatalogLoader(_openEncryptedCatalog);
const accountCredentialVault = FlutterSecureStorage(
  aOptions: AndroidOptions(resetOnError: false, migrateWithBackup: true),
  // Only local debug builds use the certificate-free macOS Keychain.
  mOptions: MacOsOptions(usesDataProtectionKeychain: !kDebugMode),
);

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
      _ownership = handle;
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
  final root = kReleaseMode
      ? await getApplicationDocumentsDirectory()
      : await getTemporaryDirectory();
  final key = await loadAccountCatalogKey(
      read: () => accountCredentialVault.read(key: name),
      write: (value) => accountCredentialVault.write(key: name, value: value),
      catalogExists: await protectedCatalogExists(root.path));
  return Hive.openBox<dynamic>('accounts',
      encryptionCipher: HiveAesCipher(key),
      crashRecovery: false,
      compactionStrategy: (_, __) => false);
}
