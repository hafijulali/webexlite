import 'dart:async';

import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';

class WebexServiceSession {
  WebexServiceSession(
      {required this.createApi,
      this.onEvent,
      this.onConnectionError,
      this.revokeAppLoginSecret});
  final WebexApis Function(Token) createApi;
  final void Function(Map<String, dynamic>)? onEvent;
  final void Function(Object error)? onConnectionError;
  final void Function()? revokeAppLoginSecret;
  WebexApis? _api;
  WebexApis? _connectingApi;
  StreamSubscription<Map<String, dynamic>>? _events;
  Future<void> _updates = Future.value();

  WebexApis? get current => _api;

  /// Serializes removal/login races; token refresh retains API and stream identity.
  Future<WebexApis?> update(Token? token) {
    if (token == null) revokeAppLoginSecret?.call();
    return _queue(token, connect: true);
  }

  /// Mounts a restored session without starting any background network work.
  Future<WebexApis?> prepare(Token token) => _queue(token, connect: false);

  void connect() {
    final api = _api;
    if (api != null) _connect(api);
  }

  Future<WebexApis?> _queue(Token? token, {required bool connect}) {
    final update = _updates.then((_) => _apply(token, connect: connect));
    _updates = update.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return update;
  }

  Future<WebexApis?> _apply(Token? token, {required bool connect}) async {
    if (token == null) {
      final previous = _api;
      _api = null;
      try {
        await _events?.cancel();
      } finally {
        _events = null;
        await previous?.signOut();
      }
      return null;
    }
    final existing = _api;
    if (existing != null) {
      existing.setToken(token);
      // REST refresh mutates api.token before its persisted Hive event arrives.
      // The client itself makes this idempotent while a healthy socket is live.
      if (connect) _connect(existing);
      return existing;
    }
    final api = createApi(token);
    _api = api;
    _events = api.mercuryMessages.listen((frame) {
      if (identical(_api, api)) onEvent?.call(frame);
    });
    if (connect) _connect(api);
    return api;
  }

  void _connect(WebexApis api) {
    if (identical(_connectingApi, api)) return;
    _connectingApi = api;
    unawaited(_connectWithRefreshedToken(api).whenComplete(() {
      if (identical(_connectingApi, api)) _connectingApi = null;
    }));
  }

  Future<void> _connectWithRefreshedToken(WebexApis api) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final attemptedToken = api.token?.accessToken;
      try {
        await api.connectMercury();
        return;
      } catch (error) {
        if (!identical(_api, api)) return;
        // A Hive update may have joined an older in-flight authorization.
        // Retry once with the fresh token, never repeatedly with the same one.
        if (attempt == 0 &&
            api.token?.accessToken != attemptedToken &&
            api.token?.accessToken != null) {
          continue;
        }
        onConnectionError?.call(error);
        return;
      }
    }
  }
}
