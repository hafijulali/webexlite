/// OS actions only. Callers own confirmation and runtime cleanup before exit.
abstract interface class StartupPlatformActions {
  bool get supportsLocalReset;
  bool get canExit;
  String get reopenGuidance;

  Future<void> exitOrRestart();

  /// Android's OS-managed reset may terminate this app before replying.
  /// A successful reply means the request was accepted, not reset completion.
  Future<void> resetLocalData();
}
