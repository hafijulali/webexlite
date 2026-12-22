import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/login_page/login_gateway.dart';

class IdentityBox extends Fake implements Box<dynamic> {
  final entries = <dynamic, dynamic>{};
  bool failDelete = false;
  bool failPut = false;
  final deleted = <dynamic>[];
  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      entries[key] ?? defaultValue;
  @override
  Future<void> delete(dynamic key) async {
    deleted.add(key);
    if (failDelete) throw StateError('storage fixture');
    entries.remove(key);
  }

  @override
  Future<void> put(dynamic key, dynamic value) async {
    if (failPut) throw StateError('storage fixture');
    entries[key] = value;
  }
}

Token credential(String account) => Token(
      accessToken: account,
      refreshToken: '',
      expiresIn: DateTime(2030),
    );

class BlockedSession extends Fake implements WebexServiceSession {
  final barrier = Completer<WebexApis?>();
  @override
  Future<WebexApis?> update(Token? token) => barrier.future;
}

void main() {
  late IdentityBox settings;
  late IdentityBox identity;
  late IdentityBox favorites;
  setUp(() {
    useLegacyDatabases = true;
    settings = IdentityBox();
    identity = IdentityBox()..entries['me'] = {'id': 'A'};
    favorites = IdentityBox()..entries['important-room'] = true;
    app.settingsDatabase = settings;
    app.currentUserDatabase = identity;
    app.favoritesDatabase = favorites;
    app.currentUserEmail = 'a@example.test';
    app.token = credential('A');
    app.accessToken = 'A';
  });
  tearDown(() {
    useLegacyDatabases = false;
    app.settingsDatabase = null;
    app.currentUserDatabase = null;
    app.favoritesDatabase = null;
    app.currentUserEmail = null;
    app.token = null;
    app.accessToken = null;
  });

  test('fresh login B clears A identity without deleting local favorites',
      () async {
    await WebexLoginGateway().saveToken(credential('B'));
    expect(identity.entries['me'], isNull);
    expect(app.currentUserEmail, isNull);
    expect(app.accessToken, 'B');
    expect(settings.entries[Constants().tokenSettingsKey]['accessToken'], 'B');
    expect(favorites.entries['important-room'], isTrue);
    expect(favorites.deleted, isEmpty);
  });

  test('logout invalidates identity before asynchronous transport teardown',
      () async {
    final services = BlockedSession();
    final generation = app.currentAccountGeneration;
    final signingOut = app.signOutServices(services: services);
    expect(app.currentUserEmail, isNull);
    expect(app.currentAccountGeneration, greaterThan(generation));
    services.barrier.complete(null);
    await signingOut;
  });

  test(
      'logout clears identity and credentials independently of storage failure',
      () async {
    settings.entries[Constants().tokenSettingsKey] = credential('A').toJson();
    settings.failDelete = true;
    final services =
        WebexServiceSession(createApi: (_) => throw StateError('unused'));
    try {
      await app.signOutServices(services: services);
    } catch (_) {}
    expect(app.currentUserEmail, isNull);
    expect(identity.entries['me'], isNull);
    expect(app.token, isNull);
    expect(app.accessToken, isNull);
    expect(favorites.deleted, isEmpty);
  });

  test('failed identity cleanup prevents publishing B credentials', () async {
    identity.failDelete = true;
    await expectLater(
        WebexLoginGateway().saveToken(credential('B')), throwsStateError);
    expect(app.currentUserEmail, isNull);
    expect(app.accessToken, isNot('B'));
    expect(settings.entries[Constants().tokenSettingsKey], isNull);
  });

  test('failed token persistence still invalidates old in-memory identity',
      () async {
    settings.failPut = true;
    await expectLater(
        WebexLoginGateway().saveToken(credential('B')), throwsStateError);
    expect(app.currentUserEmail, isNull);
    expect(identity.entries['me'], isNull);
    expect(app.accessToken, isNot('B'));
  });
}
