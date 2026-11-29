import 'dart:typed_data';

import 'package:webexapis/core/apicontract.dart';

import 'session_transfer_codec.dart';

class SessionAccount {
  const SessionAccount(
      {required this.id, required this.label, required this.token});
  final String id;
  final String label;
  final Token token;
}

class SessionImport {
  SessionImport._(this.account, this._owner) : _createdAt = DateTime.now();
  final SessionAccount account;
  final SessionTransferService _owner;
  final DateTime _createdAt;
  bool _used = false;
}

/// No active account or storage is touched until a verified import is confirmed.
class SessionTransferService {
  SessionTransferService(
      {required this.clientId,
      required String clientSecret,
      required this.verify,
      required this.save})
      : _clientSecret = clientSecret;

  final String clientId;
  final String _clientSecret;
  final Future<SessionAccount> Function(Token) verify;
  final Future<void> Function(Token) save;
  final _codec = SessionTransferCodec();
  bool _closed = false;
  bool get isClosed => _closed;

  // A local convenience gate, NOT proof of developer identity. Bundled OAuth
  // secrets are extractable; only the independent password protects the file.
  bool acceptsSecret(String value) {
    if (_closed ||
        clientId.trim().isEmpty ||
        _clientSecret.isEmpty ||
        value.isEmpty ||
        value.length > 4096 ||
        value.length != _clientSecret.length) {
      return false;
    }
    var difference = 0;
    for (var i = 0; i < value.length; i++) {
      difference |= value.codeUnitAt(i) ^ _clientSecret.codeUnitAt(i);
    }
    return difference == 0;
  }

  void _authorize(String secret) {
    if (!acceptsSecret(secret)) {
      throw StateError('Developer access unavailable.');
    }
  }

  Future<Uint8List> exportSession(
      {required Token token,
      required String password,
      required String clientSecret}) async {
    _authorize(clientSecret);
    if (password == _clientSecret) {
      throw ArgumentError(
          'Choose a file password different from the client secret.');
    }
    final account = await verify(token);
    _authorize(clientSecret);
    final bytes = await _codec.encrypt(
        SessionTransferData(
            clientId: clientId,
            accountId: account.id,
            token: account.token,
            exportedAt: DateTime.now().toUtc()),
        password);
    _authorize(clientSecret);
    return bytes;
  }

  Future<SessionImport> prepareImport(Uint8List bytes,
      {required String password, required String clientSecret}) async {
    _authorize(clientSecret);
    final data =
        await _codec.decrypt(bytes, password, expectedClientId: clientId);
    _authorize(clientSecret);
    final account = await verify(data.token);
    _authorize(clientSecret);
    if (account.id != data.accountId) {
      throw StateError('Account could not be verified.');
    }
    return SessionImport._(account, this);
  }

  Future<void> activate(SessionImport candidate,
      {required String clientSecret}) async {
    _authorize(clientSecret);
    final age = DateTime.now().difference(candidate._createdAt);
    if (!identical(candidate._owner, this) ||
        candidate._used ||
        age.isNegative ||
        age > const Duration(minutes: 5)) {
      throw StateError('Verify the session again.');
    }
    candidate._used = true;
    await save(candidate.account.token);
  }

  void close() => _closed = true;
}
