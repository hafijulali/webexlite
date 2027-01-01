import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:uuid/uuid.dart';

import '../accounts/accounts.dart';
import 'chat_notification_preferences.dart';
import 'chat_sections.dart';
import 'history_storage.dart';
import 'legacy_database_policy.dart';

/// Converts an unbound backup credential to an ordinary account using its API identity.
class LegacyAccountMigration {
  LegacyAccountMigration(
      {required this.repository,
      required this.storage,
      required this.legacyBoxes,
      required this.verifyCredential,
      this.openLegacyBoxes,
      this.beforePublish});

  final AccountRepository repository;
  final AccountStorage storage;
  final Map<String, Box<dynamic>> legacyBoxes;
  final Future<VerifiedAccount> Function(Token) verifyCredential;
  final Future<Map<String, BoxBase<dynamic>>> Function()? openLegacyBoxes;
  final Future<void> Function()? beforePublish;
  static const _tokenKey = 'Token';
  static const importCompatibilityKey = 'legacyImportCompatibility';
  static const _handoffKey = 'legacyAccountHandoff';
  static const credentialSettingsKeys = {
    _tokenKey,
    importCompatibilityKey,
    _handoffKey,
  };

  /// New OAuth may establish an identity even when the old token had no saved
  /// person. Retire only the exact captured credential and undo on cancellation.
  LegacyCredentialHandoff captureHandoff() {
    requireLegacyDatabases();
    final settings = legacyBoxes['settings'];
    if (settings == null || !settings.isOpen) {
      throw StateError('Legacy settings are unavailable');
    }
    final original = _clone(settings.get(_tokenKey));
    final selectionRevision = repository.state.selectionRevision;
    var deleted = false;
    Future<bool> rollback(int expectedSelectionRevision) =>
        repository.runExclusive(() async {
          if (repository.state.selectionRevision != expectedSelectionRevision) {
            return false;
          }
          if (deleted && original != null && settings.get(_tokenKey) == null) {
            await settings.put(_tokenKey, original);
            await settings.flush();
          }
          return _equal(original, settings.get(_tokenKey)) &&
              repository.state.selectionRevision == expectedSelectionRevision;
        });

    return LegacyCredentialHandoff(
        rollback: rollback,
        isCurrent: () =>
            _equal(deleted ? null : original, settings.get(_tokenKey)),
        retire: (canWrite) async {
          void check() {
            if (!canWrite() ||
                !_equal(original, settings.get(_tokenKey)) ||
                repository.state.selectionRevision != selectionRevision) {
              throw StateError('Legacy sign-in handoff superseded');
            }
          }

          check();
          try {
            await beforePublish?.call();
            check();
            deleted = original != null;
            await settings.delete(_tokenKey);
            if (!canWrite()) throw StateError('Legacy sign-in canceled');
            await settings.flush();
            if (!canWrite()) throw StateError('Legacy sign-in canceled');
          } catch (_) {
            await rollback(selectionRevision);
            rethrow;
          }
        });
  }

