import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:hive_ce/hive.dart';
import 'startup_failure.dart';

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
  Duration? operationTimeout,
}) async {
  Future<T> bounded<T>(Future<T> operation) => operationTimeout == null
      ? operation
      : operation.timeout(operationTimeout);

  try {
    var encoded = await bounded(read());
    if (encoded == null) {
      if (catalogExists) {
        throw CredentialVaultFailure(
            sourceType: 'StateError',
            reason: CredentialVaultReason.missingExistingKey);
      }
      final generated = (generate ?? Hive.generateSecureKey)();
      if (generated.length != 32 ||
          generated.any((value) => value < 0 || value > 255)) {
        throw CredentialVaultFailure(
            sourceType: 'StateError',
            reason: CredentialVaultReason.invalidGeneratedKey);
      }
      encoded = base64Encode(generated);
      await bounded(write(encoded));
      if (await bounded(read()) != encoded) {
        throw CredentialVaultFailure(
            sourceType: 'StateError',
            reason: CredentialVaultReason.writeVerificationFailed);
      }
    }
    final key = base64Decode(encoded);
    if (key.length != 32) {
      throw CredentialVaultFailure(
          sourceType: 'StateError',
          reason: CredentialVaultReason.invalidStoredKey);
    }
    return List<int>.unmodifiable(key);
  } on TimeoutException {
    throw CredentialVaultFailure(
      sourceType: 'TimeoutException',
      reason: CredentialVaultReason.operationTimedOut,
    );
  } on CredentialVaultFailure {
    rethrow;
  } catch (error) {
    final details = error is PlatformException &&
            error.code == 'Unexpected security result code'
        ? error.details
        : null;
    throw CredentialVaultFailure(
      sourceType: error.runtimeType.toString(),
      osStatus: details is int ? details : null,
    );
  }
}
