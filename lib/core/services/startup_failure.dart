import 'settings_issue.dart';
import 'database_capacity.dart';

enum StartupBreadcrumb {
  writerAcquired('Exclusive storage lock acquired.'),
  restoreControlOpened('Restore control opened.'),
  checkingSettings('Checking the settings journal.'),
  settingsJournalReady('Settings journal checks passed.'),
  openingSettings('Opening the settings database.'),
  settingsOpened('Settings database opened.'),
  accountCatalogOpened('Account catalog opened.');

  const StartupBreadcrumb(this.label);
  final String label;
}

/// Fixed milestones observed in this normal process. Never reads a log file.
class StartupBreadcrumbs {
  static const limit = 6;
  static const maxObservedSettingsBytes = 1 << 40;
  static final _recent = <StartupBreadcrumb>[];
  static int? _settingsBytes;

  static void observeSettingsSize(int bytes) {
    if (bytes >= 0 && bytes <= maxObservedSettingsBytes) {
      _settingsBytes = bytes;
    }
  }

  static void record(StartupBreadcrumb breadcrumb) {
    if (_recent.length == limit) _recent.removeAt(0);
    _recent.add(breadcrumb);
  }

  static List<StartupBreadcrumb> snapshot() => List.unmodifiable(_recent);
  static void clear() {
    _recent.clear();
    _settingsBytes = null;
  }
}

enum StartupPhase {
  bootstrap,
  configuration,
  logging,
  environment,
  ownership,
  databaseInitialization,
  legacyDatabase,
  protectedSettings,
  credentialVault,
  accountCatalog,
  restoreControl,
  settings,
  contextMenus,
  accountRecovery,
  databaseRuntime,
  services,
  readOnlyRecovery,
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

enum CredentialVaultReason {
  missingExistingKey,
  invalidGeneratedKey,
  writeVerificationFailed,
  invalidStoredKey,
  operationTimedOut,
}

class CredentialVaultFailure extends StateError {
  CredentialVaultFailure({this.sourceType, this.reason, this.osStatus})
      : super('The account credential vault is unavailable. '
            'No account database was replaced.');

  final String? sourceType;
  final CredentialVaultReason? reason;
  final int? osStatus;
}

/// Safe diagnostic metadata, never exception messages, paths or credentials.
class StartupFailure implements Exception {
  const StartupFailure._(this.phase, this.kind, this.errorType,
      {this.retrySafe = false,
      this.settingsIssue,
      this.capacityIssue,
      this.vaultReason,
      this.vaultOSStatus,
      this.breadcrumbs = const [],
      this.observedSettingsBytes});

  final StartupPhase phase;
  final StartupFailureKind kind;
  final String errorType;
  final SettingsIssue? settingsIssue;
  final DatabaseCapacityFailure? capacityIssue;
  final CredentialVaultReason? vaultReason;
  final int? vaultOSStatus;
  final List<StartupBreadcrumb> breadcrumbs;
  final int? observedSettingsBytes;

  /// True only when the failing operation is known to precede storage ownership
  /// and every database open. Phase alone is not a cleanup/retry proof.
  final bool retrySafe;