  Future<bool> run() async {
    if (!useLegacyDatabases) return false;
    final settings = legacyBoxes['settings'];
    if (settings == null || !settings.isOpen) {
      throw StateError('Legacy settings are unavailable');
    }
    final original = _clone(settings.get(_tokenKey));
    if (original == null) return false;
    bool ownsCredential() => _equal(original, settings.get(_tokenKey));
    final Token token;
    try {
      if (original is! Map) throw const FormatException();
      token = Token.fromStorage(Map<String, dynamic>.from(original));
      if (token.accessToken.isEmpty) throw const FormatException();
    } catch (_) {
      // A malformed legacy credential is not evidence about any cached person.
      // Preserve all device preferences and legacy boxes for manual recovery.
      if (!ownsCredential()) throw StateError('Legacy credential changed');
      await settings.delete(_tokenKey);
      await settings.flush();
      return false;
    }

    final identityBox = legacyBoxes['currentuser'];
    final savedPerson = _clone(identityBox?.get('me'));
    var selectionRevision = repository.state.selectionRevision;
    var catalogRevision = repository.state.catalogRevision;
    bool canPublish() =>
        ownsCredential() &&
        _equal(savedPerson, identityBox?.get('me')) &&
        repository.state.selectionRevision == selectionRevision &&
        repository.state.catalogRevision == catalogRevision;
    void checkOwner() {
      if (!canPublish()) {
        throw StateError('Legacy account changed during migration');
      }
    }

    VerifiedAccount verified;
    try {
      verified = await verifyCredential(token);
    } catch (_) {
      checkOwner();
      return true;
    }
    checkOwner();

    final existing = repository.accounts
        .where((account) =>
            account.userId == verified.userId &&
            account.webexEnvironment == verified.webexEnvironment)
        .firstOrNull;
    late final AccountRecord account;
    if (existing != null) {
      // Existing namespaces retain their own data. An unbound backup is never
      // merged into them, even when the credential verifies to the same person.
      account = await repository.upsertVerified(verified, canWrite: canPublish);
    } else {
      final uid = const Uuid().v4();
      if (repository.get(uid) != null) {
        throw StateError('Account UID collision');
      }
      if (savedPerson is Map &&
          savedPerson['id'] == verified.userId &&
          verified.webexEnvironment == 'public') {
        final sources = await (openLegacyBoxes?.call() ??
            Future.value(<String, BoxBase<dynamic>>{...legacyBoxes}));
        final targets = await storage.openAll(uid);
        final preferences = targets['preferences']!;
        final sections = settings.get(ChatSections.storageKey);
        final notifications =
            settings.get(ChatNotificationPreferences.storageKey);
        final ownPolicy =
            notifications is Map ? notifications[verified.userId] : null;
        checkOwner();
        await preferences.putAll({
          if (sections is Map) ChatSections.storageKey: sections,
          if (ownPolicy is Map)
            ChatNotificationPreferences.storageKey: {
              verified.userId: ownPolicy
            },
        });
        await preferences.flush();
        checkOwner();
        final history = HistorySnapshotBudget();
        for (final entry in targets.entries) {
          final source = sources[entry.key];
          if (source == null || !source.isOpen) continue;
          final values = await history.read(source);
          checkOwner();
          if (entry.value.isNotEmpty) {
            throw StateError('Account store collision');
          }
          await HistorySnapshotBudget.putAll(entry.value, values);
          await entry.value.flush();
          checkOwner();
        }
      }
      account = await repository.adoptSavedCredential(
          AccountRecord(
              uid: uid,
              userId: verified.userId,
              webexEnvironment: verified.webexEnvironment,
              userEmail: verified.userEmail,
              displayName: verified.displayName,
              token: verified.token,
              credentialRevision: 1,
              authState: AccountAuthState.signedIn),
          canWrite: canPublish);
    }
    catalogRevision++;
    checkOwner();
    await beforePublish?.call();
    checkOwner();
    final changedSelection = repository.state.activeUid != account.uid;
    await repository.select(account.uid, canWrite: canPublish);
    if (changedSelection) selectionRevision++;
    await repository.runExclusive(() async {
      checkOwner();
      // Retire the exact input only after the canonical selection is durable.
      await settings.delete(_tokenKey);
      await settings.flush();
      await settings.delete(_handoffKey);
      await settings.delete(importCompatibilityKey);
      await settings.flush();
    });
    return false;
  }

  static dynamic _clone(dynamic value) {
    if (value is Map) {
      return {
        for (final entry in value.entries) entry.key: _clone(entry.value)
      };
    }
    if (value is List) return value.map(_clone).toList();
    return value;
  }

  static bool _equal(dynamic left, dynamic right) {
    if (left is Map && right is Map) {
      return left.length == right.length &&
          left.keys.every(
              (key) => right.containsKey(key) && _equal(left[key], right[key]));
    }
    if (left is List && right is List) {
      if (left.length != right.length) return false;
      for (var index = 0; index < left.length; index++) {
        if (!_equal(left[index], right[index])) return false;
      }
      return true;
    }
    return left == right;
  }
}
