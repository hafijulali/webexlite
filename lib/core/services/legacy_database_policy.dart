/// Rollout switch for the old unscoped stores and credential adoption.
/// The device settings, encrypted catalog, restore control, and account-scoped
/// stores remain active, including older record formats inside those stores.
bool useLegacyDatabases = false;

void requireLegacyDatabases() {
  if (!useLegacyDatabases) {
    throw StateError('Legacy databases are disabled.');
  }
}

void checkLegacyBackupAllowed() {
  if (!useLegacyDatabases) {
    throw const FormatException('Legacy-only backups are disabled.');
  }
}
