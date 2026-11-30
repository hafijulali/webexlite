import 'dart:convert';
import 'package:hive_ce/hive.dart';

/// Coalesces first-open callers before they can generate different vault keys.
class AccountCatalogLoader {
  AccountCatalogLoader(this._create);
  final Future<Box<dynamic>> Function() _create;
  Box<dynamic>? _box;
  Future<Box<dynamic>>? _opening;

  Future<Box<dynamic>> open() {
    final box = _box;
    if (box != null && box.isOpen) return Future.value(box);
    return _opening ??= _load();
  }

  Future<Box<dynamic>> _load() async {
    try {
      return _box = await _create();
    } finally {
      _opening = null;
    }
  }
}

/// The vault owns the key; Hive owns only ciphertext. A missing key must never
/// cause an existing catalog to be replaced or opened without encryption.
Future<List<int>> loadAccountCatalogKey({
  required Future<String?> Function() read,
  required Future<void> Function(String value) write,
  required bool catalogExists,
  List<int> Function()? generate,
}) async {
  try {
    var encoded = await read();
    if (encoded == null) {
      if (catalogExists) throw StateError('Existing catalog key unavailable.');
      final generated = (generate ?? Hive.generateSecureKey)();
      if (generated.length != 32 ||
          generated.any((value) => value < 0 || value > 255)) {
        throw StateError('Invalid generated key.');
      }
      encoded = base64Encode(generated);
      await write(encoded);
      if (await read() != encoded) {
        throw StateError('Vault key was not durably saved.');
      }
    }
    final key = base64Decode(encoded);
    if (key.length != 32) throw StateError('Invalid stored key.');
    return List<int>.unmodifiable(key);
  } catch (_) {
    throw StateError('The account credential vault is unavailable. '
        'No account database was replaced.');
  }
}
