import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:pkce/pkce.dart';
import 'package:webexapis/core/apicontract.dart';
import '../../core/services/app_login_secret.dart';
import '../../core/services/database_capacity.dart';

import 'app_login_popup.dart';
import 'callback_uri.dart';

enum LoginPhase { idle, signingIn, exchanging, error, success }

class PendingLogin {
  const PendingLogin(
      {required this.state,
      required this.verifier,
      required this.challenge,
      required this.redirectUri,
      required this.createdAt,
      this.attemptId,
      this.purpose = 'signIn',
      this.previousUid,
      this.targetUid});
  final String state;
  final String verifier;
  final String challenge;
  final String redirectUri;
  final DateTime createdAt;
  final String? attemptId;
  final String purpose;
  final String? previousUid;
  final String? targetUid;

  bool sameAttempt(PendingLogin other) =>
      state == other.state && attemptId == other.attemptId;

  Map<String, dynamic> toJson() => {
        'state': state,
        'verifier': verifier,
        'challenge': challenge,
        'redirectUri': redirectUri,
        'createdAt': createdAt.toIso8601String(),
        if (attemptId != null) 'attemptId': attemptId,
        'purpose': purpose,
        if (previousUid != null) 'previousUid': previousUid,
        if (targetUid != null) 'targetUid': targetUid,
      };

