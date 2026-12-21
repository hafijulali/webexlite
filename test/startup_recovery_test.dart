import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/core/services/startup_platform_contract.dart';
import 'package:webexlite/core/services/startup_recovery.dart';

class _Platform implements StartupPlatformActions {
  final events = <String>[];
  bool allowed = true;
  @override
  bool get canExit => allowed;
  @override
  bool get supportsLocalReset => allowed;
  @override
  String get reopenGuidance => 'Reopen manually.';
  @override
  Future<void> exitOrRestart() async => events.add('exit');
  @override
  Future<void> resetLocalData() async => events.add('reset');
}

void main() {
  late _Platform platform;
  late StartupRecoveryController recovery;

  setUp(() {
    platform = _Platform();
    recovery = StartupRecoveryController(
      platform: platform,
      stopServices: () async => platform.events.add('stop'),
      closeStorage: () async => platform.events.add('close'),
      releaseOwnership: () async => platform.events.add('release'),
      acquireOwnership: () async => platform.events.add('acquire'),
    );
  });

  test('exit closes successful writers before releasing ownership', () async {
    await recovery.exit(StartupFailure.capture(
        StartupPhase.contextMenus, StateError('synthetic')));
    expect(platform.events, ['stop', 'close', 'release', 'exit']);
  });

  test('failed database startup holds ownership until process exit', () async {
    await recovery.exit(StartupFailure.capture(
        StartupPhase.accountCatalog, StateError('synthetic')));
    expect(platform.events, ['stop', 'close', 'exit']);
  });

  test('failed service cleanup never closes live writers but still exits',
      () async {
    recovery = StartupRecoveryController(
      platform: platform,
      stopServices: () async => throw StateError('private-test-value'),
      closeStorage: () async => platform.events.add('close'),
      releaseOwnership: () async => platform.events.add('release'),
      acquireOwnership: () async => platform.events.add('acquire'),
    );
    await recovery.exit(
        StartupFailure.capture(StartupPhase.services, StateError('synthetic')));
    expect(platform.events, ['exit']);
  });

  test(
      'reset requires confirmation and keeps the ownership lock until OS reset',
      () async {
    await expectLater(
        recovery.resetLocalData(confirmed: false), throwsStateError);
    expect(platform.events, isEmpty);
    await recovery.resetLocalData(confirmed: true);
    expect(platform.events, ['acquire', 'stop', 'close', 'reset']);
  });

  test('another owner prevents reset without any data cleanup', () async {
    recovery = StartupRecoveryController(
      platform: platform,
      stopServices: () async => platform.events.add('stop'),
      closeStorage: () async => platform.events.add('close'),
      releaseOwnership: () async => platform.events.add('release'),
      acquireOwnership: () async => throw StateError('synthetic conflict'),
    );
    await expectLater(
        recovery.resetLocalData(confirmed: true), throwsStateError);
    expect(platform.events, isEmpty);
  });

  test('iOS does not tear down data or invoke programmatic exit/reset',
      () async {
    platform.allowed = false;
    await recovery.exit(
        StartupFailure.capture(StartupPhase.services, StateError('synthetic')));
    await expectLater(
        recovery.resetLocalData(confirmed: true), throwsUnsupportedError);
    expect(platform.events, isEmpty);
  });

  test('duplicate Exit cannot run a second cleanup or reset in parallel',
      () async {
    final stopped = Completer<void>();
    recovery = StartupRecoveryController(
      platform: platform,
      stopServices: () => stopped.future,
      closeStorage: () async => platform.events.add('close'),
      releaseOwnership: () async => platform.events.add('release'),
      acquireOwnership: () async => platform.events.add('acquire'),
    );
    final failure = StartupFailure.capture(
        StartupPhase.accountCatalog, StateError('synthetic'));
    final first = recovery.exit(failure);
    final second = recovery.exit(failure);
    stopped.complete();
    await Future.wait([first, second]);
    expect(platform.events, ['close', 'exit']);
  });
}
