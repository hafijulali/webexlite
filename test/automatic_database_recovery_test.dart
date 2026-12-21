import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_repository.dart';
import 'package:webexlite/core/services/automatic_database_recovery.dart';
import 'package:webexlite/core/services/protected_database_box.dart';
import 'package:webexlite/core/services/startup_failure.dart';

const inaccessible = FileSystemException(
    'synthetic storage failure', '', OSError('Permission denied', 13));

class _Box extends Fake implements Box<dynamic> {
  final valuesByKey = <dynamic, dynamic>{};
  Object? readFailure;
  final writeFailures = <String, Object>{};
  var reads = 0;
  var writes = 0;

  @override
  Iterable<dynamic> get keys => valuesByKey.keys;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads++;
    if (readFailure case final error?) throw error;
    return valuesByKey[key] ?? defaultValue;
  }

  @override
  Future<void> put(dynamic key, dynamic value) async {
    writes++;
    if (writeFailures.remove(key) case final error?) throw error;
    valuesByKey[key] = value;
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    valuesByKey.addAll(entries);
  }

  @override
  Future<void> delete(dynamic key) async {
    valuesByKey.remove(key);
  }

  @override
  Future<void> deleteAll(Iterable<dynamic> keys) async {
    keys.toList().forEach(valuesByKey.remove);
  }

  @override
  Future<void> flush() async {}
}

void main() {
  var launches = 0;
  setUp(() {
    launches = 0;
    databaseRecovery = AutomaticDatabaseRecovery(() async {
      launches++;
    });
  });
  tearDown(() => databaseRecovery = null);

  test(
      'handoff keeps only the last observed milestones and rejects an invalid trail',
      () async {
    StartupBreadcrumbs.clear();
    addTearDown(StartupBreadcrumbs.clear);
    for (final step in StartupBreadcrumb.values) {
      StartupBreadcrumbs.record(step);
    }
    String? wire;
    final controller =
        AutomaticDatabaseRecovery.withDiagnostics((failure) async {
      wire = failure.recoveryParameters;
    });
    expect(
        controller.enter(StartupFailure.capture(StartupPhase.protectedSettings,
            const FormatException('must never be on the wire'))),
        isTrue);
    StartupBreadcrumbs.clear();
    final fields = wire!.split('/');
    final diagnostic = StartupFailure.fromRecoveryParameters(fields);
    expect(diagnostic.breadcrumbs, StartupBreadcrumb.values.skip(1).toList());
    expect(wire, isNot(contains('must never')));
    expect(
        StartupFailure.fromRecoveryParameters([
          ...fields.take(fields.length - 1),
          '9999999',
        ]).hasDiagnostic,
        isFalse);
  });

  test('required runtime read failure latches before another box operation',
      () {
    final raw = _Box()..readFailure = const FormatException('corrupt record');
    final protected = ProtectedDatabaseBox(raw);
    expect(() => protected.get('setting'), throwsFormatException);
    expect(launches, 1);
    expect(() => protected.get('setting'), throwsA(isA<StartupFailure>()));
    expect(raw.reads, 1);
    expect(
        databaseRecovery!.enter(StartupFailure.capture(
            StartupPhase.protectedSettings, const FormatException())),
        isTrue);
    expect(launches, 1);
  });

  test('runtime write error fences subsequent writes including another box',
      () async {
    final raw = _Box()..writeFailures['setting'] = inaccessible;
    final protected = ProtectedDatabaseBox(raw);
    final other = _Box();
    await expectLater(protected.put('setting', 1), throwsA(same(inaccessible)));
    await expectLater(ProtectedDatabaseBox(other).put('draft', 'synthetic'),
        throwsA(isA<StartupFailure>()));
    expect(raw.writes, 1);
    expect(other.writes, 0);
    expect(launches, 1);
  });

  test('temporary disk exhaustion and caller errors retain the normal path',
      () async {
    final raw = _Box()
      ..writeFailures['badValue'] = HiveError('Cannot write, unknown type: X.')
      ..writeFailures['setting'] = const FileSystemException(
          'synthetic', '', OSError('No space left on device', 28));
    final protected = ProtectedDatabaseBox(raw);
    await expectLater(
        protected.put('badValue', Object()), throwsA(isA<HiveError>()));
    await expectLater(
        protected.put('setting', 1), throwsA(isA<FileSystemException>()));
    await protected.put('setting', 2);
    expect(protected.get('setting'), 2);
    expect(launches, 0);
  });

  test(
      'callbacks registered during restore report failures after its scope ends',
      () async {
    final resume = Completer<void>();
    late Future<void> callback;
    await withLocalDatabaseRecovery(() async {
      callback =
          resume.future.then((_) => reportDatabaseIoFailure(inaccessible));
      reportDatabaseIoFailure(inaccessible);
      expect(launches, 0);
    });
    resume.complete();
    await callback;
    expect(launches, 1);
  });

  test('verified account rollback does not launch recovery', () async {
    final settings = _Box()
      ..writeFailures[AccountRepository.stateKey] = inaccessible;
    final catalog = _Box();
    final repository = AccountRepository(
        accountsBox: ProtectedDatabaseBox(catalog),
        settingsBox: ProtectedDatabaseBox(settings));
    await expectLater(repository.replaceRecords({}, const AccountState()),
        throwsA(same(inaccessible)));
    expect(launches, 0);
    expect(catalog.valuesByKey, isEmpty);
    await repository.replaceRecords({}, const AccountState());
    expect(launches, 0);
  });

  test('failure to restore account authority invokes a single handoff',
      () async {
    final settings = _Box()
      ..writeFailures[AccountRepository.stateKey] = inaccessible;
    final catalog = _Box()
      ..writeFailures[AccountRepository.journalKey] = inaccessible;
    // Fail the initial journal write; the subsequent rollback advances far
    // enough to fail persisting the previous selected-account state.
    final repository = AccountRepository(
        accountsBox: ProtectedDatabaseBox(catalog),
        settingsBox: ProtectedDatabaseBox(settings));
    await expectLater(repository.replaceRecords({}, const AccountState()),
        throwsA(same(inaccessible)));
    final writes = catalog.writes;
    expect(launches, 1);
    await expectLater(repository.replaceRecords({}, const AccountState()),
        throwsA(isA<StartupFailure>()));
    expect(launches, 1);
    expect(catalog.writes, writes);
  });
}