  factory PendingLogin.fromJson(Map<dynamic, dynamic> json) => PendingLogin(
        state: json['state'] as String,
        verifier: json['verifier'] as String,
        challenge: json['challenge'] as String,
        redirectUri: json['redirectUri'] as String,
        createdAt: DateTime.parse(json['createdAt'] as String),
        attemptId: json['attemptId'] as String?,
        purpose: json['purpose'] as String? ?? 'signIn',
        previousUid: json['previousUid'] as String?,
        targetUid: json['targetUid'] as String?,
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

/// Production gateways serialize conditional clears and recheck ownership after
/// asynchronous identity verification. Legacy/test gateways remain compatible.
abstract interface class AttemptBoundLoginGateway implements LoginGateway {
  Future<void> clearAttempt(PendingLogin attempt);
  Future<void> saveAttemptToken(Token value, PendingLogin attempt,
      {required bool Function() canSave});
}

abstract interface class AppLoginGateway implements LoginGateway {
  bool get canAppLogin;
  bool get needsAppLoginSecret;
  Uri appLoginAuthorization(PendingLogin attempt);
  Future<Token> exchangeAppLogin(
      String code, PendingLogin attempt, AppLoginSecret secret);
  Future<void> saveAppLogin(Token token, AppLoginSecret secret,
      {required bool Function() canSave, String? targetUid});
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
  int _generation = 0;
  PendingLogin? _attempt;
  AppLoginPopup? _popup;
  AppLoginSecret? _appSecret;
  bool _isAppLogin = false;
  bool get completedAppLogin => _isAppLogin && phase == LoginPhase.success;
  AppLoginGateway? get appLoginGateway =>
      gateway is AppLoginGateway ? gateway as AppLoginGateway : null;

  bool get canBegin =>
      !_disposed &&
      !_busy &&
      (phase == LoginPhase.idle ||
          phase == LoginPhase.error ||
          phase == LoginPhase.success);
  bool get canCancel =>
      !_disposed &&
      (phase == LoginPhase.signingIn || phase == LoginPhase.exchanging);

  bool _owns(int generation) => !_disposed && generation == _generation;

  Future<void> _clearAttempt(PendingLogin pending) async {
    final adapter = gateway;
    if (adapter is AttemptBoundLoginGateway) {
      await adapter.clearAttempt(pending);
    } else if ((await adapter.readPending())?.sameAttempt(pending) == true) {
      await adapter.clearPending();
    }
  }

  void _setPhase(LoginPhase value, [String? text]) {
    if (_disposed) {
      return;
    }
    phase = value;
    message = text;
    notifyListeners();
  }

  Future<void> begin(
          {String purpose = 'signIn',
          String? previousUid,
          String? targetUid}) =>
      _begin(purpose: purpose, previousUid: previousUid, targetUid: targetUid);

  Future<void> beginAppLogin(AppLoginPopup? popup, AppLoginSecret secret,
      {String? targetUid}) async {
    final adapter = appLoginGateway;
    if (!canBegin || adapter?.canAppLogin != true) {
      popup?.close();
      secret.clear();
      return;
    }
    if (popup == null) {
      secret.clear();
      _setPhase(LoginPhase.error,
          'The App Login window was blocked. Allow pop-ups and try App Login again.');
      return;
    }
    _popup = popup;
    _appSecret = secret;
    await _begin(
        purpose: 'appLogin', popupGateway: adapter, targetUid: targetUid);
  }

  Future<void> _begin(
      {required String purpose,
      String? previousUid,
      String? targetUid,
      AppLoginGateway? popupGateway}) async {
    if (!canBegin) {
      return;
    }
    _isAppLogin = popupGateway != null;
    final generation = ++_generation;
    _busy = true;
    _setPhase(LoginPhase.signingIn);
    PendingLogin? pending;
    try {
      final pair = PkcePair.generate();
      final random = Random.secure();
      pending = PendingLogin(
        state: '${popupGateway == null ? '' : 'app-login.'}'
            '${base64UrlEncode(List<int>.generate(32, (_) => random.nextInt(256))).replaceAll('=', '')}',
        verifier: pair.codeVerifier,
        challenge: pair.codeChallenge,
        redirectUri: gateway.redirectUri,
        createdAt: _now(),
        attemptId:
            base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)))
                .replaceAll('=', ''),
        purpose: purpose,
        previousUid: previousUid,
        targetUid: targetUid,
      );
      _attempt = pending;
      if (popupGateway != null) {
        final callback = await _popup!
            .authorize(popupGateway.appLoginAuthorization(pending));
        if (!_owns(generation)) return;
        if (callback == null || !hasOAuthResponse(callback)) {
          _attempt = null;
          _clearAppLogin();
          _setPhase(LoginPhase.error,
              'The App Login window closed or expired. Start App Login again.');
          return;
        }
        _busy = false;
        await _handleCallback(callback, popupAttempt: pending);
        return;
      }
      await gateway.storePending(pending);
      if (!_owns(generation)) {
        await _clearAttempt(pending);
        return;
      }
      await gateway.launch(pending);
    } catch (_) {
      if (!_owns(generation)) {
        return;
      }
      try {
        if (popupGateway != null) {
          _attempt = null;
          _clearAppLogin();
        } else if (pending != null) {
          await _clearAttempt(pending);
        }
      } catch (_) {/* Recovery remains visible. */}
      if (!_owns(generation)) {
        return;
      }
      _setPhase(LoginPhase.error,
          'We couldn’t open Webex sign-in. Check your connection and try a fresh sign-in. If this continues, contact your app administrator.');
    } finally {
      if (_owns(generation)) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  Future<void> cancel({bool includeStored = false}) async {
    if (_disposed) {
      return;
    }
    final appLogin = _isAppLogin && _attempt != null;
    var pending = appLogin ? null : _attempt;
    _clearAppLogin();
    final generation = ++_generation;
    _attempt = null;
    _busy = false;
    // Revoke before awaiting storage: held exchange/verification cannot save.
    _setPhase(LoginPhase.idle);
    try {
      // The application-root owner may be reconstructed after a browser reload;
      // explicitly switching/restoring must also revoke that persisted intent.
      if (pending == null && includeStored && !appLogin) {
        pending = await gateway.readPending();
      }
      if (!_owns(generation)) {
        return;
      }
      if (pending != null) {
        await _clearAttempt(pending);
      }
    } catch (_) {
      if (!_owns(generation)) {
        return;
      }
      _setPhase(LoginPhase.error,
          'We couldn’t reset this sign-in. Try a fresh sign-in.');
    }
  }

  Future<void> handleCallback(Uri uri) => _handleCallback(uri);

  Future<void> _handleCallback(Uri uri, {PendingLogin? popupAttempt}) async {
    if (_busy || _disposed || phase == LoginPhase.success) {
      return;
    }
    if (!hasOAuthResponse(uri)) {
      return;
    }
    final generation = ++_generation;
    _busy = true;
    _setPhase(LoginPhase.exchanging);
    var step = 'callback';
    try {
      final parameters = uri.queryParameters;
      final pending = popupAttempt ?? await gateway.readPending();
      final age = pending == null ? null : _now().difference(pending.createdAt);
      final redirect = pending == null ? null : Uri.parse(pending.redirectUri);
      final valid = pending != null &&
          pending.verifier.isNotEmpty &&
          pending.state.isNotEmpty &&
          parameters['state'] == pending.state &&
          age! >= Duration.zero &&
          age <= const Duration(minutes: 15) &&
          uri.scheme == redirect!.scheme &&
          uri.host == redirect.host &&
          uri.port == redirect.port &&
          uri.path == redirect.path &&
          (popupAttempt == null ||
              (uri.userInfo.isEmpty &&
                  parameters.containsKey('code') !=
                      parameters.containsKey('error') &&
                  ['state', 'code', 'error'].every((key) =>
                      (uri.queryParametersAll[key]?.length ?? 0) <= 1)));
      if (!_owns(generation)) {
        // Cancellation can win before a reloaded controller adopts the stored
        // intent. Consume only this fully bound callback, never a newer intent.
        if (valid && popupAttempt == null) {
          await _clearAttempt(pending);
        }
        return;
      }
      if (!valid) {
        _setPhase(LoginPhase.error,
            'Your sign-in session expired or could not be verified. Start a fresh sign-in to continue.');
        return;
      }
      _attempt = pending;
      // Consume the attempt before any network request. Codes are single-use,
      // including after an ambiguous network failure; never replay on reload.
      if (popupAttempt == null) await _clearAttempt(pending);
      if (!_owns(generation)) {
        return;
      }
      onCallbackConsumed?.call();
      if (parameters.containsKey('error')) {
        _setPhase(LoginPhase.error,
            'Webex sign-in was cancelled or not approved. You can start a fresh sign-in when you’re ready.');
        return;
      }
      final code = parameters['code'];
      if (code == null || code.trim().isEmpty) {
        _setPhase(LoginPhase.error,
            'Webex did not return a sign-in code. Start a fresh sign-in.');
        return;
      }
      final popupGateway = popupAttempt == null ? null : appLoginGateway;
      final suppliedSecret = _appSecret;
      step = 'exchange';
      final newToken = popupGateway == null
          ? await gateway.exchange(code, pending)
          : await popupGateway.exchangeAppLogin(code, pending, suppliedSecret!);
      if (!_owns(generation)) {
        return;
      }
      step = 'saveSession';
      final adapter = gateway;
      if (popupGateway != null) {
        await popupGateway.saveAppLogin(newToken, suppliedSecret!,
            targetUid: pending.targetUid, canSave: () => _owns(generation));
      } else if (adapter is AttemptBoundLoginGateway) {
        await adapter.saveAttemptToken(newToken, pending,
            canSave: () => _owns(generation));
      } else {
        await adapter.saveToken(newToken);
      }
      if (!_owns(generation)) {
        return;
      }
      _attempt = null;
      if (popupGateway != null) _appSecret = null; // The session owns it now.
      _setPhase(LoginPhase.success);
    } catch (error) {
      if (!_owns(generation)) {
        return;
      }
      debugPrint('WebexLite sign-in failed step=$step '
          'errorType=${error.runtimeType}');
      if (error is DatabaseCapacityFailure) {
        debugPrint(error.diagnostic);
        _setPhase(
            LoginPhase.error,
            'This account’s local database needs recovery before it can '
            'connect. Reopen WebexLite to access recovery options.');
        return;
      }
      _setPhase(
          LoginPhase.error,
          popupAttempt != null
              ? 'We couldn’t complete App Login. Check the integration configuration and start App Login again.'
              : gateway.isBrowser
                  ? 'We couldn’t complete sign-in. This browser may have blocked the token exchange (CORS), or the sign-in link may have expired. Codes work only once. Start a fresh sign-in; if this continues, contact your app administrator about server-side sign-in support.'
                  : 'We couldn’t complete sign-in. Check your connection. Sign-in codes expire and work only once, so start a fresh sign-in to try again.');
    } finally {
      if (_owns(generation)) {
        if (popupAttempt != null) {
          _attempt = null;
          _clearAppLogin();
        }
        _busy = false;
        notifyListeners();
      }
    }
  }

  void _clearAppLogin() {
    _appSecret?.clear();
    _appSecret = null;
    _popup?.close();
    _popup = null;
  }

  @override
  void dispose() {
    _disposed = true;
    ++_generation;
    _clearAppLogin();
    super.dispose();
  }
}
