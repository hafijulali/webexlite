import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/screens/login_page/callback_uri.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';

class _Gateway implements LoginGateway {
  PendingLogin? pending;
  final exchangeStarted = Completer<void>();
  Completer<Token>? exchangeGate;
  int saves = 0;
  int exchanges = 0;

  @override
  String get redirectUri => 'webexlite://callback';
  @override
  bool get isBrowser => false;
  @override
  Future<PendingLogin?> readPending() async => pending;
  @override
  Future<void> storePending(PendingLogin value) async => pending = value;
  @override
  Future<void> clearPending() async => pending = null;
  @override
  Future<void> launch(PendingLogin value) async {}
  @override
  Future<Token> exchange(String code, PendingLogin value) async {
    exchanges++;
    if (!exchangeStarted.isCompleted) exchangeStarted.complete();
    return exchangeGate == null ? credential() : await exchangeGate!.future;
  }

  @override
  Future<void> saveToken(Token value) async => saves++;
}

class _HeldPendingGateway extends _Gateway {
  bool holdNextRead = false;
  final readStarted = Completer<void>();
  final releaseRead = Completer<PendingLogin?>();
  @override
  Future<PendingLogin?> readPending() {
    if (holdNextRead) {
      holdNextRead = false;
      readStarted.complete();
      return releaseRead.future;
    }
    return super.readPending();
  }
}

Token credential() => Token(
    accessToken: 'synthetic',
    refreshToken: 'synthetic',
    expiresIn: DateTime.utc(2030));

Uri callbackFor(PendingLogin pending) =>
    Uri.parse('webexlite://callback?code=one-use&state=${pending.state}');

void main() {
  test('malformed callback values fail closed without exchanging or saving',
      () async {
    final gateway = _Gateway();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final pending = gateway.pending!;
    await controller.handleCallback(Uri.parse(
        'webexlite://callback?code=%FF&state=${pending.state}'));
    expect(controller.phase, LoginPhase.error);
    expect(controller.canBegin, isTrue);
    expect(gateway.exchanges, 0);
    expect(gateway.saves, 0);
    expect(gateway.pending, same(pending));
  });

  test('callback cleanup removes malformed OAuth values without decoding others',
      () {
    final uri = Uri.parse(
        'https://example.invalid/app?filter=%FF&filter=two&%63ode=%FF&state=synthetic&error_description=%FF#route?keep');
    expect(clearOAuthParameters(uri).toString(),
        'https://example.invalid/app?filter=%FF&filter=two#route?keep');
  });

  test('cancel during token exchange synchronously invalidates saving',
      () async {
    final gateway = _Gateway()..exchangeGate = Completer<Token>();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final exchanging = controller.handleCallback(callbackFor(gateway.pending!));
    await gateway.exchangeStarted.future;
    try {
      expect(controller.canCancel, isTrue);
      final canceled = controller.cancel();
      expect(controller.phase, LoginPhase.idle);
      await canceled;
    } finally {
      gateway.exchangeGate!.complete(credential());
      await exchanging;
    }
    expect(gateway.saves, 0);
    expect(controller.phase, LoginPhase.idle);
  });

  test('an old exchange cannot replace the next account sign-in attempt',
      () async {
    final gateway = _Gateway()..exchangeGate = Completer<Token>();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final original = gateway.pending!;
    final exchanging = controller.handleCallback(callbackFor(original));
    await gateway.exchangeStarted.future;
    try {
      await controller.cancel();
      await controller.begin();
      expect(gateway.pending, isNotNull);
      expect(gateway.pending!.state, isNot(original.state));
    } finally {
      gateway.exchangeGate!.completeError(StateError('synthetic old exchange'));
      await exchanging;
    }
    expect(controller.phase, LoginPhase.signingIn);
    expect(controller.message, isNull);
    expect(gateway.saves, 0);
    expect(gateway.pending, isNotNull);
  });

  test('shared controller can begin another account after successful sign-in',
      () async {
    final gateway = _Gateway();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final first = gateway.pending!;
    await controller.handleCallback(callbackFor(first));
    expect(controller.phase, LoginPhase.success);
    await controller.begin();
    expect(controller.phase, LoginPhase.signingIn);
    expect(gateway.pending!.state, isNot(first.state));
    expect(gateway.saves, 1);
  });

  test('duplicate callback after success does not replace the success phase',
      () async {
    final gateway = _Gateway();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final callback = callbackFor(gateway.pending!);
    await controller.handleCallback(callback);
    expect(controller.phase, LoginPhase.success);
    await controller.handleCallback(callback);
    expect(controller.phase, LoginPhase.success);
    expect(gateway.saves, 1);
  });

  test('canceling an older controller preserves a newer persisted attempt',
      () async {
    final gateway = _Gateway();
    final first = LoginController(gateway: gateway);
    final second = LoginController(gateway: gateway);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await first.begin();
    await second.begin();
    final newer = gateway.pending!;
    await first.cancel();
    expect(gateway.pending, same(newer));
    expect(second.phase, LoginPhase.signingIn);
  });

  test('cancel revokes an owned attempt after an unmatched callback error',
      () async {
    final gateway = _Gateway();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final pending = gateway.pending!;
    await controller
        .handleCallback(Uri.parse('webexlite://callback?code=old&state=wrong'));
    expect(controller.phase, LoginPhase.error);
    await controller.cancel();
    expect(gateway.pending, isNull);
    await controller.handleCallback(callbackFor(pending));
    expect(gateway.saves, 0);
  });

  for (final startNewAttempt in [false, true]) {
    test(
        'cancel during pending read consumes only its matching callback intent '
        '(new attempt: $startNewAttempt)', () async {
      final gateway = _HeldPendingGateway();
      final beforeReload = LoginController(gateway: gateway);
      await beforeReload.begin();
      final original = gateway.pending!;
      beforeReload.dispose();
      final resumed = LoginController(gateway: gateway);
      addTearDown(resumed.dispose);
      gateway.holdNextRead = true;
      final receiving = resumed.handleCallback(callbackFor(original));
      await gateway.readStarted.future;
      await resumed.cancel();
      if (startNewAttempt) {
        await resumed.begin();
      }
      final newer = gateway.pending;
      gateway.releaseRead.complete(original);
      await receiving;
      expect(gateway.pending, startNewAttempt ? same(newer) : isNull);
      expect(gateway.saves, 0);
      expect(gateway.exchanges, 0);
    });
  }
}
