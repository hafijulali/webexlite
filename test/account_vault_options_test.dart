import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/account_platform_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('native ownership creates missing storage parents and preserves data',
      () async {
    final root = await Directory.systemTemp.createTemp('native-storage-');
    final directory = Directory('${root.path}/missing/profile');
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
    addTearDown(() async {
      await releaseStorageOwnership();
      messenger.setMockMethodCallHandler(channel, null);
      await root.delete(recursive: true);
    });
    Hive.init(directory.path);
    expect(await directory.exists(), isFalse);
    await acquireStorageOwnership();
    expect(await directory.exists(), isTrue);
    final settings = await Hive.openBox<dynamic>('settings');
    await settings.put('retained', 'original');
    await releaseStorageOwnership();
    await acquireStorageOwnership();
    final reopened = await Hive.openBox<dynamic>('settings');
    expect(reopened.get('retained'), 'original');
    await reopened.put('new', 'write succeeds');
    expect(reopened.get('new'), 'write succeeds');
  });

  test('Android vault never resets the sole catalog key on read failure', () {
    expect(accountCredentialVault.aOptions.toMap()['resetOnError'], 'false');
    expect(
        accountCredentialVault.aOptions.toMap()['migrateWithBackup'], 'true');
  });

  test('path discovery failure is typed as unavailable, not another writer',
      () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'synthetic-path-unavailable');
    });
    addTearDown(() async {
      await releaseStorageOwnership();
      messenger.setMockMethodCallHandler(channel, null);
    });
    await expectLater(
        acquireStorageOwnership(),
        throwsA(predicate<Object>((error) =>
            error.runtimeType.toString() == 'StorageOwnershipFailure' &&
            error is StateError &&
            !error.toString().contains('already open'))));
  });

  test('macOS vault uses certificate-free Keychain only in debug mode', () {
    expect(
        accountCredentialVault.mOptions.toMap()['usesDataProtectionKeychain'],
        kDebugMode ? 'false' : 'true');
  });

  String entitlementsFor(String configuration) {
    final project =
        File('macos/Runner.xcodeproj/project.pbxproj').readAsStringSync();
    final blocks = RegExp('/\\* ${RegExp.escape(configuration)} \\*/ = \\{\\n'
            r'([\s\S]*?)\n\t\t\};')
        .allMatches(project);
    final paths = <String>[];
    for (final block in blocks) {
      final setting = RegExp(r'CODE_SIGN_ENTITLEMENTS = ([^;]+);')
          .firstMatch(block.group(1)!);
      if (setting != null) paths.add(setting.group(1)!);
    }
    expect(paths, hasLength(1));
    return paths.single;
  }

  test('Runner debug alone selects certificate-free entitlements', () {
    expect(entitlementsFor('Debug'), 'Runner/Debug.entitlements');
    final file = File('macos/Runner/Debug.entitlements');
    expect(file.existsSync(), isTrue);
    final contents = file.readAsStringSync();
    expect(contents, isNot(contains('keychain-access-groups')));
    for (final capability in [
      'com.apple.security.app-sandbox',
      'com.apple.security.cs.allow-jit',
      'com.apple.security.network.server',
      'com.apple.security.network.client',
      'com.apple.security.files.user-selected.read-write',
    ]) {
      expect(contents, contains('<key>$capability</key>'));
    }
  });

  test('Runner profile and release preserve protected Keychain entitlements',
      () {
    expect(entitlementsFor('Profile'), 'Runner/DebugProfile.entitlements');
    expect(entitlementsFor('Release'), 'Runner/Release.entitlements');
    for (final name in ['DebugProfile', 'Release']) {
      expect(File('macos/Runner/$name.entitlements').readAsStringSync(),
          contains('<key>keychain-access-groups</key>'));
    }
  });
}
