import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/protected_database_box.dart';
import 'package:webexlite/core/services/android_storage_budget.dart';
import 'package:webexlite/core/services/recovery_profiles.dart';
import 'package:webexlite/core/services/startup_failure.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('storage-budget-');
  });
  tearDown(() async {
    androidStorageBudget = null;
    await Hive.close();
    await root.delete(recursive: true);
  });

  test('real protected Hive handles share an aggregate write limit', () async {
    Hive.init(root.path);
    final rooms = guardEagerBox(
        await Hive.openBox('rooms', compactionStrategy: (_, __) => false));
    final messages = guardEagerBox(
        await Hive.openBox('messages', compactionStrategy: (_, __) => false));
    final settings = guardEagerBox(
        await Hive.openBox('settings', compactionStrategy: (_, __) => false));
    await settings.put('draft', 'local work');
    final budget = androidStorageBudget =
        AndroidStorageBudget([root.path], limit: 1800, highWater: 1500);
    Future<bool> append(Box<dynamic> box) async {
      try {
        await box.put('row', 'x' * 400);
        return true;
      } on AndroidStorageLimit {
        return false;
      }
    }

    final accepted = await Future.wait([append(rooms), append(messages)]);
    expect(accepted.where((success) => success), hasLength(1));
    expect(settings.get('draft'), 'local work');
    expect((await budget.inspect()).total, lessThan(1800));
    await Hive.close();
    final reopened =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect(reopened.get('draft'), 'local work');
  });

  Future<void> write(String name, int size) async {
    final file = File('${root.path}/$name');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(size, 0));
  }

  test('counts all profiles, journals, staging and unknown bytes on reopen',
      () async {
    await write('app_flutter/rooms.hive', 380);
    await write(
        'app_flutter/webexlite-profiles/profile-old/settings.hive', 110);
    await write('app_flutter/settings.hive.pre-recovery', 280);
    await write('cache/updates/unknown', 15);
    await write('shared_prefs/vault.xml', 12);
    final budget =
        AndroidStorageBudget([root.path], limit: 800, highWater: 650);
    final usage = await budget.inspect();
    expect(usage.total, 797);
    expect(usage.journals, 380);
    expect(usage.retained, 390);
    expect(usage.other, 27);
    await expectLater(budget.run(4, () async => write('file', 4)),
        throwsA(isA<AndroidStorageLimit>()));
    expect(await File('${root.path}/file').exists(), isFalse);
  });

  test('pending append and maintenance peak compete across writers', () async {
    await write('app_flutter/people.hive', 510);
    final budget =
        AndroidStorageBudget([root.path], limit: 800, highWater: 700);
    final entered = Completer<void>();
    final finish = Completer<void>();
    final append = budget.run(160, () async {
      entered.complete();
      await finish.future;
      await write('app_flutter/rooms.hive', 160);
    });
    await entered.future;
    try {
      await expectLater(budget.run(155, () async => fail('staging ran')),
          throwsA(isA<AndroidStorageLimit>()));
    } finally {
      finish.complete();
      await append;
    }
    expect((await budget.inspect()).total, 670);
  });

  test(
      'recovery inventory previews only eligible files and reclaims the confirmed set',
      () async {
    const installer = 'cache/updates/12345678-0000-4000-8000-000000000000.apk';
    const changed =
        'cache/updates/22345678-0000-4000-8000-000000000000.apk.part';
    await write(installer, 19);
    await write(changed, 9);
    await write(
        'app_flutter/acct_0123456789abcdef0123456789abcdef_messages.hive', 42);
    await write('app_flutter/settings.hive', 16);
    await write('app_flutter/settings.hive.pre-recovery', 27);
    await write('cache/updates/unknown', 5);
    final old = DateTime.now().subtract(const Duration(days: 12));
    for (final file in [installer, changed]) {
      await File('${root.path}/$file').setLastModified(old);
    }
    final budget = AndroidStorageBudget([root.path],
        updateDirectory: '${root.path}/cache/updates');
    final preview = await budget.inspect();
    expect(preview.reclaimable, 28);
    expect(preview.breakdown['Downloaded messages and history'], 42);
    expect(preview.stores['settings'], 16);
    expect(preview.total - preview.reclaimable, 90);
    expect(await File('${root.path}/$installer').exists(), isTrue);

    await write(changed, 10);
    final result = await budget.reclaim(preview);
    expect(result.skipped, 1);
    expect(result.netFreed, 19);
    expect(result.after.retained, 27);
    expect(await File('${root.path}/$changed').length(), 10);
    expect((await budget.reclaim(await budget.inspect())).netFreed, 0);
  });

  test('fixed metadata walk admits corrupt storage under another process lock',
      () async {
    const relative = 'cache/updates/12345678-0000-4000-8000-000000000000.apk';
    await write(relative, 17);
    final file = File('${root.path}/$relative');
    await file
        .setLastModified(DateTime.now().subtract(const Duration(days: 8)));
    await write('settings.hive', 5);
    final budget =
        AndroidStorageBudget([root.path], updateDirectory: file.parent.path);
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
      final preview = await budget.inspect();
      expect(preview.stores['settings'], 5);
      expect(Hive.isBoxOpen('settings'), isFalse);
      await expectLater(
          withRecoveryProfileLock(root.path, () => budget.reclaim(preview)),
          throwsA(isA<StorageOwnershipFailure>()
              .having((e) => e.conflict, 'writer conflict', true)));
      expect(await file.length(), 17);
    } finally {
      lock.kill();
      await lock.exitCode;
    }
  });

  test('reports a partial scan and preserves candidates when depth is capped',
      () async {
    const relative = 'cache/updates/12345678-0000-4000-8000-000000000000.apk';
    await write(relative, 17);
    final file = File('${root.path}/$relative');
    await file
        .setLastModified(DateTime.now().subtract(const Duration(days: 8)));
    await write('${List.filled(34, "dir").join("/")}/private', 321);
    final budget =
        AndroidStorageBudget([root.path], updateDirectory: file.parent.path);
    final preview = await budget.inspect();
    expect(preview.partial, isTrue);
    expect(preview.total, 17);
    final result = await budget.reclaim(preview);
    expect(result.netFreed, isNull);
    expect(result.skipped, 1);
    expect(await file.length(), 17);
  });

  test('on pressure evicts only the oldest known updater file', () async {
    const old = 'cache/updates/10000000-0000-4000-8000-000000000000.apk';
    const recent = 'cache/updates/20000000-0000-4000-8000-000000000000.apk';
    await write(old, 130);
    await write(recent, 130);
    await write('app_flutter/settings.hive', 430);
    await write('cache/updates/selected-export.zip', 30);
    await File('${root.path}/$old')
        .setLastModified(DateTime.now().subtract(const Duration(days: 40)));
    await File('${root.path}/$recent')
        .setLastModified(DateTime.now().subtract(const Duration(days: 8)));
    final budget = AndroidStorageBudget([root.path],
        updateDirectory: '${root.path}/cache/updates',
        limit: 800,
        highWater: 740);
    await budget.run(100, () => write('app_flutter/rooms.hive', 100));
    expect(await File('${root.path}/$old').exists(), isFalse);
    expect(await File('${root.path}/$recent').exists(), isTrue);
    expect(
        await File('${root.path}/cache/updates/selected-export.zip').exists(),
        isTrue);
  });
}
