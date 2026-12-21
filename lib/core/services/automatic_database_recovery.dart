import 'dart:async';
import 'dart:io' show FileSystemException;

import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';

import 'startup_failure.dart';
import 'database_capacity.dart';

/// Installed only in the normal Android process. An independent native
/// recovery process waits for this process to die before painting its UI.
AutomaticDatabaseRecovery? databaseRecovery;

class AutomaticDatabaseRecovery {
  AutomaticDatabaseRecovery(Future<void> Function() launch)
      : this.withDiagnostics((_) => launch());

  AutomaticDatabaseRecovery.withDiagnostics(this._launch);

  final Future<void> Function(StartupFailure) _launch;
  StartupFailure? _failure;

  bool get requested => _failure != null;

  bool enter(StartupFailure failure) {
    if (!failure.requiresNoDatabaseRecovery) return false;
    if (_failure == null) {
      _failure = failure.withObservedBreadcrumbs();
      debugPrint(failure.diagnostic);
      unawaited(_launchSafely(_failure!));
    }
    return true;
  }

  void checkAccess() {
    final failure = _failure;
    if (failure != null) throw failure;
  }

  Future<void> _launchSafely(StartupFailure failure) async {
    try {
      await _launch(failure);
    } catch (_) {
      // Keep the process fenced. The manual shortcut remains available.
      debugPrint('WebexLite could not launch automatic read-only recovery.');
    }
  }
}

bool isDatabaseIoFailure(Object error) {
  if (error is DatabaseCapacityFailure) return false;
  if (error is FileSystemException) {
    // Keep transient failures such as ENOSPC, EAGAIN and EINTR on their
    // existing error path. These codes describe inaccessible/broken storage
    // on Android: EPERM, EIO, EACCES, ENODEV, ENOTDIR and EROFS.
    return const {1, 5, 13, 19, 20, 30}.contains(error.osError?.errorCode);
  }
  if (error is HiveError) {
    final message = error.message;
    return message.startsWith('Wrong checksum') ||
        message.startsWith('Could not read value from box.') ||
        message == 'Unsupported key type. Frame might be corrupted.';
  }
  return error is FormatException;
}

/// Run an operation which already owns recovery/rollback for its database
/// failure. After that policy is exhausted, it explicitly reports the failure.
final Object _localDatabaseRecovery = Object();

Future<T> withLocalDatabaseRecovery<T>(Future<T> Function() operation) async {
  final scope = _LocalDatabaseRecovery();
  try {
    return await runZoned(operation,
        zoneValues: {_localDatabaseRecovery: scope});
  } finally {
    scope.active = false;
  }
}

class _LocalDatabaseRecovery {
  bool active = true;
}

void reportDatabaseIoFailure(Object error) {
  if ((Zone.current[_localDatabaseRecovery] as _LocalDatabaseRecovery?)
              ?.active !=
          true &&
      isDatabaseIoFailure(error)) {
    reportTerminalDatabaseFailure(error);
  }
}

void reportTerminalDatabaseFailure(Object error,
    {StartupPhase phase = StartupPhase.databaseRuntime}) {
  databaseRecovery?.enter(StartupFailure.capture(phase, error));
}
