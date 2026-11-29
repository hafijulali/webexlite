import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/session_transfer.dart';
import 'package:webexlite/core/services/session_transfer_codec.dart';

void main() {
  final token = Token(
      accessToken: 'access-fixture',
      refreshToken: 'refresh-fixture',
      expiresIn: DateTime.utc(2030));
  const secret = 'developer-secret-fixture';
  const password = 'portable-test-password';
  late SessionTransferService service;
  var verifications = 0;
  final saved = <Token>[];
  var accountId = 'person-1';
  Completer<SessionAccount>? barrier;
  Token? verifiedToken;
  late Uint8List encrypted;

  setUp(() {
    verifications = 0;
    saved.clear();
    accountId = 'person-1';
    barrier = null;
    verifiedToken = null;
    service = SessionTransferService(
      clientId: 'client-1',
      clientSecret: secret,
      verify: (value) async {
        verifications++;
        if (barrier != null) return barrier!.future;
        return SessionAccount(
            id: accountId, label: 'Test Person', token: verifiedToken ?? value);
      },
      save: (value) async => saved.add(value),
    );
  });

  test('missing, empty and wrong secrets cannot export or contact Webex',
      () async {
    expect(service.acceptsSecret(''), isFalse);
    expect(service.acceptsSecret('wrong'), isFalse);
    expect(service.acceptsSecret(secret), isTrue);
    await expectLater(
        service.exportSession(
            token: token, password: password, clientSecret: 'wrong'),
        throwsStateError);
    expect(verifications, 0);
    expect(saved, isEmpty);
    final missing = SessionTransferService(
        clientId: '',
        clientSecret: '',
        verify: (_) async => throw StateError('no request'),
        save: (_) async {});
    expect(missing.acceptsSecret(''), isFalse);
  });

  test('wrong import secret is rejected before parsing the file', () async {
    await expectLater(
        service.prepareImport(Uint8List(0),
            password: password, clientSecret: 'wrong'),
        throwsStateError);
    expect(verifications, 0);
  });

  test('the bundled client secret cannot be the file password', () async {
    await expectLater(
        service.exportSession(
            token: token, password: secret, clientSecret: secret),
        throwsArgumentError);
    expect(verifications, 0);
  });

  test('failed verification never saves credentials', () async {
    service = SessionTransferService(
        clientId: 'client-1',
        clientSecret: secret,
        verify: (_) async => throw StateError('provider-failure-fixture'),
        save: (value) async => saved.add(value));
    await expectLater(
        service.prepareImport(encrypted,
            password: password, clientSecret: secret),
        throwsStateError);
    expect(saved, isEmpty);
  });

  test('failed persistence does not report success or allow replay', () async {
    service = SessionTransferService(
        clientId: 'client-1',
        clientSecret: secret,
        verify: (value) async =>
            SessionAccount(id: 'person-1', label: 'Test', token: value),
        save: (_) async => throw StateError('storage unavailable'));
    final candidate = await service.prepareImport(encrypted,
        password: password, clientSecret: secret);
    await expectLater(
        service.activate(candidate, clientSecret: secret), throwsStateError);
    expect(saved, isEmpty);
    await expectLater(
        service.activate(candidate, clientSecret: secret), throwsStateError);
  });

  setUpAll(() async {
    encrypted = await SessionTransferCodec().encrypt(
        SessionTransferData(
            clientId: 'client-1',
            accountId: 'person-1',
            token: token,
            exportedAt: DateTime.now().toUtc()),
        password);
  });

  test(
      'verification alone never activates; confirmation saves refreshed token once',
      () async {
    verifiedToken = Token(
        accessToken: 'refreshed-access',
        refreshToken: 'refreshed-refresh',
        expiresIn: DateTime.utc(2031));
    final candidate = await service.prepareImport(encrypted,
        password: password, clientSecret: secret);
    expect(candidate.account.label, 'Test Person');
    expect(saved, isEmpty);
    await expectLater(
        service.activate(candidate, clientSecret: 'wrong'), throwsStateError);
    expect(saved, isEmpty);
    await service.activate(candidate, clientSecret: secret);
    expect(saved.single, same(verifiedToken));
    await expectLater(
        service.activate(candidate, clientSecret: secret), throwsStateError);
    expect(saved, hasLength(1));
  });

  test('mismatched Webex account is rejected without writing tokens', () async {
    accountId = 'another-person';
    await expectLater(
        service.prepareImport(encrypted,
            password: password, clientSecret: secret),
        throwsStateError);
    expect(saved, isEmpty);
  });

  test('closing during verification invalidates the result', () async {
    barrier = Completer<SessionAccount>();
    final pending = service.exportSession(
        token: token, password: password, clientSecret: secret);
    await Future<void>.delayed(Duration.zero);
    service.close();
    barrier!
        .complete(SessionAccount(id: accountId, label: 'Test', token: token));
    await expectLater(pending, throwsStateError);
    expect(service.acceptsSecret(secret), isFalse);
  });

  test('a candidate cannot be activated by a different service', () async {
    final candidate = await service.prepareImport(encrypted,
        password: password, clientSecret: secret);
    final other = SessionTransferService(
        clientId: 'client-1',
        clientSecret: secret,
        verify: (_) async => candidate.account,
        save: (value) async => saved.add(value));
    await expectLater(
        other.activate(candidate, clientSecret: secret), throwsStateError);
    expect(saved, isEmpty);
  });
}
