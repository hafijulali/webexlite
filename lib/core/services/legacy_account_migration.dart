import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:uuid/uuid.dart';

import '../accounts/accounts.dart';

/// Adopts saved credentials without an online preflight. Legacy cache rows stay
/// quarantined; a cached person ID only seeds a new, empty account namespace.
class LegacyAccountMigration {
  LegacyAccountMigration(
      {required this.repository,
      required this.storage,
      required this.legacyBoxes,
      this.beforePublish});

  final AccountRepository repository;
  final AccountStorage storage;
  final Map<String, Box<dynamic>> legacyBoxes;
  final Future<void> Function()? beforePublish;
  static const _tokenKey = 'Token';
  static const importCompatibilityKey = 'legacyImportCompatibility';
  static const _handoffKey = 'legacyAccountHandoff';

  /// New OAuth may establish an identity even when the old token had no saved
  /// person. Retire only the exact captured credential and undo on cancellation.
  LegacyCredentialHandoff captureHandoff() {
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

    // Explicit legacy imports retain their original caches across restarts.
    // This marker never grants authority over any canonical account namespace.
    if (settings.get(importCompatibilityKey) == true &&
        repository.accounts.isEmpty &&
        repository.state.activeUid == null) {
      return true;
    }
    final identityBox = legacyBoxes['currentuser'];
    final savedPerson = _clone(identityBox?.get('me'));
    final userId = savedPerson is Map ? savedPerson['id'] : null;
    // A token alone cannot supply a Webex identity. Preserve it for explicit
    // new sign-in rather than inventing an ID or automatically calling /me.
    if (userId is! String || userId.trim().isEmpty) return true;
    final selectionRevision = repository.state.selectionRevision;
    bool canPublish() =>
        ownsCredential() &&
        _equal(savedPerson, identityBox?.get('me')) &&
        repository.state.selectionRevision == selectionRevision;
    void checkOwner() {
      if (!canPublish()) {
        throw StateError('Legacy account changed during migration');
      }
    }

    final savedHandoff = settings.get(_handoffKey);
    String? uid;
    try {
      if (savedHandoff is Map && savedHandoff['userId'] == userId) {
        final stagedUid = savedHandoff['uid'] as String;
        validateAccountUid(stagedUid);
        // A marker without its matching catalog row is unbound input (including
        // old archives), not permission to reopen an arbitrary on-disk UID.
        if (repository.get(stagedUid) != null) uid = stagedUid;
      }
    } catch (_) {
      // Ignore malformed stale handoff metadata, never use it as an identity.
    }
    if (repository.accounts.any((account) =>
        account.userId == userId &&
        account.webexEnvironment == 'public' &&
        account.uid != uid)) {
      return true;
    }
    uid ??= const Uuid().v4();
    final handoff = {'uid': uid, 'userId': userId};
    await settings.put(_handoffKey, handoff);
    await settings.flush();
    checkOwner();
    final emails = savedPerson['emails'];
    final email = emails is List
        ? emails.whereType<String>().firstOrNull
        : emails is String
            ? emails
            : null;
    final account = await repository.adoptSavedCredential(
        AccountRecord(
            uid: uid,
            userId: userId,
            userEmail: email,
            displayName: savedPerson['displayName'] is String
                ? savedPerson['displayName'] as String
                : null,
            token: token,
            credentialRevision: 1,
            authState: AccountAuthState.signedIn),
        canWrite: canPublish);
    checkOwner();
    // This UID belongs only to this staged handoff. Never copy unbound rows.
    await storage.open(account.uid);
    checkOwner();
    await beforePublish?.call();
    checkOwner();
    await repository.select(account.uid, canWrite: canPublish);
    if (!ownsCredential()) throw StateError('Legacy credential changed');
    // The caller has already stopped the legacy client. If retirement fails,
    // propagate instead of reporting success and starting a second session.
    await settings.delete(_tokenKey);
    await settings.flush();
    if (_equal(settings.get(_handoffKey), handoff)) {
      await settings.delete(_handoffKey);
      await settings.flush();
    }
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
