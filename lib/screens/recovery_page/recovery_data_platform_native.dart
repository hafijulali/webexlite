import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

import '../../core/services/account_platform_native.dart';
import '../../core/services/android_storage_budget.dart';
import '../../core/services/recovery_archive.dart';
import '../../core/services/legacy_database_policy.dart';
import '../../core/services/database_backup_export.dart';
import '../../core/services/recovery_profiles.dart';
import '../../core/services/startup_failure.dart';
import '../../core/services/settings_issue.dart';
import 'recovery_data_page.dart';
import 'recovery_storage_page.dart';

Future<String?> measureAndroidAppFiles(String documents) async {
  if (!Platform.isAndroid) return null;
  try {
    final budget = await _recoveryBudget();
    final usage = await budget.inspect();
    return '${usage.diagnostic}\n'
        'Managed peak limit ${budget.limit} bytes. APK and Android runtime '
        'overhead are outside these measurements.';
  } catch (_) {
    return 'Could not measure the app files. Storage may be inaccessible.';
  }
}

const _recoveryChannel = MethodChannel('webexlite/read_only_recovery');

Future<AndroidStorageBudget> _recoveryBudget() async {
  final roots =
      await _recoveryChannel.invokeListMethod<String>('storageInventoryRoots');
  if (roots == null ||
      roots.isEmpty ||
      roots.any((root) => !path.isAbsolute(root))) {
    throw const AndroidStorageLimit('Storage locations are unavailable.');
  }
  return AndroidStorageBudget(roots,
      updateDirectory: path.join(roots.first, 'cache', 'updates'));
}

RecoveryStorageOperations? androidRecoveryStorageOperations(
    Future<String> Function()? findDirectory) {
  if (!Platform.isAndroid || findDirectory == null) return null;
  return (
    inspect: () async => (await _recoveryBudget()).inspect(),
    reclaim: (confirmed) async {
      final root = await findDirectory();
      final budget = await _recoveryBudget();
      return withAndroidRecoveryMaintenance(
          () => withRecoveryProfileLock(root, () => budget.reclaim(confirmed)));
    }
  );
}

Future<T> withAndroidRecoveryMaintenance<T>(Future<T> Function() work) async {
  if (await _recoveryChannel.invokeMethod<bool>('beginRecoveryMaintenance') !=
      true) {
    throw StorageOwnershipFailure(conflict: true);
  }
  try {
    return await work();
  } finally {
    await _recoveryChannel.invokeMethod<void>('endRecoveryMaintenance');
  }
}

RecoveryDataOperations? androidRecoveryDataOperations({
  Future<Uint8List> Function()? exportLogical,
}) =>
    Platform.isAndroid ? _AndroidRecoveryData(exportLogical) : null;

class _AndroidRecoveryData implements RecoveryDataOperations {
  _AndroidRecoveryData(this._logicalExport);
  final Future<Uint8List> Function()? _logicalExport;

  @override
  bool get supportsSalvage => _logicalExport == null;
  @override
  bool get supportsLogicalExport => _logicalExport != null;

  static const _channel = MethodChannel('webexlite/read_only_recovery');
  static const _supported = {
    'Settings journal': 'settings.hive',
    'Settings compaction companion': 'settings.hivec',
    'Retained settings recovery copy': 'settings.hive.pre-recovery',
    'Encrypted account catalog': 'accounts.hive',
    'Restore control journal': 'restore_control.hive',
    'Rooms journal': 'rooms.hive',
    'Messages journal': 'messages.hive',
    'People journal': 'people.hive',
    'Search journal': 'search.hive',
    'Calls journal': 'calls.hive',
    'Meetings journal': 'meetings.hive',
    'Favorites journal': 'favorites.hive',
    'Profile cache journal': 'currentuser.hive',
    'Blocked people journal': 'block.hive',
    'Attachment cache journal': 'webexlite.hive',
  };
  static bool _permitsSalvage(String filename) =>
      useLegacyDatabases ||
      filename.startsWith('settings.') ||
      !DatabaseBackupV2.legacyNames.contains(filename.split('.').first);