  const StartupFailure.readOnlyRecovery()
      : this._(StartupPhase.readOnlyRecovery, StartupFailureKind.storage,
            'NotAttempted');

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
        StartupPhase.protectedSettings ||
        StartupPhase.accountCatalog ||
        StartupPhase.restoreControl ||
        StartupPhase.settings ||
        StartupPhase.accountRecovery ||
        StartupPhase.databaseRuntime =>
          StartupFailureKind.storage,
        StartupPhase.readOnlyRecovery => StartupFailureKind.storage,
        StartupPhase.contextMenus ||
        StartupPhase.services =>
          StartupFailureKind.services,
        StartupPhase.bootstrap => StartupFailureKind.unexpected,
      };
    }
    final sourceType = switch (error) {
      StorageOwnershipFailure() => error.sourceType,
      CredentialVaultFailure() => error.sourceType,
      SettingsIssue() => 'FormatException',
      DatabaseCapacityFailure() => 'DatabaseCapacityFailure',
      _ => null,
    };
    return StartupFailure._(
        phase, kind, sourceType ?? error.runtimeType.toString(),
        retrySafe: retrySafe,
        settingsIssue: error is SettingsIssue ? error : null,
        capacityIssue: error is DatabaseCapacityFailure ? error : null,
        vaultReason: error is CredentialVaultFailure ? error.reason : null,
        vaultOSStatus: error is CredentialVaultFailure ? error.osStatus : null);
  }

  // The caller must own the failed operation and exhaust its fallback before
  // reporting a runtime failure. A generic service or logging failure is not
  // evidence that the app cannot safely use its databases.
  bool get requiresNoDatabaseRecovery =>
      !retrySafe &&
      switch (phase) {
        StartupPhase.ownership ||
        StartupPhase.databaseInitialization ||
        StartupPhase.protectedSettings ||
        StartupPhase.credentialVault ||
        StartupPhase.legacyDatabase ||
        StartupPhase.accountCatalog ||
        StartupPhase.restoreControl ||
        StartupPhase.settings ||
        StartupPhase.accountRecovery ||
        StartupPhase.databaseRuntime =>
          true,
        _ => false,
      };

  String get diagnostic =>
      'startup phase=${phase.name} kind=${kind.name} errorType=$errorType'
      '${settingsIssue == null ? "" : "\n${settingsIssue!.detail}"}'
      '${vaultReason == null ? "" : " vaultReason=${vaultReason!.name}"}'
      '${vaultOSStatus == null ? "" : " osStatus=$vaultOSStatus"}'
      '${capacityIssue == null ? "" : "\n${capacityIssue!.diagnostic}"}';

  static const _safeTypes = {
    'FormatException',
    'SettingsIssue',
    'HiveError',
    'FileSystemException',
    'StorageOwnershipFailure',
    'CredentialVaultFailure',
    'PlatformException',
    'StateError',
    'TypeError',
    'ArgumentError',
    'UnsupportedError',
    'DatabaseError',
    'DatabaseCapacityFailure',
    'NotAttempted',
  };

  String get _safeErrorType =>
      _safeTypes.contains(errorType) ? errorType : 'DatabaseError';

  bool get hasDiagnostic => phase != StartupPhase.readOnlyRecovery;

  String get displayDiagnostic =>
      'startup phase=${phase.name} kind=${kind.name} errorType=$_safeErrorType'
      '${settingsIssue == null ? "" : "\n${settingsIssue!.detail}"}'
      '${vaultReason == null ? "" : " vaultReason=${vaultReason!.name}"}'
      '${vaultOSStatus == null ? "" : " osStatus=$vaultOSStatus"}'
      '${capacityIssue == null ? "" : "\n${capacityIssue!.diagnostic}"}';

  StartupFailure withObservedBreadcrumbs() =>
      StartupFailure._(phase, kind, errorType,
          retrySafe: retrySafe,
          settingsIssue: settingsIssue,
          capacityIssue: capacityIssue,
          vaultReason: vaultReason,
          vaultOSStatus: vaultOSStatus,
          breadcrumbs: StartupBreadcrumbs.snapshot(),
          observedSettingsBytes: StartupBreadcrumbs._settingsBytes);

  String get recoveryParameters {
    final trail = breadcrumbs.map((item) => item.index).join();
    final size = observedSettingsBytes;
    final observations = size == null ? trail : '$trail-$size';
    return '${phase.name}/${kind.name}/$_safeErrorType'
        '${settingsIssue == null ? "" : "/${settingsIssue!.encode()}"}'
        '${capacityIssue == null ? "" : "/cap/${capacityIssue!.wire}"}'
        '${observations.isEmpty ? "" : "/trail/$observations"}';
  }

  static StartupFailure fromRecoveryParameters(List<String> parts) {
    final hasTrail = parts.length >= 2 && parts[parts.length - 2] == 'trail';
    final withoutTrail = hasTrail ? parts.sublist(0, parts.length - 2) : parts;
    final hasCapacity = withoutTrail.length == 12 && withoutTrail[3] == 'cap';
    final capacity = hasCapacity
        ? DatabaseCapacityFailure.fromWire(withoutTrail.skip(4).toList())
        : null;
    final fields = hasCapacity ? withoutTrail.sublist(0, 3) : withoutTrail;
    if ((hasCapacity && capacity == null) ||
        (fields.length != 3 && fields.length != 8)) {
      return const StartupFailure.readOnlyRecovery();
    }
    final observations = hasTrail ? parts.last.split('-') : const [''];
    if (observations.length > 2) return const StartupFailure.readOnlyRecovery();
    final trail = observations.first;
    final size =
        observations.length == 2 ? int.tryParse(observations.last) : null;
    if (observations.length == 2 &&
        (size == null ||
            size < 0 ||
            size > StartupBreadcrumbs.maxObservedSettingsBytes)) {
      return const StartupFailure.readOnlyRecovery();
    }
    if (hasTrail &&
        ((trail.isEmpty && size == null) ||
            trail.length > StartupBreadcrumbs.limit ||
            trail.codeUnits.any((code) =>
                code < 48 || code >= 48 + StartupBreadcrumb.values.length))) {
      return const StartupFailure.readOnlyRecovery();
    }
    final phases = StartupPhase.values.where((p) => p.name == fields[0]);
    final kinds = StartupFailureKind.values.where((k) => k.name == fields[1]);
    if (phases.isEmpty || kinds.isEmpty) {
      return const StartupFailure.readOnlyRecovery();
    }
    final candidate = StartupFailure._(phases.first, kinds.first, fields[2],
        settingsIssue: SettingsIssue.decode(fields.skip(3).toList()),
        capacityIssue: capacity,
        observedSettingsBytes: size,
        breadcrumbs: List.unmodifiable(trail.codeUnits
            .map((code) => StartupBreadcrumb.values[code - 48])));
    if (!candidate.requiresNoDatabaseRecovery ||
        candidate.recoveryParameters != parts.join('/')) {
      return const StartupFailure.readOnlyRecovery();
    }
    return candidate;
  }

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
      StartupPhase.protectedSettings =>
        'WebexLite could not safely open saved settings. Clearing downloaded '
            'chats cannot repair this store.',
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
      StartupPhase.databaseRuntime =>
        'WebexLite could not safely access local storage.',
      StartupPhase.readOnlyRecovery =>
        'Read-only recovery is active. WebexLite has not opened local storage '
            'or connected to services. Close recovery before trying normal startup.',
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
