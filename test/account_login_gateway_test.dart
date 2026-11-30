import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/screens/login_page/login_gateway.dart';

class _Settings extends Fake implements Box<dynamic> {
  final entries = <dynamic, dynamic>{};
  Completer<void>? deleting;
  Completer<void>? releaseDelete;
  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      entries[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async {
    entries[key] = value;
  }

  @override
  Future<void> delete(dynamic key) async {
    if (key == WebexLoginGateway.pendingKey && releaseDelete != null) {
      if (!deleting!.isCompleted) deleting!.complete();
      await releaseDelete!.future;
    }
    entries.remove(key);
  }
}

class _Accounts extends Fake implements AccountCoordinator {
  Token? candidate;
  String? target;
  bool Function()? authority;
  @override
  Future<void> addAccount(Token token,
      {String? reauthUid, bool Function()? canActivate}) async {
    candidate = token;
    target = reauthUid;
    authority = canActivate;
  }
}

PendingLogin _pending(String id, {String? target}) => PendingLogin(
    state: id,
    verifier: 'synthetic-verifier',
    challenge: 'synthetic-challenge',
    redirectUri: 'webexlite://callback',
    createdAt: DateTime.utc(2026),
    attemptId: id,
    purpose: target == null ? 'addAccount' : 'reauthenticate',
    targetUid: target);

void main() {
  late _Settings settings;
  setUp(() {
    settings = _Settings();
    app.settingsDatabase = settings;
  });
  tearDown(() {
    app.settingsDatabase = null;
    app.restoreControlDatabase = null;
  });

  test(
      'interrupted restore rejects OAuth activation before verifying candidate',
      () async {
    final accounts = _Accounts();
    final gateway = WebexLoginGateway(coordinator: accounts);
    app.restoreControlDatabase = _Settings()..entries['pending'] = true;
    await expectLater(
        gateway.saveAttemptToken(
            Token(
                accessToken: 'synthetic',
                refreshToken: '',
                expiresIn: DateTime.utc(2030)),
            _pending('id'),
            canSave: () => true),
        throwsStateError);
    expect(accounts.candidate, isNull);
    expect(settings.entries, isEmpty);
  });

  test('conditional clear from an old attempt preserves the newer attempt',
      () async {
    final gateway = WebexLoginGateway();
    final old = _pending('old');
    final newer = _pending('new');
    await gateway.storePending(newer);
    await gateway.clearAttempt(old);
    expect((await gateway.readPending())!.attemptId, 'new');
  });

  test('pending deletion and newer publication are serialized across gateways',
      () async {
    final first = WebexLoginGateway();
    final second = WebexLoginGateway();
    final old = _pending('old');
    await first.storePending(old);
    settings.deleting = Completer<void>();
    settings.releaseDelete = Completer<void>();
    final clearing = first.clearAttempt(old);
    await settings.deleting!.future;
    final publishing = second.storePending(_pending('new'));
    settings.releaseDelete!.complete();
    await Future.wait([clearing, publishing]);
    expect((await second.readPending())!.attemptId, 'new');
  });

  test(
      'attempt save passes identity target and live authority to account owner',
      () async {
    final accounts = _Accounts();
    final gateway = WebexLoginGateway(coordinator: accounts);
    final token = Token(
        accessToken: 'synthetic',
        refreshToken: '',
        expiresIn: DateTime.utc(2030));
    var authorized = true;
    await gateway.saveAttemptToken(token, _pending('id', target: 'target-uid'),
        canSave: () => authorized);
    expect(accounts.candidate, same(token));
    expect(accounts.target, 'target-uid');
    expect(accounts.authority!(), isTrue);
    authorized = false;
    expect(accounts.authority!(), isFalse);
    expect(settings.entries, isEmpty, reason: 'No mirrored settings token');
  });

  test('canceled attempt never reaches candidate account verification',
      () async {
    final accounts = _Accounts();
    final gateway = WebexLoginGateway(coordinator: accounts);
    await expectLater(
        gateway.saveAttemptToken(
            Token(
                accessToken: 'synthetic',
                refreshToken: '',
                expiresIn: DateTime.utc(2030)),
            _pending('id'),
            canSave: () => false),
        throwsStateError);
    expect(accounts.candidate, isNull);
    expect(settings.entries, isEmpty);
  });
}