  final _archive = RecoveryArchive();
  Map<String, File> _selectedFiles = const {};
  Future<String> _root() async => (await _channel.invokeMethod<String>(
      'settingsDirectory', const bool.fromEnvironment('dart.vm.product')))!;

  Future<Uint8List?> _read() async {
    try {
      if (await _channel.invokeMethod<bool>('pickRecoveryBackup') != true) {
        return null;
      }
      final bytes = BytesBuilder(copy: false);
      try {
        while (true) {
          final chunk =
              await _channel.invokeMethod<Uint8List>('readRecoveryBackup');
          if (chunk == null) return bytes.takeBytes();
          if (bytes.length + chunk.length >
              RecoveryArchive.backupLimit + 65536) {
            throw const RecoveryDataException(RecoveryDataProblem.incompatible);
          }
          bytes.add(chunk);
        }
      } finally {
        await _channel.invokeMethod<void>('closeRecoveryBackup');
      }
    } on PlatformException {
      throw const RecoveryDataException(RecoveryDataProblem.unavailable);
    }
  }

  @override
  Future<RecoveryImport?> chooseImport(
      Future<String?> Function() password) async {
    var bytes = await _read();
    if (bytes == null) return null;
    if (RecoveryArchive.recognizes(bytes)) {
      final input = await password();
      if (input == null) return null;
      try {
        bytes = await _archive.openBackup(bytes, input);
      } on FormatException {
        throw const RecoveryDataException(RecoveryDataProblem.invalidPassword);
      }
    }
    try {
      final preview = RecoveryBackupPreview.inspect(bytes);
      return _AndroidPreview(preview, _root);
    } on FormatException {
      throw const RecoveryDataException(RecoveryDataProblem.incompatible);
    }
  }

  Future<Map<String, File>> _salvageFiles(String root) async {
    String? active;
    try {
      active = await resolveRecoveryProfile(root);
    } on SettingsIssue {
      // Unknown authority still permits an explicit copy of the original
      // fixed-path artifact, with no assertion that it is active.
    }
    final files = <String, File>{};
    for (final (directory, prefix) in [
      if (active != null) (active, ''),
      if (active != root) (root, 'Original location — '),
    ]) {
      for (final entry in _supported.entries) {
        if (!_permitsSalvage(entry.value)) continue;
        final file = File(path.join(directory, entry.value));
        if (await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file) {
          files['$prefix${entry.key}'] = file;
        }
      }
      final counts = <String, int>{};
      final permitted = RegExp(
          r'^acct_[a-f0-9]{32}_(preferences|drafts|favorites|currentuser|block|rooms|messages|people|search|calls|meetings|webexlite)\.hive(c)?$');
      await for (final file in Directory(directory).list(followLinks: false)) {
        if (files.length >= 128) break;
        if (file is! File) continue;
        final match = permitted.firstMatch(path.basename(file.path));
        if (match == null) continue;
        final label = '${prefix}Account ${match[1]} '
            '${match[2] == null ? "journal" : "companion"}';
        final number =
            counts.update(label, (value) => value + 1, ifAbsent: () => 1);
        files['$label ($number)'] = file;
      }
    }
    return files;
  }

  @override
  Future<List<String>> salvageChoices() async {
    _selectedFiles = await _salvageFiles(await _root());
    return _selectedFiles.keys.toList(growable: false);
  }

  Future<bool> _export(
      String password, Future<void> Function(File destination) stage) async {
    try {
      RecoveryArchive.validatePassword(password);
    } on FormatException {
      throw const RecoveryDataException(RecoveryDataProblem.password);
    }
    final location =
        (await _channel.invokeMethod<String>('recoveryExportCache'))!;
    final temporary =
        await Directory(location).createTemp('webexlite-recovery-');
    try {
      final destination = File(path.join(temporary.path, 'export.wlx'));
      await stage(destination);
      try {
        return await _channel.invokeMethod<bool>(
                'saveRecoveryExport', destination.path) ==
            true;
      } on PlatformException catch (error) {
        throw RecoveryDataException(error.code == 'document_io'
            ? RecoveryDataProblem.partial
            : RecoveryDataProblem.unavailable);
      }
    } finally {
      await temporary
          .delete(recursive: true)
          .catchError((Object _) => temporary);
    }
  }

