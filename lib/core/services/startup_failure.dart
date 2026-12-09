enum StartupPhase {
  bootstrap,
  configuration,
  logging,
  environment,
  ownership,
  databaseInitialization,
  legacyDatabase,
  credentialVault,
  accountCatalog,
  restoreControl,
  settings,
  contextMenus,
  accountRecovery,
  services,
}

enum StartupFailureKind {
  ownershipConflict,
  ownershipUnavailable,
  credentialVault,
  storage,
  configuration,
  services,
  unexpected,
}

class StorageOwnershipFailure extends StateError {
  StorageOwnershipFailure({required this.conflict, this.sourceType})
      : super(conflict
            ? 'Another WebexLite instance owns this storage profile.'
            : 'Exclusive access to local storage is unavailable.');

  final bool conflict;
  final String? sourceType;
}

class CredentialVaultFailure extends StateError {
  CredentialVaultFailure({this.sourceType})
      : super('The account credential vault is unavailable. '
            'No account database was replaced.');

  final String? sourceType;
}

/// Safe diagnostic metadata, never exception messages, paths or credentials.
class StartupFailure implements Exception {
  const StartupFailure._(this.phase, this.kind, this.errorType,
      {this.retrySafe = false});

  final StartupPhase phase;
  final StartupFailureKind kind;
  final String errorType;

  /// True only when the failing operation is known to precede storage ownership
  /// and every database open. Phase alone is not a cleanup/retry proof.
  final bool retrySafe;

  static StartupFailure capture(StartupPhase phase, Object error,
      {bool retrySafe = false}) {
    if (error is StartupFailure) return error;
    final StartupFailureKind kind;
    if (error is StorageOwnershipFailure) {
      phase = StartupPhase.ownership;
      kind = error.conflict
          ? StartupFailureKind.ownershipConflict
          : StartupFailureKind.ownershipUnavailable;
    } else if (error is CredentialVaultFailure) {
      phase = StartupPhase.credentialVault;
      kind = StartupFailureKind.credentialVault;
    } else {
      kind = switch (phase) {
        StartupPhase.ownership => StartupFailureKind.ownershipUnavailable,
        StartupPhase.credentialVault => StartupFailureKind.credentialVault,
        StartupPhase.configuration ||
        StartupPhase.environment =>
          StartupFailureKind.configuration,
        StartupPhase.logging ||
        StartupPhase.databaseInitialization ||
        StartupPhase.legacyDatabase ||
        StartupPhase.accountCatalog ||
        StartupPhase.restoreControl ||
        StartupPhase.settings ||
        StartupPhase.accountRecovery =>
          StartupFailureKind.storage,
        StartupPhase.contextMenus ||
        StartupPhase.services =>
          StartupFailureKind.services,
        StartupPhase.bootstrap => StartupFailureKind.unexpected,
      };
    }
    final sourceType = switch (error) {
      StorageOwnershipFailure() => error.sourceType,
      CredentialVaultFailure() => error.sourceType,
      _ => null,
    };
    return StartupFailure._(
        phase, kind, sourceType ?? error.runtimeType.toString(),
        retrySafe: retrySafe);
  }

  String get diagnostic =>
      'startup phase=${phase.name} kind=${kind.name} errorType=$errorType';

  String get message {
    if (kind == StartupFailureKind.ownershipConflict) {
      return 'Local storage is being used by another WebexLite instance. '
          'Close it, then reopen this app.';
    }
    return switch (phase) {
      StartupPhase.configuration =>
        'WebexLite could not load its application configuration.',
      StartupPhase.logging =>
        'WebexLite could not initialize application logging.',
      StartupPhase.environment =>
        'WebexLite could not load its application environment.',
      StartupPhase.ownership =>
        'WebexLite could not obtain exclusive access to local storage.',
      StartupPhase.databaseInitialization =>
        'WebexLite could not initialize local storage.',
      StartupPhase.legacyDatabase =>
        'WebexLite could not open a local database.',
      StartupPhase.credentialVault =>
        'WebexLite could not access its protected account credentials.',
      StartupPhase.accountCatalog =>
        'WebexLite could not open the saved account catalog.',
      StartupPhase.restoreControl =>
        'WebexLite could not open backup recovery metadata.',
      StartupPhase.settings => 'WebexLite could not read application settings.',
      StartupPhase.contextMenus =>
        'WebexLite could not configure platform integration.',
      StartupPhase.accountRecovery =>
        'WebexLite could not recover its saved account metadata.',
      StartupPhase.services =>
        'WebexLite could not initialize account services.',
      StartupPhase.bootstrap => 'WebexLite could not start safely.',
    };
  }

  @override
  String toString() => diagnostic;
}

Future<T> startupPhase<T>(StartupPhase phase, Future<T> Function() operation,
    {bool retrySafe = false}) async {
  try {
    return await operation();
  } catch (error, stack) {
    Error.throwWithStackTrace(
        StartupFailure.capture(phase, error, retrySafe: retrySafe), stack);
  }
}
