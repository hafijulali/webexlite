import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';

/// Authority for display-only metadata, never ownership of imported chat caches.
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

  bool get current {
    try {
      final saved = settings.get('Token');
      return settings.isOpen &&
          profileBox.isOpen &&
          isCurrent() &&
          settings.get('oauth_pending_login') == null &&
          settings.get('code_verifier') == null &&
          saved is Map &&
          api.token != null &&
          const DeepCollectionEquality().equals(
              Token.fromStorage(Map<String, dynamic>.from(saved)).toJson(),
              api.token!.toJson());
    } catch (_) {
      return false;
    }
  }
}

class LegacyAccountProfileHydrator {
  // Unlike `me`, this key can never seed legacy credential/cache migration.
  static const cacheKey = 'legacyProfileDisplay';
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
    if (_disposed) return Future<void>.value();
    final running = _running;
    if (running != null) return running;
    final session = _currentSession();
    if (session == null || !session.current) {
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

    _subscriptions.add(session.settings.watch(key: 'Token').listen((event) {
      if (event.deleted || !session.current) revoke();
    }, onError: (Object _) => revoke()));
    for (final key in ['oauth_pending_login', 'code_verifier']) {
      _subscriptions.add(session.settings
          .watch(key: key)
          .listen((_) => revoke(), onError: (Object _) => revoke()));
    }
    loading.value = true;
    final future = _refresh(session, active);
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

  Future<void> _refresh(
      LegacyProfileSession session, bool Function() active) async {
    try {
      final response =
          await session.api.getMe().timeout(const Duration(seconds: 20));
      if (!active()) return;
      final id = response['id'];
      if (id is! String || id.trim().isEmpty) throw const FormatException();
      final saved =
          Map<String, dynamic>.from(jsonDecode(jsonEncode(response)) as Map);
      final emails = response['emails'];
      final display = <String, dynamic>{
        'id': id,
        if (response['displayName'] is String)
          'displayName': response['displayName'],
        if (emails is List)
          'emails': List<String>.unmodifiable(emails.whereType<String>()),
      };
      await session.commit(() async {
        if (!active()) return;
        await session.profileBox.put(cacheKey, saved);
        if (!active()) return;
        await session.profileBox.flush();
        if (active()) {
          profile.value = Map<String, dynamic>.unmodifiable(display);
        }
      });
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
