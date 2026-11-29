import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:webexapis/core/apicontract.dart';

class SessionTransferData {
  const SessionTransferData({
    required this.clientId,
    required this.accountId,
    required this.token,
    required this.exportedAt,
  });

  final String clientId;
  final String accountId;
  final Token token;
  final DateTime exportedAt;
}

/// Password-encrypted, versioned portable credentials; does no I/O.
///
/// The canonical public header is authenticated as AES-GCM AAD. Credentials and
/// timestamps exist only in the encrypted payload. All input failures share a
/// diagnostic which never includes passwords, credentials, or parser input.
/// Numeric metadata uses JSON numeric equality (for example, 1 and 1.0 are the
/// same version), not runtime-specific Dart int/double representation. Only the
/// fixed supported numeric values are accepted and used to reconstruct AAD.
class SessionTransferCodec {
  static const maxFileBytes = 64 * 1024;
  static const minPasswordCharacters = 12;
  static const maxPasswordCharacters = 1024;
  static const _format = 'webexlite-session';
  static const _iterations = 600000;

  Future<Uint8List> encrypt(SessionTransferData data, String password) async {
    _password(password);
    final payload = {
      'clientId': _string(data.clientId, 1024),
      'accountId': _string(data.accountId, 1024),
      'token': {
        'accessToken': _string(data.token.accessToken, 8192),
        'refreshToken': _string(data.token.refreshToken, 8192),
        'expiresIn': _date(data.token.expiresIn.toUtc().toIso8601String())
            .toIso8601String(),
      },
      'exportedAt':
          _date(data.exportedAt.toUtc().toIso8601String()).toIso8601String(),
    };
    final random = Random.secure();
    final salt = List<int>.generate(16, (_) => random.nextInt(256));
    final nonce = List<int>.generate(12, (_) => random.nextInt(256));
    final header = _header(base64Encode(salt), base64Encode(nonce));
    final key = await _key(password, salt);
    final box = await AesGcm.with256bits().encrypt(
      utf8.encode(jsonEncode(payload)),
      secretKey: key,
      nonce: nonce,
      aad: utf8.encode(jsonEncode(header)),
    );
    final result = Uint8List.fromList(utf8.encode(jsonEncode({
      ...header,
      'ciphertext': base64Encode(box.cipherText),
      'tag': base64Encode(box.mac.bytes),
    })));
    if (result.length > maxFileBytes) _invalid();
    return result;
  }

  Future<SessionTransferData> decrypt(Uint8List bytes, String password,
      {required String expectedClientId}) async {
    try {
      _password(password);
      _string(expectedClientId, 1024);
      if (bytes.isEmpty || bytes.length > maxFileBytes) _invalid();
      final envelope = _object(jsonDecode(utf8.decode(bytes)), const {
        'format',
        'version',
        'cipher',
        'kdf',
        'nonce',
        'ciphertext',
        'tag',
      });
      final kdf = _object(envelope['kdf'], const {
        'name',
        'iterations',
        'bits',
        'salt',
      });
      if (envelope['format'] != _format ||
          envelope['version'] != 1 ||
          envelope['cipher'] != 'AES-256-GCM' ||
          kdf['name'] != 'PBKDF2-HMAC-SHA256' ||
          kdf['iterations'] != _iterations ||
          kdf['bits'] != 256) {
        _invalid();
      }
      final salt = _base64(kdf['salt'], length: 16);
      final nonce = _base64(envelope['nonce'], length: 12);
      final ciphertext = _base64(envelope['ciphertext']);
      final tag = _base64(envelope['tag'], length: 16);
      final plaintext = await AesGcm.with256bits().decrypt(
        SecretBox(ciphertext, nonce: nonce, mac: Mac(tag)),
        secretKey: await _key(password, salt),
        aad: utf8.encode(jsonEncode(
            _header(kdf['salt'] as String, envelope['nonce'] as String))),
      );
      final payload = _object(jsonDecode(utf8.decode(plaintext)), const {
        'clientId',
        'accountId',
        'token',
        'exportedAt',
      });
      final token = _object(payload['token'], const {
        'accessToken',
        'refreshToken',
        'expiresIn',
      });
      final clientId = _string(payload['clientId'], 1024);
      final result = SessionTransferData(
        clientId: clientId,
        accountId: _string(payload['accountId'], 1024),
        token: Token(
          accessToken: _string(token['accessToken'], 8192),
          refreshToken: _string(token['refreshToken'], 8192),
          expiresIn: _date(token['expiresIn']),
        ),
        exportedAt: _date(payload['exportedAt']),
      );
      if (clientId != expectedClientId) _invalid();
      return result;
    } catch (_) {
      // Decoder and crypto exceptions may retain input or implementation detail.
      _invalid();
    }
  }

  void _password(String value) {
    if (value.length > maxPasswordCharacters ||
        value.runes.length < minPasswordCharacters) {
      _invalid();
    }
  }

  String _string(Object? value, int maxBytes) {
    if (value is! String ||
        value.length > maxBytes ||
        value.trim().isEmpty ||
        utf8.encode(value).length > maxBytes) {
      _invalid();
    }
    return value;
  }

  Map<String, dynamic> _object(Object? value, Set<String> keys) {
    if (value is! Map<String, dynamic> ||
        value.length != keys.length ||
        !keys.every(value.containsKey)) {
      _invalid();
    }
    return value;
  }

  Uint8List _base64(Object? value, {int? length}) {
    if (value is! String || value.isEmpty || value.length > maxFileBytes) {
      _invalid();
    }
    final bytes = base64Decode(value);
    if ((length != null && bytes.length != length) ||
        base64Encode(bytes) != value) {
      _invalid();
    }
    return bytes;
  }

  DateTime _date(Object? value) {
    if (value is! String || value.length > 27) _invalid();
    final date = DateTime.tryParse(value);
    // Round-trip equality rejects rollover dates, missing timezones and
    // noncanonical spellings rather than silently normalizing hostile input.
    if (date == null ||
        !date.isUtc ||
        date.year < 1 ||
        date.year > 9999 ||
        date.toIso8601String() != value) {
      _invalid();
    }
    return date;
  }

  Never _invalid() =>
      throw const FormatException('Invalid session transfer or password.');

  Map<String, Object> _header(String salt, String nonce) => {
        'format': _format,
        'version': 1,
        'cipher': 'AES-256-GCM',
        'kdf': {
          'name': 'PBKDF2-HMAC-SHA256',
          'iterations': _iterations,
          'bits': 256,
          'salt': salt,
        },
        'nonce': nonce,
      };

  Future<SecretKey> _key(String password, List<int> salt) =>
      Pbkdf2.hmacSha256(iterations: _iterations, bits: 256)
          .deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);
}
