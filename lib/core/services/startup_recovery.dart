import 'dart:async';

import 'startup_failure.dart';
import 'startup_platform_contract.dart';

/// Recovery actions never retry a partially opened Hive writer in this process.
class StartupRecoveryController {
  StartupRecoveryController({
    required this.platform,
    required this.stopServices,
    required this.closeStorage,
    required this.releaseOwnership,
    required this.acquireOwnership,
    this.onDiagnostic,
    this.cleanupTimeout = const Duration(seconds: 4),
  });

  final StartupPlatformActions platform;
  final Future<void> Function() stopServices;
  final Future<void> Function() closeStorage;
  final Future<void> Function() releaseOwnership;
  final Future<void> Function() acquireOwnership;
  final void Function(String)? onDiagnostic;
  final Duration cleanupTimeout;
  Future<void>? _running;

  Future<void> _exclusive(Future<void> Function() action) => _running ??=
      Future<void>.sync(action).whenComplete(() => _running = null);

  Future<void> exit(StartupFailure failure) => _exclusive(() async {
        if (!platform.canExit) return;
        // If stopping fails, do not close storage under a potentially live
        // writer. Process termination/reload remains the safe final boundary.
        try {
          await stopServices().timeout(cleanupTimeout);
          await closeStorage().timeout(cleanupTimeout);
          if (const {
            StartupPhase.contextMenus,
            StartupPhase.settings,
            StartupPhase.services,
            StartupPhase.accountRecovery,
          }.contains(failure.phase)) {
            await releaseOwnership().timeout(cleanupTimeout);
          }
          // A failed Hive open can own an unregistered, asynchronously closing
          // handle. Keep the OS ownership lock until the process really exits.
        } catch (error) {
          onDiagnostic?.call(
              StartupFailure.capture(StartupPhase.services, error).diagnostic);
        }
        await platform.exitOrRestart();
      });

  Future<void> resetLocalData({required bool confirmed}) {
    if (!confirmed) {
      return Future.error(StateError('Local reset requires confirmation.'));
    }
    if (!platform.supportsLocalReset) {
      return Future.error(UnsupportedError('Local reset is unavailable.'));
    }
    return _exclusive(() async {
      // Never clear another writer's data. Keep ownership until Android's
      // OS-managed reset terminates this package and all of its writers.
      await acquireOwnership().timeout(cleanupTimeout);
      await stopServices().timeout(cleanupTimeout);
      await closeStorage().timeout(cleanupTimeout);
      await platform.resetLocalData();
    });
  }
}
