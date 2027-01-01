import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

enum RecoveryArchiveKind { portableBackup, opaqueSalvage }

/// Encrypts an existing backup ZIP or opaque salvage bytes before export.
/// The format authenticates the archive kind, chunk order, and final marker.
class RecoveryArchive {
  static const backupLimit = 64 * 1024 * 1024;
  static const fileLimit = 8 * 1024 * 1024 * 1024;
  static const chunkSize = 256 * 1024;
  static const _magic = [87, 88, 76, 82, 1]; // WXLR v1
  static const _headerSize = 30; // magic, kind, salt and nonce prefix
  final _cipher = AesGcm.with256bits();

  static bool recognizes(List<int> bytes) =>
      bytes.length >= _magic.length &&
      List.generate(_magic.length, (i) => bytes[i] == _magic[i])
          .every((v) => v);

  static void validatePassword(String password) {
    if (password.length > 1024 || password.runes.length < 12) {
      throw const FormatException(
          'Use a password with at least 12 characters.');
    }
  }

  Future<SecretKey> _key(String password, List<int> salt) async {
    validatePassword(password);
    return Pbkdf2.hmacSha256(iterations: 600000, bits: 256)
        .deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);
  }

  static Uint8List _word(int value) =>
      (ByteData(4)..setUint32(0, value)).buffer.asUint8List();

  Stream<List<int>> seal(Stream<List<int>> source, String password,
      RecoveryArchiveKind kind) async* {
    final random = Random.secure();
    final salt = List<int>.generate(16, (_) => random.nextInt(256));
    final noncePrefix = List<int>.generate(8, (_) => random.nextInt(256));
    final header = [..._magic, kind.index, ...salt, ...noncePrefix];
    final key = await _key(password, salt);
    var counter = 0;
    var total = 0;
    Future<List<int>> sealChunk(List<int> data) async {
      final index = _word(counter++);
      final length = _word(data.length);
      final box = await _cipher.encrypt(data,
          secretKey: key,
          nonce: [...noncePrefix, ...index],
          aad: [...header, ...index, ...length]);
      return [...length, ...box.cipherText, ...box.mac.bytes];
    }

    yield header;
    await for (final chunk in source) {
      total += chunk.length;
      if (total >
          (kind == RecoveryArchiveKind.portableBackup
              ? backupLimit
              : fileLimit)) {
        throw const FormatException(
            'The selected data exceeds the export limit.');
      }
      for (var offset = 0; offset < chunk.length; offset += chunkSize) {
        final end = min(offset + chunkSize, chunk.length);
        yield await sealChunk(chunk.sublist(offset, end));
      }
    }
    yield await sealChunk(const []);
  }

  Future<Uint8List> openBackup(Uint8List bytes, String password) async {
    try {
      if (bytes.length < _headerSize + 20 ||
          !recognizes(bytes) ||
          bytes[5] != RecoveryArchiveKind.portableBackup.index) {
        throw const FormatException();
      }
      final header = Uint8List.sublistView(bytes, 0, _headerSize);
      final prefix = Uint8List.sublistView(header, 22);
      final key = await _key(password, Uint8List.sublistView(header, 6, 22));
      var offset = _headerSize;
      var counter = 0;
      final result = BytesBuilder(copy: false);
      while (bytes.length - offset >= 20 &&
          counter < backupLimit ~/ chunkSize + 1) {
        final length =
            ByteData.sublistView(bytes, offset, offset + 4).getUint32(0);
        if (length > chunkSize ||
            bytes.length - offset < 20 + length ||
            result.length + length > backupLimit) {
          throw const FormatException();
        }
        final index = _word(counter++);
        final next = offset + 4 + length;
        final chunk = await _cipher.decrypt(
          SecretBox(Uint8List.sublistView(bytes, offset + 4, next),
              nonce: [...prefix, ...index],
              mac: Mac(Uint8List.sublistView(bytes, next, next + 16))),
          secretKey: key,
          aad: [...header, ...index, ..._word(length)],
        );
        offset = next + 16;
        if (length == 0) {
          if (offset == bytes.length && result.isNotEmpty) {
            return result.takeBytes();
          }
          throw const FormatException();
        }
        result.add(chunk);
      }
    } catch (_) {
      // Do not surface passwords, plaintext, or library exception payloads.
    }
    throw const FormatException('Invalid encrypted backup or password.');
  }
}
