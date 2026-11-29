import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:pkce/pkce.dart';
import 'package:webexapis/core/apicontract.dart';

enum LoginPhase { idle, signingIn, exchanging, error, success }

class PendingLogin {
  const PendingLogin(
      {required this.state,
      required this.verifier,
      required this.challenge,
      required this.redirectUri,
      required this.createdAt});
  final String state;
  final String verifier;
  final String challenge;
  final String redirectUri;
  final DateTime createdAt;

  Map<String, dynamic> toJson() => {
        'state': state,
        'verifier': verifier,
        'challenge': challenge,
        'redirectUri': redirectUri,
        'createdAt': createdAt.toIso8601String(),
      };

  factory PendingLogin.fromJson(Map<dynamic, dynamic> json) => PendingLogin(
        state: json['state'] as String,
        verifier: json['verifier'] as String,
        challenge: json['challenge'] as String,
        redirectUri: json['redirectUri'] as String,
        createdAt: DateTime.parse(json['createdAt'] as String),
      );
}

abstract interface class LoginGateway {
  String get redirectUri;
  bool get isBrowser;
  Future<PendingLogin?> readPending();
  Future<void> storePending(PendingLogin value);
  Future<void> clearPending();
  Future<void> launch(PendingLogin value);
  Future<Token> exchange(String code, PendingLogin value);
  Future<void> saveToken(Token value);
}

class LoginController extends ChangeNotifier {
  LoginController(
      {required this.gateway,
      DateTime Function()? now,
      this.onCallbackConsumed})
      : _now = now ?? DateTime.now;
  final LoginGateway gateway;
  final DateTime Function() _now;
  final VoidCallback? onCallbackConsumed;
  LoginPhase phase = LoginPhase.idle;
  String? message;
  bool _busy = false;
  bool _disposed = false;

  bool get canBegin =>
      !_disposed &&
      !_busy &&
      (phase == LoginPhase.idle || phase == LoginPhase.error);
  bool get canCancel => !_disposed && !_busy && phase == LoginPhase.signingIn;

  void _setPhase(LoginPhase value, [String? text]) {
    if (_disposed) return;
    phase = value;
    message = text;
    notifyListeners();
  }

  Future<void> begin() async {
    if (!canBegin) return;
    _busy = true;
    _setPhase(LoginPhase.signingIn);
    try {
      final pair = PkcePair.generate();
      final random = Random.secure();
      final pending = PendingLogin(
        state:
            base64UrlEncode(List<int>.generate(32, (_) => random.nextInt(256)))
                .replaceAll('=', ''),
        verifier: pair.codeVerifier,
        challenge: pair.codeChallenge,
        redirectUri: gateway.redirectUri,
        createdAt: _now(),
      );
      await gateway.storePending(pending);
      if (_disposed) {
        // Do not revoke a newer controller's attempt while abandoning this one.
        if ((await gateway.readPending())?.state == pending.state) {
          await gateway.clearPending();
        }
        return;
      }
      await gateway.launch(pending);
    } catch (_) {
      try {
        await gateway.clearPending();
      } catch (_) {/* Recovery remains visible. */}
      _setPhase(LoginPhase.error,
          'We couldn’t open Webex sign-in. Check your connection and try a fresh sign-in. If this continues, contact your app administrator.');
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> cancel() async {
    if (!canCancel) return;
    _busy = true;
    try {
      await gateway.clearPending();
      _setPhase(LoginPhase.idle);
    } catch (_) {
      _setPhase(LoginPhase.error,
          'We couldn’t reset this sign-in. Try a fresh sign-in.');
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> handleCallback(Uri uri) async {
    if (_busy || phase == LoginPhase.success || _disposed) return;
    if (!uri.queryParameters.containsKey('code') &&
        !uri.queryParameters.containsKey('error')) {
      return;
    }
    _busy = true;
    _setPhase(LoginPhase.exchanging);
    try {
      final pending = await gateway.readPending();
      if (_disposed) return;
      final age = pending == null ? null : _now().difference(pending.createdAt);
      final redirect = pending == null ? null : Uri.parse(pending.redirectUri);
      final valid = pending != null &&
          pending.verifier.isNotEmpty &&
          pending.state.isNotEmpty &&
          uri.queryParameters['state'] == pending.state &&
          age! >= Duration.zero &&
          age <= const Duration(minutes: 15) &&
          uri.scheme == redirect!.scheme &&
          uri.host == redirect.host &&
          uri.port == redirect.port &&
          uri.path == redirect.path;
      if (!valid) {
        _setPhase(LoginPhase.error,
            'Your sign-in session expired or could not be verified. Start a fresh sign-in to continue.');
        return;
      }
      // Consume the attempt before any network request. Codes are single-use,
      // including after an ambiguous network failure; never replay on reload.
      await gateway.clearPending();
      if (_disposed) return;
      onCallbackConsumed?.call();
      if (uri.queryParameters.containsKey('error')) {
        _setPhase(LoginPhase.error,
            'Webex sign-in was cancelled or not approved. You can start a fresh sign-in when you’re ready.');
        return;
      }
      final code = uri.queryParameters['code'];
      if (code == null || code.trim().isEmpty) {
        _setPhase(LoginPhase.error,
            'Webex did not return a sign-in code. Start a fresh sign-in.');
        return;
      }
      final newToken = await gateway.exchange(code, pending);
      if (_disposed) return;
      await gateway.saveToken(newToken);
      _setPhase(LoginPhase.success);
    } catch (_) {
      _setPhase(
          LoginPhase.error,
          gateway.isBrowser
              ? 'We couldn’t complete sign-in. This browser may have blocked the token exchange (CORS), or the sign-in link may have expired. Codes work only once. Start a fresh sign-in; if this continues, contact your app administrator about server-side sign-in support.'
              : 'We couldn’t complete sign-in. Check your connection. Sign-in codes expire and work only once, so start a fresh sign-in to try again.');
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
