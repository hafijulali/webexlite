@TestOn('vm')
library;
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/account_refresh_binding.dart';

void main() {
  test('canonical reconciliation advances only the matching API refresh owner', () async {
    final directory = await Directory.systemTemp.createTemp('refresh-binding-');
    Hive.init(directory.path);
    try {
      final repository = AccountRepository(
        accountsBox: await Hive.openBox('accounts'),
        settingsBox: await Hive.openBox('settings'));
      await repository.recover();
      Token token(String value) => Token(accessToken: value, refreshToken: value,
          expiresIn: DateTime.utc(2035));
      final a = await repository.upsertVerified(VerifiedAccount(token: token('A'), userId: 'A'));
      final stale = AccountRefreshBinding(repository, a);
      final current = AccountRefreshBinding(repository, a);
      expect(await stale.persist(token('A2')), isTrue);
      current.acceptCanonical(repository.get(a.uid)!);
      expect(await current.persist(token('A3')), isTrue);
      expect(await stale.persist(token('obsolete')), isFalse);
      expect(repository.get(a.uid)!.token!.accessToken, 'A3');
      await repository.signOut(a.uid);
      expect(await current.persist(token('after-signout')), isFalse);
    } finally {
      await Hive.close();
      await directory.delete(recursive: true);
    }
  });
}
