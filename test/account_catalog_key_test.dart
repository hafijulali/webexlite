import 'package:webexlite/core/services/account_platform_native.dart';
import 'dart:convert';
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/account_catalog_key.dart';

void main() {
  test('stalled vault read fails without generating or writing a key',
      () async {
    final pending = Completer<String?>();
    await expectLater(
      loadAccountCatalogKey(
        read: () => pending.future,
        write: (_) async => fail('Must not write'),
        generate: () => throw StateError('Must not generate'),
        catalogExists: false,
        operationTimeout: const Duration(milliseconds: 10),
      ),
      throwsA(isA<StateError>().having((error) => error.runtimeType.toString(),
          'type', 'CredentialVaultFailure')),
    );
    pending.complete(null);
    await Future<void>.delayed(Duration.zero);
  });

  test('macOS ad-hoc release opt-in selects the login Keychain', () {
    expect(
        macAccountKeychainOptions(debug: false, loginKeychain: true)
            .usesDataProtectionKeychain,
        isFalse);
    expect(
        macAccountKeychainOptions(debug: false, loginKeychain: false)
            .usesDataProtectionKeychain,
        isTrue);
    expect(
        macAccountKeychainOptions(debug: true, loginKeychain: false)
            .usesDataProtectionKeychain,
        isFalse);
  });

  test('vault failure has a typed boundary without exposing the cause',
      () async {
    await expectLater(
        loadAccountCatalogKey(
          read: () async => throw StateError('synthetic-private-value'),
          write: (_) async => fail('must not write after a vault read failure'),
          catalogExists: true,
        ),
        throwsA(predicate<Object>((error) =>
            error.runtimeType.toString() == 'CredentialVaultFailure' &&
            error is StateError &&
            !error.toString().contains('synthetic-private-value'))));
  });

  test('new catalog persists and verifies one random 256-bit key', () async {
    String? saved;
    var writes = 0;
    final key = await loadAccountCatalogKey(
      read: () async => saved,
      write: (value) async {
        writes++;
        saved = value;
      },
      catalogExists: false,
      generate: () => List.generate(32, (index) => index),
    );
    expect(key, List.generate(32, (index) => index));
    expect(base64Decode(saved!), key);
    expect(writes, 1);
  });

  test('existing catalog never manufactures a replacement key', () async {
    var writes = 0;
    await expectLater(
        loadAccountCatalogKey(
          read: () async => null,
          write: (_) async {
            writes++;
          },
          catalogExists: true,
        ),
        throwsStateError);
    expect(writes, 0);
  });

  test('malformed stored key is rejected without rewriting it', () async {
    var writes = 0;
    await expectLater(
        loadAccountCatalogKey(
          read: () async => base64Encode([1, 2]),
          write: (_) async {
            writes++;
          },
          catalogExists: false,
        ),
        throwsStateError);
    expect(writes, 0);
  });

  test('vault errors fail closed instead of falling back to plaintext',
      () async {
    await expectLater(
        loadAccountCatalogKey(
          read: () async => throw StateError('vault unavailable'),
          write: (_) async => fail('must not overwrite an unavailable vault'),
          catalogExists: false,
        ),
        throwsStateError);
  });

  test('a key not durably readable cannot initialize a catalog', () async {
    await expectLater(
        loadAccountCatalogKey(
          read: () async => null,
          write: (_) async {},
          catalogExists: false,
        ),
        throwsStateError);
  });

  test('simultaneous first opens share exactly one key and box creation',
      () async {
    final pending = Completer<Box<dynamic>>();
    var opens = 0;
    final loader = AccountCatalogLoader(() {
      opens++;
      return pending.future;
    });
    final first = loader.open();
    final second = loader.open();
    final box = _Box();
    pending.complete(box);
    expect(await first, same(box));
    expect(await second, same(box));
    expect(await loader.open(), same(box));
    expect(opens, 1);
  });
}

class _Box extends Fake implements Box<dynamic> {
  @override
  bool get isOpen => true;
}
