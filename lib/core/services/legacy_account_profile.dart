import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:cryptography/dart.dart' show DartSha256;
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';

import 'legacy_database_policy.dart';

/// Authority for the active legacy credential, independent of imported cache ownership.
class LegacyProfileSession {
  const LegacyProfileSession(
      {required this.api,
      required this.settings,
      required this.profileBox,
      required this.isCurrent,
      required this.commit});
  final WebexApis api;
  final Box<dynamic> settings;
  final Box<dynamic> profileBox;
  final bool Function() isCurrent;
  final Future<void> Function(Future<void> Function()) commit;

  bool get current => _currentCredential != null;

  Token? get _currentCredential {
    if (!useLegacyDatabases) return null;
    try {
      if (!settings.isOpen || !profileBox.isOpen || !isCurrent()) return null;
      final saved = settings.get('Token');
      final token = api.token;
      if (settings.get('oauth_pending_login') != null ||
          settings.get('code_verifier') != null ||
          saved is! Map ||
          token == null ||
          token.accessToken.isEmpty) {
        return null;
      }
      final stored = Token.fromStorage(Map<String, dynamic>.from(saved));
      return _sameCredential(stored, token) ? token : null;
    } catch (_) {
      return null;
    }
  }
}

bool _sameCredential(Token a, Token b) =>
    const DeepCollectionEquality().equals(a.toJson(), b.toJson());

class LegacyAccountProfileHydrator {
  // Unlike `me`, this key can never seed legacy credential/cache migration.
  static const cacheKey = 'legacyProfileDisplay';
  static const _chatIdentityKey = 'legacyChatIdentityV1';
  LegacyAccountProfileHydrator(
      {required LegacyProfileSession? Function() currentSession})
      : _currentSession = currentSession;
  final LegacyProfileSession? Function() _currentSession;
  final profile = ValueNotifier<Map<String, dynamic>?>(null);
  final loading = ValueNotifier<bool>(false);
  final _subscriptions = <StreamSubscription<dynamic>>[];
  Future<void>? _running;
  int _generation = 0;
  bool _disposed = false;

  /// Synchronous lookup for chat attribution under the published legacy API.
  Map<String, dynamic>? verifiedChatIdentity(WebexApis api) {
    if (_disposed || !useLegacyDatabases) return null;
    try {
      final session = _currentSession();
      if (session == null || !identical(session.api, api)) return null;
      final credential = session._currentCredential;
      if (credential == null) return null;
      final entry = session.profileBox.get(_chatIdentityKey);
      if (entry is! Map ||
          entry['credentialSha256'] != _fingerprint(credential)) {
        return null;
      }
      final identity = entry['profile'];
      return identity is Map ? _displayProfile(identity) : null;
    } catch (_) {
      return null;
    }
  }

  static String _fingerprint(Token token) => base64UrlEncode(const DartSha256()
      .hashSync(utf8.encode(jsonEncode(token.toJson())))
      .bytes);

  static Map<String, dynamic>? _displayProfile(Map<dynamic, dynamic> response) {
    final id = response['id'];
    if (id is! String || id.trim().isEmpty) return null;
    final emails = response['emails'];
    return Map<String, dynamic>.unmodifiable({
      'id': id,
      if (response['displayName'] is String)
        'displayName': response['displayName'],
      if (emails is List)
        'emails': List<String>.unmodifiable(emails.whereType<String>()),
    });
  }

  void invalidate() {
    if (_disposed) return;
    ++_generation;
    _running = null;
    _cancelSubscriptions();
    profile.value = null;
    loading.value = false;
  }

  void _cancelSubscriptions() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
    _subscriptions.clear();
  }

  Future<void> refresh() {
    if (_disposed || !useLegacyDatabases) return Future<void>.value();
    final running = _running;
    if (running != null) return running;
    final session = _currentSession();
    final credential = session?._currentCredential;
    if (session == null || credential == null) {
      invalidate();
      return Future<void>.error(StateError(
          'The imported session is not ready. Try again after the current account operation.'));
    }
    _cancelSubscriptions();
    final generation = ++_generation;
    bool active() => !_disposed && generation == _generation && session.current;
    void revoke() {
      if (!_disposed && generation == _generation) invalidate();
    }

    var credentialChanged = false;
    _subscriptions.add(session.settings.watch(key: 'Token').listen((event) {
      if (event.deleted || !session.current) revoke();
      if (event.value is! Map ||
          !const DeepCollectionEquality()
              .equals(event.value, credential.toJson())) {
        credentialChanged = true;
      }
    }, onError: (Object _) => revoke()));
    for (final key in ['oauth_pending_login', 'code_verifier']) {
      _subscriptions.add(session.settings
          .watch(key: key)
          .listen((_) => revoke(), onError: (Object _) => revoke()));
    }
    loading.value = true;
    final future = _refresh(session, active, () {
      final current = session._currentCredential;
      return !credentialChanged &&
              current != null &&
              _sameCredential(credential, current)
          ? _fingerprint(credential)
          : null;
    });
    _running = future;
    unawaited(future
        .then<void>((_) {}, onError: (Object _, StackTrace __) {})
        .whenComplete(() {
      if (!_disposed && generation == _generation) {
        _running = null;
        loading.value = false;
      }
    }));
    return future;
  }

  Future<void> _refresh(LegacyProfileSession session, bool Function() active,
      String? Function() verifiedFingerprint) async {
    try {
      final response =
          await session.api.getMe().timeout(const Duration(seconds: 20));
      if (!active()) return;
      final display = _displayProfile(response);
      if (display == null) throw const FormatException();
      final saved =
          Map<String, dynamic>.from(jsonDecode(jsonEncode(response)) as Map);
      await session.commit(() async {
        if (!active()) return;
        final fingerprint = verifiedFingerprint();
        await session.profileBox.putAll({
          cacheKey: saved,
          if (fingerprint != null)
            _chatIdentityKey: {
              'credentialSha256': fingerprint,
              'profile': display,
            },
        });
        if (!active()) return;
        await session.profileBox.flush();
      });
      if (active()) profile.value = display;
    } catch (_) {
      if (active()) {
        throw StateError(
            'Could not load the imported account profile. Existing chats and favorites are unchanged.');
      }
    }
  }

  void dispose() {
    if (_disposed) return;
    invalidate();
    _disposed = true;
    profile.dispose();
    loading.dispose();
  }
}
