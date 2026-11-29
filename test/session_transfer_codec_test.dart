import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/session_transfer_codec.dart';

const password = 'a long transfer passphrase';

SessionTransferData fixture() => SessionTransferData(
      clientId: 'client-id',
      accountId: 'account-id',
      token: Token(
        accessToken: 'fixture-access-token',
        refreshToken: 'fixture-refresh-token',
        expiresIn: DateTime.utc(2027, 1, 2, 3, 4, 5),
      ),
      exportedAt: DateTime.utc(2026, 11, 29, 1, 2, 3),
    );

void main() {
  test('round trips credentials without plaintext in portable bytes', () async {
    final codec = SessionTransferCodec();
    final original = fixture();
    final Uint8List bytes = await codec.encrypt(original, password);
    expect(bytes.length, lessThanOrEqualTo(64 * 1024));
    final encoded = utf8.decode(bytes);
    for (final secret in [
      original.clientId,
      original.accountId,
      original.token.accessToken,
      original.token.refreshToken,
      password,
    ]) {
      expect(encoded, isNot(contains(secret)));
    }
    final restored = await codec.decrypt(bytes, password,
        expectedClientId: original.clientId);
    expect(restored.clientId, original.clientId);
    expect(restored.accountId, original.accountId);
    expect(restored.token.toJson(), original.token.toJson());
    expect(restored.exportedAt, original.exportedAt);
  });

  group('bounded authenticated format', () {
    final codec = SessionTransferCodec();
    late Uint8List validBytes;
    late Map<String, dynamic> validEnvelope;
    late SecretKey fixtureKey;
    final fixedSalt = List<int>.generate(16, (i) => i);
    final fixedNonce = List<int>.generate(12, (i) => i + 16);
    final knownHeader = <String, dynamic>{
      'format': 'webexlite-session',
      'version': 1,
      'cipher': 'AES-256-GCM',
      'kdf': {
        'name': 'PBKDF2-HMAC-SHA256',
        'iterations': 600000,
        'bits': 256,
        'salt': base64Encode(fixedSalt),
      },
      'nonce': base64Encode(fixedNonce),
    };

    Map<String, dynamic> payload() => {
          'clientId': fixture().clientId,
          'accountId': fixture().accountId,
          'token': fixture().token.toJson(),
          'exportedAt': fixture().exportedAt.toIso8601String(),
        };
    Uint8List encode(Map<String, dynamic> map) =>
        Uint8List.fromList(utf8.encode(jsonEncode(map)));
    Future<Uint8List> seal(Map<String, dynamic> contents,
        {List<int>? aad}) async {
      final box = await AesGcm.with256bits().encrypt(
        utf8.encode(jsonEncode(contents)),
        secretKey: fixtureKey,
        nonce: fixedNonce,
        aad: aad ?? utf8.encode(jsonEncode(knownHeader)),
      );
      return encode({
        ...knownHeader,
        'ciphertext': base64Encode(box.cipherText),
        'tag': base64Encode(box.mac.bytes),
      });
    }

    Future<SessionTransferData> decrypt(Uint8List bytes,
            {String pass = password, String client = 'client-id'}) =>
        codec.decrypt(bytes, pass, expectedClientId: client);
    final safeFailure = throwsA(isA<FormatException>().having(
        (e) => e.toString(),
        'safe diagnostic',
        allOf(
          isNot(contains('fixture-access-token')),
          isNot(contains('fixture-refresh-token')),
          isNot(contains(password)),
          isNot(contains('sensitive-malformed-input')),
        )));

    setUpAll(() async {
      validBytes = await codec.encrypt(fixture(), password);
      validEnvelope =
          jsonDecode(utf8.decode(validBytes)) as Map<String, dynamic>;
      fixtureKey = await Pbkdf2.hmacSha256(iterations: 600000, bits: 256)
          .deriveKey(
              secretKey: SecretKey(utf8.encode(password)), nonce: fixedSalt);
    });

    test('uses fresh salt and nonce on every export', () async {
      final second =
          jsonDecode(utf8.decode(await codec.encrypt(fixture(), password)))
              as Map<String, dynamic>;
      expect(second['nonce'], isNot(validEnvelope['nonce']));
      expect(second['kdf']['salt'], isNot(validEnvelope['kdf']['salt']));
      expect(base64Decode(second['nonce'] as String), hasLength(12));
      expect(base64Decode(second['kdf']['salt'] as String), hasLength(16));
      expect(base64Decode(second['tag'] as String), hasLength(16));
      expect(second['kdf']['iterations'], 600000);
    });

    test('reads independently encrypted known format and fixed KDF', () async {
      final result = await decrypt(await seal(payload()));
      expect(result.accountId, fixture().accountId);
      expect(result.token.toJson(), fixture().token.toJson());
    });

    test('rejects wrong passwords without exposing credentials', () async {
      await expectLater(
          decrypt(validBytes, pass: 'a different long password'), safeFailure);
    });

    test('rejects a different OAuth client after authentication', () async {
      await expectLater(
          decrypt(validBytes, client: 'another-client'), safeFailure);
    });

    test('authenticates ciphertext, tag, nonce and salt', () async {
      for (final field in ['ciphertext', 'tag', 'nonce', 'salt']) {
        final changed =
            jsonDecode(jsonEncode(validEnvelope)) as Map<String, dynamic>;
        final location = field == 'salt' ? changed['kdf'] as Map : changed;
        final bytes = base64Decode(location[field] as String);
        bytes[0] ^= 1;
        location[field] = base64Encode(bytes);
        await expectLater(decrypt(encode(changed)), safeFailure);
      }
    });

    test('authenticates the canonical header as AAD', () async {
      await expectLater(
          decrypt(await seal(payload(), aad: const [])), safeFailure);
    });

    test('interprets equivalent raw JSON numbers consistently on all platforms',
        () async {
      // Construct wire text directly: JS JSON encoding normalizes 1.0 to 1.
      final raw = utf8.decode(validBytes);
      for (final numericText in [
        raw
            .replaceFirst('"version":1', '"version":1.0')
            .replaceFirst('"iterations":600000', '"iterations":600000.0')
            .replaceFirst('"bits":256', '"bits":256.0'),
        raw
            .replaceFirst('"version":1', '"version":1e0')
            .replaceFirst('"iterations":600000', '"iterations":6e5')
            .replaceFirst('"bits":256', '"bits":2.56e2'),
      ]) {
        final restored =
            await decrypt(Uint8List.fromList(utf8.encode(numericText)));
        expect(restored.accountId, fixture().accountId);
      }
    });

    test('rejects malformed, oversized and non-object input safely', () async {
      for (final bytes in [
        Uint8List(0),
        Uint8List(64 * 1024 + 1),
        Uint8List.fromList([0xff]),
        Uint8List.fromList(utf8.encode('sensitive-malformed-input')),
        Uint8List.fromList(utf8.encode('[]')),
        encode({}),
      ]) {
        await expectLater(decrypt(bytes), safeFailure);
      }
    });

    test('rejects unsupported and mistyped metadata before derivation',
        () async {
      final invalid = <Map<String, dynamic>>[];
      for (final entry in <String, dynamic>{
        'format': 'other-format',
        'version': 2,
        'cipher': 'AES-CBC',
        'nonce': base64Encode([0]),
        'tag': 'invalid-base64',
        'ciphertext': '',
        'extra': 'unexpected',
      }.entries) {
        invalid.add({...validEnvelope, entry.key: entry.value});
      }
      invalid.add({...validEnvelope, 'version': 1.5});
      invalid.add({...validEnvelope, 'version': '1'});
      invalid.add({...validEnvelope, 'kdf': 'PBKDF2'});
      for (final entry in <String, dynamic>{
        'name': 'PBKDF2-HMAC-SHA1',
        'iterations': 1,
        'bits': 128,
        'salt': base64Encode([0]),
        'unknown': true,
      }.entries) {
        invalid.add({
          ...validEnvelope,
          'kdf': {
            ...validEnvelope['kdf'] as Map<String, dynamic>,
            entry.key: entry.value,
          }
        });
      }
      invalid.add({
        ...validEnvelope,
        'kdf': {
          ...validEnvelope['kdf'] as Map<String, dynamic>,
          'iterations': 600000.5,
        }
      });
      for (final entry in {'iterations': '600000', 'bits': '256'}.entries) {
        invalid.add({
          ...validEnvelope,
          'kdf': {
            ...validEnvelope['kdf'] as Map<String, dynamic>,
            entry.key: entry.value,
          }
        });
      }
      for (final envelope in invalid) {
        await expectLater(decrypt(encode(envelope)), safeFailure);
      }
    });

    test('bounds password length on both paths and rejects blank client',
        () async {
      for (final pass in ['', 'short', 'x' * 1025, '😀' * 6]) {
        await expectLater(codec.encrypt(fixture(), pass), safeFailure);
        await expectLater(decrypt(validBytes, pass: pass), safeFailure);
      }
      await expectLater(decrypt(validBytes, client: ''), safeFailure);
      await expectLater(decrypt(validBytes, client: 'x' * 1025), safeFailure);
    });

    test('rejects empty and oversized credentials before export', () async {
      for (final field in [
        'clientId',
        'accountId',
        'accessToken',
        'refreshToken'
      ]) {
        for (final value in [
          '',
          '  ',
          'x' * (field.endsWith('Id') ? 1025 : 8193)
        ]) {
          final original = fixture();
          final data = SessionTransferData(
            clientId: field == 'clientId' ? value : original.clientId,
            accountId: field == 'accountId' ? value : original.accountId,
            token: Token(
              accessToken:
                  field == 'accessToken' ? value : original.token.accessToken,
              refreshToken:
                  field == 'refreshToken' ? value : original.token.refreshToken,
              expiresIn: original.token.expiresIn,
            ),
            exportedAt: original.exportedAt,
          );
          await expectLater(codec.encrypt(data, password), safeFailure);
        }
      }
    });

    test('bounds the final encrypted envelope even with JSON escaping',
        () async {
      final original = fixture();
      final data = SessionTransferData(
        clientId: original.clientId,
        accountId: original.accountId,
        token: Token(
          accessToken: '\u0000' * 8192,
          refreshToken: '\u0000' * 8192,
          expiresIn: original.token.expiresIn,
        ),
        exportedAt: original.exportedAt,
      );
      await expectLater(codec.encrypt(data, password), safeFailure);
    });

    test('rejects authenticated malformed payloads and invalid dates',
        () async {
      final invalid = <Map<String, dynamic>>[
        {...payload(), 'clientId': 42},
        {...payload(), 'accountId': ''},
        {...payload(), 'accountId': 'x' * 1025},
        {...payload(), 'token': []},
        {...payload(), 'exportedAt': '2026-02-30T00:00:00.000Z'},
        {...payload(), 'exportedAt': '2026-11-29'},
        {...payload(), 'extra': true},
      ];
      for (final entry in <String, dynamic>{
        'accessToken': true,
        'refreshToken': '',
        'expiresIn': 'not-a-date',
        'extra': true,
      }.entries) {
        invalid.add({
          ...payload(),
          'token': {
            ...fixture().token.toJson(),
            entry.key: entry.value,
          }
        });
      }
      for (final contents in invalid) {
        await expectLater(decrypt(await seal(contents)), safeFailure);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  });
}
