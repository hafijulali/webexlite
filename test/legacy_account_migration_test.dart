@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/accounts/accounts.dart';
import 'package:webexlite/core/services/legacy_account_migration.dart';

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  late Directory directory;
  late Box<dynamic> settings, catalog, messages, currentuser;
  late AccountRepository repository;
  late AccountStorage storage;
  final token = Token(
      accessToken: 'synthetic-A',
      refreshToken: 'synthetic-R',
      expiresIn: DateTime.utc(2035));

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('legacy-account-test-');
    Hive.init(directory.path);
    settings = await Hive.openBox('settings');
    catalog = await Hive.openBox('accounts');
    messages = await Hive.openBox('messages');
    currentuser = await Hive.openBox('currentuser');
    await currentuser.put('me', {
      'id': 'person-A',
      'emails': ['a@example.invalid'],
      'displayName': 'Saved A'
    });
    repository = AccountRepository(accountsBox: catalog, settingsBox: settings);
    storage = AccountStorage();
    await repository.recover();
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  LegacyAccountMigration migration(
          {Future<void> Function()? beforePublish,
          Future<VerifiedAccount> Function(Token)? verify,
          Map<String, Box<dynamic>> extra = const {}}) =>
      LegacyAccountMigration(
          verifyCredential: verify ??
              (candidate) async => VerifiedAccount(
                  token: candidate,
                  userId: 'person-A',
                  userEmail: 'a@example.invalid',
                  displayName: 'Verified A'),
          repository: repository,
          storage: storage,
          legacyBoxes: {
            'settings': settings,
            'messages': messages,
            'currentuser': currentuser,
            ...extra,
          },
          beforePublish: beforePublish);

  test('matching API identity can open a fresh account with its retained cache',
      () async {
    await settings.put('Token', token.toJson());
    await settings.put('theme', 'indigo');
    await messages.put('old', {'text': 'unowned cache'});
    var stopped = false;
    expect(
        await migration(beforePublish: () async {
          expect(repository.state.activeUid, isNull);
          expect(settings.get('Token'), isNotNull);
          stopped = true;
        }).run(),
        isFalse);
    expect(stopped, isTrue);
    final account = repository.accounts.single;
    expect(account.userId, 'person-A');
    expect(account.userEmail, 'a@example.invalid');
    expect(account.displayName, 'Verified A');
    expect(account.authState, AccountAuthState.signedIn);
    expect(repository.state.activeUid, account.uid);
    expect(settings.get('Token'), isNull);
    expect(settings.get('theme'), 'indigo');
    expect(messages.get('old'), containsPair('text', 'unowned cache'));
    expect((await storage.open(account.uid)).boxes['messages']!.get('old'),
        containsPair('text', 'unowned cache'));
  });

  test(
      'an offline backup keeps its credential and reopens matching favorites after restart',
      () async {
    final favorite = {'id': 'synthetic-room', 'title': 'Saved legacy room'};
    var favorites = await Hive.openBox<dynamic>('favorites');
    await currentuser.clear();
    await settings.put('Token', token.toJson());
    expect(
        await migration(verify: (_) async => throw StateError('offline')).run(),
        isTrue);
    await favorites.put('synthetic-room', favorite);
    // A later verified self lookup can make the next startup eligible for handoff.
    await currentuser.put('me', {'id': 'person-A'});
    await Hive.close();
    Hive.init(directory.path);
    settings = await Hive.openBox('settings');
    catalog = await Hive.openBox('accounts');
    messages = await Hive.openBox('messages');
    currentuser = await Hive.openBox('currentuser');
    favorites = await Hive.openBox<dynamic>('favorites');
    repository = AccountRepository(accountsBox: catalog, settingsBox: settings);
    storage = AccountStorage();
    await repository.recover();
    expect(await migration(extra: {'favorites': favorites}).run(), isFalse);
    final canonical = await storage.open(repository.state.activeUid!);
    expect(canonical.boxes['favorites']!.get('synthetic-room'), favorite);
    expect(favorites.get('synthetic-room'), favorite,
        reason: 'The legacy favorite is retained on disk, not deleted');
  });

  test('mismatched cached identity cannot attach its data to the API account',
      () async {
    await currentuser.put('me', {
      'id': 'other-person',
      'emails': ['a@example.invalid']
    });
    await settings.put('Token', token.toJson());
    await messages.put('old', 'retained');
    expect(await migration().run(), isFalse);
    final account = repository.accounts.single;
    expect(account.userId, 'person-A');
    expect(
        (await storage.open(account.uid)).boxes['messages']!.isEmpty, isTrue);
    expect(settings.get('Token'), isNull);
    expect(messages.get('old'), 'retained');
  });

  test('cached legacy identity never overwrites an existing canonical account',
      () async {
    await settings.put('Token', token.toJson());
    final staged = await repository.upsertVerified(VerifiedAccount(
        token: token, userId: 'person-A', userEmail: 'old@example.invalid'));
    final existing = await storage.open(staged.uid);
    await existing.boxes['messages']!.put('canonical', 'private');
    expect(await migration().run(), isFalse);
    expect(repository.accounts.single.uid, staged.uid);
    expect(repository.state.activeUid, staged.uid);
    expect(repository.get(staged.uid)!.userEmail, 'a@example.invalid');
    expect(existing.boxes['messages']!.get('canonical'), 'private');
    expect(settings.get('Token'), isNull);
  });

  test('unbound handoff marker cannot reopen an existing orphan namespace',
      () async {
    const orphanUid = '11111111-1111-4111-8111-111111111111';
    final orphan = await storage.open(orphanUid);
    await orphan.boxes['messages']!.put('private', 'not owned by this import');
    await settings.put('Token', token.toJson());
    await settings
        .put('legacyAccountHandoff', {'uid': orphanUid, 'userId': 'person-A'});
    expect(await migration().run(), isFalse);
    final account = repository.accounts.single;
    expect(account.uid, isNot(orphanUid));
    expect(
        (await storage.open(account.uid)).boxes['messages']!.isEmpty, isTrue);
    expect(
        orphan.boxes['messages']!.get('private'), 'not owned by this import');
  });

  test('tokenless migration neither invents an account nor discards data',
      () async {
    await messages.put('draft', 'retained');
    expect(await migration().run(), isFalse);
    expect(repository.accounts, isEmpty);
    expect(messages.get('draft'), 'retained');
  });

  test('malformed credential is retired without deleting unowned caches',
      () async {
    await settings.put('Token', {'accessToken': 42});
    await messages.put('draft', 'retained');
    expect(await migration().run(), isFalse);
    expect(settings.get('Token'), isNull);
    expect(repository.accounts, isEmpty);
    expect(messages.get('draft'), 'retained');
  });

  test('a newer catalog write supersedes in-flight credential verification',
      () async {
    await settings.put('Token', token.toJson());
    final entered = Completer<void>();
    final result = Completer<VerifiedAccount>();
    final migrating = migration(verify: (_) {
      entered.complete();
      return result.future;
    }).run();
    final rejected = expectLater(migrating, throwsStateError);
    await entered.future;
    final newer = await repository.upsertVerified(
        VerifiedAccount(token: token, userId: 'different-owner'));
    result.complete(VerifiedAccount(token: token, userId: 'person-A'));
    await rejected;
    expect(repository.accounts.single.uid, newer.uid);
    expect(repository.state.activeUid, isNull);
    expect(settings.get('Token'), token.toJson());
  });

  test('credential replacement during handoff prevents selection or retirement',
      () async {
    await settings.put('Token', token.toJson());
    await messages.put('old', 'retained');
    final started = Completer<void>();
    final release = Completer<void>();
    final migrator = LegacyAccountMigration(
        verifyCredential: (candidate) async =>
            VerifiedAccount(token: candidate, userId: 'person-A'),
        repository: repository,
        storage: storage,
        legacyBoxes: {
          'settings': settings,
          'messages': messages,
          'currentuser': currentuser
        },
        beforePublish: () {
          started.complete();
          return release.future;
        });
    final running = migrator.run();
    await started.future;
    final newer = {...token.toJson(), 'refreshToken': 'newer-refresh'};
    await settings.put('Token', newer);
    release.complete();
    await expectLater(running, throwsStateError);
    expect(repository.accounts.single.token!.toJson(), token.toJson());
    expect(repository.state.activeUid, isNull);
    expect(settings.get('Token'), newer);
    expect(messages.get('old'), 'retained');
  });

  test('publication rechecks credential ownership after legacy teardown',
      () async {
    await settings.put('Token', token.toJson());
    final newer = {...token.toJson(), 'accessToken': 'newer-account'};
    await expectLater(
        migration(beforePublish: () async {
          await settings.put('Token', newer);
        }).run(),
        throwsStateError);
    expect(repository.state.activeUid, isNull);
    expect(settings.get('Token'), newer);
  });

  test(
      'failed teardown leaves a resumable staged UID and preserves OAuth intent',
      () async {
    await settings.put('Token', token.toJson());
    await settings.put('oauth_pending_login', {'state': 'active-add-intent'});
    await settings.put('code_verifier', 'active-add-verifier');
    await expectLater(
        migration(beforePublish: () async {
          throw StateError('teardown failed');
        }).run(),
        throwsStateError);
    final staged = repository.accounts.single;
    expect(repository.state.activeUid, isNull);
    expect(settings.get('Token'), token.toJson());
    expect(await migration().run(), isFalse);
    expect(repository.accounts.single.uid, staged.uid);
    expect(settings.get('oauth_pending_login'), {'state': 'active-add-intent'});
    expect(settings.get('code_verifier'), 'active-add-verifier');
  });
}
