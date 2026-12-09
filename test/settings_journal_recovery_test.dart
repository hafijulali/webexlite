import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:webexlite/core/services/settings_journal_recovery.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('settings-journal-test-');
    Hive.init(directory.path);
  });

  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('compacts obsolete settings and retains the original and live values',
      () async {
    final box = await Hive.openBox<dynamic>('settings',
        compactionStrategy: (_, __) => false);
    await box.put('obsolete', 'x' * 8000);
    await box.delete('obsolete');
    await box.put('Token', {'credential': 'synthetic'});
    await box.put('nullable', null);
    await box.close();
    final source = File('${directory.path}/settings.hive');
    final original = await source.readAsBytes();
    await recoverSettingsJournal(directory.path, compactAboveBytes: 1024);
    expect(await source.length(), lessThan(original.length));
    expect(await File('${source.path}.pre-recovery').readAsBytes(), original);
    final recovered =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect(recovered.containsKey('obsolete'), isFalse);
    expect(recovered.get('Token'), {'credential': 'synthetic'});
    expect(recovered.containsKey('nullable'), isTrue);
  });

  test('keeps a live value matching the device-size range', () async {
    final box = await Hive.openBox<dynamic>('settings',
        compactionStrategy: (_, __) => false);
    final largeValue = 'x' * (26 * 1024 * 1024);
    await box.put('large', largeValue);
    await box.put('Token', 'synthetic');
    await box.close();
    await recoverSettingsJournal(directory.path, compactAboveBytes: 1024);
    final recovered =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect((recovered.get('large') as String).length, largeValue.length);
    expect(recovered.get('Token'), 'synthetic');
  });

  test('repeated compaction retains the first backup and newest values',
      () async {
    final source = File('${directory.path}/settings.hive');
    final original = File('${source.path}.pre-recovery');
    for (final value in ['first', 'second']) {
      final box = await Hive.openBox<dynamic>('settings',
          compactionStrategy: (_, __) => false);
      await box.put('Token', value);
      await box.put('obsolete', 'x' * 8000);
      await box.delete('obsolete');
      await box.close();
      final firstBackup = await original.exists()
          ? await original.readAsBytes()
          : await source.readAsBytes();
      await recoverSettingsJournal(directory.path, compactAboveBytes: 1024);
      expect(await original.readAsBytes(), firstBackup);
      final verified =
          await Hive.openBox<dynamic>('settings', crashRecovery: false);
      expect(verified.get('Token'), value);
      await verified.close();
    }
  });

  test('preserves interrupted compaction and keeps the current journal',
      () async {
    final box = await Hive.openBox<dynamic>('settings');
    await box.put('Token', 'current-synthetic');
    await box.close();
    final source = File('${directory.path}/settings.hive');
    final original = File('${source.path}.pre-recovery');
    await original.writeAsBytes([42]);
    final companion = File('${source.path}c');
    await companion.writeAsBytes([1, 2, 3]);
    await recoverSettingsJournal(directory.path);
    expect(await original.readAsBytes(), [42]);
    expect(await companion.exists(), isFalse);
    final interrupted = directory.listSync().whereType<File>().singleWhere(
        (file) => file.path.contains('settings.hivec.interrupted-'));
    expect(await interrupted.readAsBytes(), [1, 2, 3]);
    final recovered =
        await Hive.openBox<dynamic>('settings', crashRecovery: false);
    expect(recovered.get('Token'), 'current-synthetic');
  });

  test('invalid main keeps the interrupted companion untouched', () async {
    final box = await Hive.openBox<dynamic>('settings');
    await box.put('Token', 'synthetic');
    await box.close();
    final source = File('${directory.path}/settings.hive');
    final companion = File('${source.path}c');
    final valid = await source.readAsBytes();
    await companion.writeAsBytes(valid, flush: true);
    const corrupt = [1, 2, 3];
    await source.writeAsBytes(corrupt, flush: true);
    await expectLater(
        recoverSettingsJournal(directory.path), throwsFormatException);
    expect(await source.readAsBytes(), corrupt);
    expect(await companion.readAsBytes(), valid);
  });

  test('invalid frame fails without changing the settings file', () async {
    final source = File('${directory.path}/settings.hive');
    await source.writeAsBytes([255, 255, 255, 127, 0], flush: true);
    await expectLater(
      recoverSettingsJournal(directory.path, compactAboveBytes: 0),
      throwsFormatException,
    );
    expect(await source.readAsBytes(), [255, 255, 255, 127, 0]);
  });
}
