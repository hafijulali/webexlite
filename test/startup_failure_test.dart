import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/services/startup_failure.dart';
import 'package:webexlite/init.dart' as app;

class _ClosingCoordinator extends Fake implements AccountCoordinator {
  _ClosingCoordinator({this.failure});
  final Object? failure;
  int closes = 0;

  @override
  Future<void> close() async {
    closes++;
    if (failure != null) throw failure!;
  }
}

class _SensitiveError implements Exception {
  @override
  String toString() => throw StateError('must not stringify private errors');
}

void main() {
  test('safe diagnostics use phase, kind and type without exception text', () {
    final failure =
        StartupFailure.capture(StartupPhase.configuration, _SensitiveError());
    expect(failure.phase, StartupPhase.configuration);
    expect(failure.kind, StartupFailureKind.configuration);
    expect(failure.errorType, '_SensitiveError');
    expect(failure.diagnostic,
        'startup phase=configuration kind=configuration errorType=_SensitiveError');
    expect(failure.toString(), failure.diagnostic);
    expect(failure.message, isNot(contains('another')));
  });

  test('nested startup wrappers preserve the innermost typed failure',
      () async {
    final failure = StartupFailure.capture(
        StartupPhase.legacyDatabase, StateError('private'));
    expect(
        StartupFailure.capture(StartupPhase.services, failure), same(failure));
    await expectLater(
        startupPhase(StartupPhase.services, () async => throw failure),
        throwsA(same(failure)));
  });

  test('only typed ownership conflict reports another writer', () {
    final conflict = StartupFailure.capture(StartupPhase.databaseInitialization,
        StorageOwnershipFailure(conflict: true));
    expect(conflict.phase, StartupPhase.ownership);
    expect(conflict.kind, StartupFailureKind.ownershipConflict);
    expect(conflict.message, contains('another'));

    final unavailable = StartupFailure.capture(
        StartupPhase.ownership, StorageOwnershipFailure(conflict: false));
    expect(unavailable.kind, StartupFailureKind.ownershipUnavailable);
    expect(unavailable.message, isNot(contains('another')));

    final untyped = StartupFailure.capture(
        StartupPhase.ownership, StateError('already open in another process'));
    expect(untyped.kind, StartupFailureKind.ownershipUnavailable);
  });

  test('vault classification survives an outer account catalog phase', () {
    final failure = StartupFailure.capture(
        StartupPhase.accountCatalog, CredentialVaultFailure());
    expect(failure.phase, StartupPhase.credentialVault);
    expect(failure.kind, StartupFailureKind.credentialVault);
    expect(failure.message, isNot(contains('another')));
    expect(CredentialVaultFailure(), isA<StateError>());
    expect(
        StartupFailure.capture(StartupPhase.accountCatalog,
                CredentialVaultFailure(sourceType: 'PlatformException'))
            .errorType,
        'PlatformException');
    expect(
        StartupFailure.capture(
                StartupPhase.ownership,
                StorageOwnershipFailure(
                    conflict: false, sourceType: 'FileSystemException'))
            .errorType,
        'FileSystemException');
  });

  test('boundaries distinguish storage configuration and services failures',
      () {
    for (final phase in [
      StartupPhase.databaseInitialization,
      StartupPhase.legacyDatabase,
      StartupPhase.accountCatalog,
      StartupPhase.restoreControl,
      StartupPhase.accountRecovery,
      StartupPhase.settings,
    ]) {
      expect(StartupFailure.capture(phase, StateError('private')).kind,
          StartupFailureKind.storage);
    }
    for (final phase in [
      StartupPhase.configuration,
      StartupPhase.environment,
    ]) {
      expect(StartupFailure.capture(phase, StateError('private')).kind,
          StartupFailureKind.configuration);
    }
    expect(
        StartupFailure.capture(StartupPhase.services, StateError('private'))
            .kind,
        StartupFailureKind.services);
    expect(
        StartupFailure.capture(StartupPhase.bootstrap, StateError('private'))
            .kind,
        StartupFailureKind.unexpected);
  });

  test('phase wrapper returns successful results', () async {
    expect(await startupPhase(StartupPhase.settings, () async => 42), 42);
  });

  test('retry safety is explicit, not inferred from a repeated logging phase',
      () async {
    final beforeStorage = StartupFailure.capture(
        StartupPhase.logging, StateError('synthetic logger initialization'),
        retrySafe: true);
    final afterStorage = StartupFailure.capture(
        StartupPhase.logging, StateError('synthetic final logging'));
    expect(beforeStorage.retrySafe, isTrue);
    expect(afterStorage.retrySafe, isFalse);
    expect(beforeStorage.phase, afterStorage.phase);
    expect(
        StartupFailure.capture(StartupPhase.services, afterStorage,
            retrySafe: true),
        same(afterStorage));
    await expectLater(
        startupPhase<void>(StartupPhase.logging,
            () async => throw StateError('synthetic early logger'),
            retrySafe: true),
        throwsA(isA<StartupFailure>()
            .having((failure) => failure.retrySafe, 'retrySafe', isTrue)));
    await expectLater(
        startupPhase<void>(
            StartupPhase.configuration, () async => throw afterStorage,
            retrySafe: true),
        throwsA(isA<StartupFailure>()
            .having((failure) => failure.retrySafe, 'retrySafe', isFalse)));
  });

  test('phase wrapper captures synchronous and asynchronous failures',
      () async {
    for (final asynchronous in [false, true]) {
      await expectLater(
          startupPhase<int>(StartupPhase.environment, () {
            if (asynchronous) return Future<int>.error(_SensitiveError());
            throw _SensitiveError();
          }),
          throwsA(isA<StartupFailure>()
              .having(
                  (failure) => failure.phase, 'phase', StartupPhase.environment)
              .having(
                  (failure) => failure.errorType, 'type', '_SensitiveError')));
    }
  });

  test(
      'startup exit stops the coordinator without invoking stored OAuth cleanup',
      () async {
    final coordinator = _ClosingCoordinator();
    final generation = app.currentAccountGeneration;
    var oauthCalls = 0;
    app.accountCoordinator = coordinator;
    app.cancelPendingAccountOAuth = () async => oauthCalls++;
    addTearDown(() {
      app.accountCoordinator = null;
      app.cancelPendingAccountOAuth = null;
    });
    await app.stopServicesForStartupExit();
    expect(coordinator.closes, 1);
    expect(app.currentAccountGeneration, greaterThan(generation));
    expect(app.activeWebexApi.value, isNull);
    expect(app.accountCoordinator, isNull);
    expect(oauthCalls, 0);
  });

  test('startup exit failure propagates instead of claiming quiescence',
      () async {
    final error = StateError('synthetic-stop-failure');
    final coordinator = _ClosingCoordinator(failure: error);
    app.accountCoordinator = coordinator;
    addTearDown(() => app.accountCoordinator = null);
    await expectLater(app.stopServicesForStartupExit(), throwsA(same(error)));
    expect(coordinator.closes, 1);
  });
}
