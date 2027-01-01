import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/services/database_backup_export.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/recovery_archive.dart';
import 'package:webexlite/core/services/recovery_profiles.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/main.dart';
import 'package:webexlite/screens/recovery_page/recovery_data_page.dart';

Map<String, Map<dynamic, dynamic>> legacy(String marker) => {
      for (final name in DatabaseBackupV2.legacyNames)
        name: name == 'settings' ? {'imported': marker} : const {},
    };

class _Preview implements RecoveryImport {
  int applications = 0;
  @override
  String get description => 'Validated synthetic backup';
  @override
  Future<void> apply() async {
    applications++;
  }
}

class _Data implements RecoveryDataOperations {
  int inspections = 0;
  final preview = _Preview();
  @override
  bool get supportsSalvage => true;
  @override
  bool get supportsLogicalExport => false;
  @override
  Future<RecoveryImport?> chooseImport(
      Future<String?> Function() password) async {
    inspections++;
    return preview;
  }

  @override
  Future<List<String>> salvageChoices() async => [];
  @override
  Future<bool> exportLogical(String password) async =>
      throw UnimplementedError();
  @override
  Future<bool> exportSalvage(String type, String password) async =>
      throw UnimplementedError();
  @override
  Future<bool> protectBackup(String password) async => false;
}

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  late Directory root;
  setUp(() async =>
      root = await Directory.systemTemp.createTemp('webex-recovery-data-'));
  tearDown(() async {
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('encrypted logical ZIP round trip and atomic legacy import', () async {
    const password = 'synthetic backup password';
    final backup =
        const DatabaseBackupExporter().encode(legacy('synthetic snapshot'));
    final encrypted = await RecoveryArchive()
        .seal(
            Stream.value(backup), password, RecoveryArchiveKind.portableBackup)
        .expand((bytes) => bytes)
        .toList();
    expect(utf8.decode(encrypted, allowMalformed: true),
        isNot(contains('synthetic snapshot')));
    final decoded = await RecoveryArchive()
        .openBackup(Uint8List.fromList(encrypted), password);
    expect(decoded, backup);
    final original = File('${root.path}/settings.hive');
    await original.writeAsString('opaque original');
    final preview = RecoveryBackupPreview.inspect(decoded);
    expect(preview.canonical, isFalse);
    expect(await resolveRecoveryProfile(root.path), root.path);
    await preview.apply(root.path,
        catalogKey: (_) async => fail('Legacy backup requires no vault'));
    final staged = await resolveRecoveryProfile(root.path);
    expect(staged, isNot(root.path));
    expect(await original.readAsString(), 'opaque original');
    final settings = await Hive.openBox<dynamic>('settings',
        path: staged, crashRecovery: false);
    expect(settings.get('imported'), 'synthetic snapshot');
  });

  test(
      'canonical import retains existing bytes and stages encrypted accounts and drafts',
      () async {
    const uid = '11111111-1111-4111-8111-111111111111';
    const secret = 'synthetic canonical access token';
    final account = AccountRecord(
        uid: uid,
        userId: 'synthetic user',
        authState: AccountAuthState.signedIn,
        token: Token(
            accessToken: secret,
            refreshToken: 'synthetic refresh',
            expiresIn: DateTime.utc(2030)));
    final names = AccountStorage.namesFor(uid);
    final backup = const DatabaseBackupExporter().encode({
      'accounts': {uid: account.toMap()},
      'settings': {'accountState': const AccountState(activeUid: uid).toMap()},
      for (final name in DatabaseBackupV2.legacyNames) 'quarantine_$name': {},
      for (final name in names.values) name: {},
      names['drafts']!: {'synthetic draft ID': 'draft kept'},
      DatabaseBackupV2.metadataBox: {
        'manifest': DatabaseBackupV2.manifestFor([uid])
      },
    });
    final oldCatalog = File('${root.path}/accounts.hive');
    await oldCatalog.writeAsString('original opaque catalog');
    final key = List.generate(32, (i) => i);
    await RecoveryBackupPreview.inspect(backup).apply(root.path,
        catalogKey: (existing) async {
      expect(existing, isTrue);
      return key;
    });
    final active = await resolveRecoveryProfile(root.path);
    expect(await oldCatalog.readAsString(), 'original opaque catalog');
    expect(
        utf8.decode(await File('$active/accounts.hive').readAsBytes(),
            allowMalformed: true),
        isNot(contains(secret)));
    final catalog = await Hive.openBox<dynamic>('accounts',
        path: active,
        encryptionCipher: HiveAesCipher(key),
        crashRecovery: false);
    expect(AccountRecord.fromMap(catalog.get(uid) as Map).token!.accessToken,
        secret);
    final drafts = await Hive.openBox<dynamic>(names['drafts']!,
        path: active, crashRecovery: false);
    expect(drafts.get('synthetic draft ID'), 'draft kept');
  });

  test('invalid ZIP and authenticated truncation fail before opening a profile',
      () async {
    expect(
        () => RecoveryBackupPreview.inspect([1, 2, 3]), throwsFormatException);
    final backup = const DatabaseBackupExporter().encode(legacy('example'));
    const password = 'synthetic backup password';
    final bytes = await RecoveryArchive()
        .seal(
            Stream.value(backup), password, RecoveryArchiveKind.portableBackup)
        .expand((part) => part)
        .toList();
    await expectLater(
        RecoveryArchive().openBackup(
            Uint8List.fromList(bytes.sublist(0, bytes.length - 1)), password),
        throwsFormatException);
    expect(await resolveRecoveryProfile(root.path), root.path);
    expect(root.listSync(), isEmpty);
  });

  test('interruption at publication never replaces previous active profile',
      () async {
    final first = RecoveryBackupPreview.inspect(
        const DatabaseBackupExporter().encode(legacy('first')));
    final second = RecoveryBackupPreview.inspect(
        const DatabaseBackupExporter().encode(legacy('second')));
    Future<List<int>> notNeeded(bool _) async =>
        fail('Unexpected vault access');
    await first.apply(root.path, catalogKey: notNeeded);
    final firstPath = await resolveRecoveryProfile(root.path);
    await expectLater(
        second.apply(root.path,
            catalogKey: notNeeded,
            beforePublish: () async =>
                throw StateError('interrupted before rename')),
        throwsStateError);
    expect(await resolveRecoveryProfile(root.path), firstPath);
    final settings = await Hive.openBox<dynamic>('settings',
        path: firstPath, crashRecovery: false);
    expect(settings.get('imported'), 'first');
  });

  test('real locked profile blocks import before staging or reading vault',
      () async {
    final flutter = Platform.environment['FLUTTER_ROOT'];
    final dart = flutter == null
        ? Platform.resolvedExecutable
        : '$flutter/bin/cache/dart-sdk/bin/dart';
    final lock = await Process.start(dart, [
      'run',
      'test/fixtures/hold_storage_lock.dart',
      '${root.path}/.webexlite-storage-writer.lock',
    ]);
    try {
      expect(
          await lock.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 10)),
          'locked');
      final preview = RecoveryBackupPreview.inspect(
          const DatabaseBackupExporter().encode(legacy('blocked')));
      await expectLater(
          preview.apply(root.path,
              catalogKey: (_) async =>
                  fail('Locked recovery must not access vault')),
          throwsA(isA<StorageOwnershipFailure>()));
      expect(root.listSync().length, 1);
      expect(await resolveRecoveryProfile(root.path), root.path);
    } finally {
      lock.kill();
      await lock.exitCode;
    }
  });

  for (final automatic in [false, true]) {
    testWidgets(
        'data actions are passive on ${automatic ? "automatic" : "manual"} recovery',
        (tester) async {
      tester.view.physicalSize = const Size(650, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final model = _Data();
      final failure = automatic
          ? StartupFailure.capture(StartupPhase.protectedSettings,
              const FormatException('private payload'))
          : const StartupFailure.readOnlyRecovery();
      await tester.pumpWidget(
          ReadOnlyStartupRecoveryApp(failure: failure, dataOperations: model));
      expect(find.text('Import database'), findsOneWidget);
      expect(find.text('Export database'), findsOneWidget);
      expect(model.inspections, 0);
      await tester.tap(find.text('Import database'));
      await tester.pumpAndSettle();
      expect(model.inspections, 1);
      expect(find.textContaining('Validated synthetic backup'), findsOneWidget);
      expect(find.text('Replace local data?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(model.preview.applications, 0);
      await tester.tap(find.text('Choose local backup'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply backup'));
      await tester.pumpAndSettle();
      expect(model.preview.applications, 1);
    });
  }

  testWidgets('standalone recovery inspects only after file selection',
      (tester) async {
    final model = _Data();
    await tester.pumpWidget(MaterialApp(
        home: RecoveryDataPage(
            action: RecoveryDataAction.import,
            operations: model,
            standalone: true)));
    await tester.pumpAndSettle();
    expect(model.inspections, 0);
    await tester.tap(find.text('Choose local backup'));
    await tester.pumpAndSettle();
    expect(model.inspections, 1);
    expect(find.text('Validated synthetic backup'), findsOneWidget);
    await tester.tap(find.text('Review and apply'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(model.preview.applications, 0);
    await tester.tap(find.text('Review and apply'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Apply backup'));
    await tester.pumpAndSettle();
    expect(model.preview.applications, 1);
  });
}