  @override
  Future<bool> exportSalvage(String type, String password) =>
      _export(password, (destination) async {
        final root = await _root();
        try {
          await withAndroidRecoveryMaintenance(
              () => withRecoveryProfileLock(root, () async {
                    final file = _selectedFiles[type];
                    if (file == null ||
                        !_permitsSalvage(path.basename(file.path)) ||
                        await FileSystemEntity.type(file.path,
                                followLinks: false) !=
                            FileSystemEntityType.file ||
                        await file.length() > RecoveryArchive.fileLimit) {
                      throw const RecoveryDataException(
                          RecoveryDataProblem.unavailable);
                    }
                    await _write(
                        destination,
                        _archive.seal(file.openRead(), password,
                            RecoveryArchiveKind.opaqueSalvage));
                  }));
        } on StorageOwnershipFailure catch (failure) {
          throw RecoveryDataException(failure.conflict
              ? RecoveryDataProblem.locked
              : RecoveryDataProblem.unavailable);
        }
      });

  @override
  Future<bool> exportLogical(String password) =>
      _export(password, (destination) async {
        final export = _logicalExport;
        if (export == null) {
          throw const RecoveryDataException(RecoveryDataProblem.unavailable);
        }
        final zip = await export();
        await _write(
            destination,
            _archive.seal(Stream.value(zip), password,
                RecoveryArchiveKind.portableBackup));
      });

  @override
  Future<bool> protectBackup(String password) async {
    final zip = await _read();
    if (zip == null) return false;
    try {
      RecoveryBackupPreview.inspect(zip);
    } on FormatException {
      throw const RecoveryDataException(RecoveryDataProblem.incompatible);
    }
    return _export(
        password,
        (destination) => _write(
            destination,
            _archive.seal(Stream.value(zip), password,
                RecoveryArchiveKind.portableBackup)));
  }

  Future<void> _write(File destination, Stream<List<int>> bytes) async {
    final sink = destination.openWrite();
    try {
      await sink.addStream(bytes);
      await sink.flush();
    } finally {
      await sink.close();
    }
  }
}

class _AndroidPreview implements RecoveryImport {
  _AndroidPreview(this._preview, this._root);

  final RecoveryBackupPreview _preview;
  final Future<String> Function() _root;

  @override
  String get description =>
      '${_preview.canonical ? "Account backup" : "Legacy backup"}, '
      '${_preview.stores} stores. Applying switches to a separately verified '
      'profile and retains this device’s previous profile.';

  @override
  Future<void> apply() async {
    try {
      if (!_preview.canonical) checkLegacyBackupAllowed();
      await withAndroidRecoveryMaintenance(() async => _preview
              .apply(await _root(), storageBudget: await _recoveryBudget(),
                  catalogKey: (existingCatalog) async {
            await _AndroidRecoveryData._channel
                .invokeMethod<void>('enableRecoveryVault');
            const mode = bool.fromEnvironment('dart.vm.product');
            final name =
                'webexlite.account-catalog.key.v1.${mode ? "release" : "debug"}';
            return recoveryCatalogKey(
              read: () => accountCredentialVault.read(key: name),
              write: (value) =>
                  accountCredentialVault.write(key: name, value: value),
              existingCatalog: existingCatalog,
            );
          }));
    } on StorageOwnershipFailure catch (failure) {
      throw RecoveryDataException(failure.conflict
          ? RecoveryDataProblem.locked
          : RecoveryDataProblem.unavailable);
    } on CredentialVaultFailure {
      throw const RecoveryDataException(RecoveryDataProblem.vault);
    } catch (_) {
      throw const RecoveryDataException(RecoveryDataProblem.interrupted);
    }
  }
}
