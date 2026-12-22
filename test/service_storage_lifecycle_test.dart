import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart' as app;

Token credential(String value) => Token(
    accessToken: value,
    refreshToken: '',
    expiresIn: DateTime.now().add(const Duration(hours: 1)));

class TokenBox extends Fake implements Box<dynamic> {
  dynamic stored;
  int deletions = 0;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => stored ?? defaultValue;
  @override
  Future<void> delete(dynamic key) async {
    stored = null;
    deletions++;
  }
}

class SessionApi extends Fake implements WebexApis {
  @override
  Token? token;
  bool failSignOut = false;
  int signOuts = 0;
  final events = StreamController<Map<String, dynamic>>.broadcast();
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => events.stream;
  @override
  void setToken(Token next) {
    token = next;
  }

  @override
  Future<void> connectMercury() async {}
  @override
  Future<void> signOut() async {
    signOuts++;
    if (failSignOut) throw StateError('fixture disconnect failure');
    token = null;
  }
}

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  tearDown(() {
    app.settingsDatabase = null;
    app.token = null;
    app.accessToken = null;
  });

  test(
      'queued removal applies captured null even if storage already has next login',
      () async {
    final apis = <SessionApi>[];
    final session = WebexServiceSession(createApi: (token) {
      final api = SessionApi()..token = token;
      apis.add(api);
      return api;
    });
    final old = credential('old').toJson();
    final next = credential('next').toJson();
    final box = TokenBox()..stored = next;
    app.settingsDatabase = box;
    await app.applyStoredToken(old, services: session);
    await app.applyStoredToken(null, services: session);
    expect(session.current, isNull);
    expect(apis.first.signOuts, 1);
    expect(box.stored, same(next));
    await app.applyStoredToken(next, services: session);
    expect(apis.length, 2);
    expect(session.current!.token!.accessToken, 'next');
    await app.signOutServices(services: session);
    for (final api in apis) {
      await api.events.close();
    }
  });

  test(
      'logout clears persisted and global credentials despite disconnect failure',
      () async {
    final api = SessionApi()..failSignOut = true;
    final session =
        WebexServiceSession(createApi: (value) => api..token = value);
    final box = TokenBox()..stored = credential('stored').toJson();
    app.settingsDatabase = box;
    await app.applyStoredToken(box.stored, services: session);
    expect(app.accessToken, 'stored');
    await app.signOutServices(services: session);
    expect(app.token, isNull);
    expect(app.accessToken, isNull);
    expect(box.stored, isNull);
    expect(box.deletions, 1);
    expect(session.current, isNull);
    expect(api.signOuts, 1);
    await api.events.close();
  });

  test('real Hive token deletion cannot recreate API or notification session',
      () async {
    final directory =
        await Directory.systemTemp.createTemp('webex-token-watch-');
    Hive.init(directory.path);
    final box = await Hive.openBox<dynamic>('settings');
    final key = Constants().tokenSettingsKey;
    final stored = credential('signed-out-token').toJson();
    final apis = <SessionApi>[];
    final session = WebexServiceSession(createApi: (token) {
      final api = SessionApi()..token = token;
      apis.add(api);
      return api;
    });
    app.settingsDatabase = box;
    await box.put(key, stored);
    await app.applyStoredToken(stored, services: session);
    expect(app.messageNotifications.isBoundTo(apis.single), isTrue);
    final deletionApplied = Completer<BoxEvent>();
    final subscription = box.watch(key: key).asyncMap((event) async {
      await app.applyStoredTokenChange(event, services: session);
      if (event.deleted && !deletionApplied.isCompleted) {
        deletionApplied.complete(event);
      }
    }).listen((_) {});
    try {
      await app.signOutServices(services: session);
      final deletion =
          await deletionApplied.future.timeout(const Duration(seconds: 3));
      expect(deletion.deleted, isTrue);
      // Installed HiveCE emits the removed credential as the deletion value.
      // Reading event.value alone would sign the old account back in.
      expect(deletion.value, stored);
      expect(box.containsKey(key), isFalse);
      expect(session.current, isNull);
      expect(apis, hasLength(1));
      expect(apis.any(app.messageNotifications.isBoundTo), isFalse);
      expect(app.messageNotifications.pending, isNull);
      expect(app.token, isNull);
      expect(app.accessToken, isNull);
    } finally {
      await subscription.cancel();
      await session.update(null);
      app.messageNotifications.endSession();
      app.settingsDatabase = null;
      for (final api in apis) {
        await api.events.close();
      }
      await box.close();
      await directory.delete(recursive: true);
    }
  });
}
