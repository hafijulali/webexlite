@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/database_backup_app.dart';
import 'package:webexlite/core/services/database_backup_import.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/main.dart' as root;

class _Api extends Fake implements WebexApis {
  _Api(this.token);
  @override
  Token? token;
  final stopped = Completer<void>();
  Completer<void>? stopGate;
  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();
  @override
  Future<void> connectMercury() async {}
  @override
  Future<void> signOut() async {
    if (!stopped.isCompleted) stopped.complete();
    await stopGate?.future;
    token = null;
  }

  @override
  void setToken(Token value) => token = value;
}

class _FailOnceImporter extends DatabaseBackupImporter {
  bool failed = false;
  Map<String, dynamic>? concurrentCredential;
  @override
  Future<void> restore(
      DatabaseSnapshot snapshot, Map<String, Box<dynamic>> boxes,
      {required String settingsBoxName,
      required String tokenKey,
      void Function()? beforeTokenPublish}) async {
    if (!failed) {
      failed = true;
      await boxes['messages']!.clear();
      await boxes['messages']!.put('partial', 'interrupted restore');
      await boxes['currentuser']!
          .put('me', {'email': 'partial@example.invalid'});
      if (concurrentCredential != null) {
        await boxes[settingsBoxName]!.put(tokenKey, concurrentCredential);
      }
      throw StateError('Synthetic restore failure');
    }
    return super.restore(snapshot, boxes,
        settingsBoxName: settingsBoxName,
        tokenKey: tokenKey,
        beforeTokenPublish: beforeTokenPublish);
  }
}

class _AccountView extends StatefulWidget {
  const _AccountView(this.account, this.onDispose);
  final String account;
  final VoidCallback onDispose;
  @override
  State<_AccountView> createState() => _AccountViewState();
}

class _AccountViewState extends State<_AccountView> {
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Text(widget.account, textDirection: TextDirection.ltr);
}

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  TestWidgetsFlutterBinding.ensureInitialized();
  final constants = Constants();
  late Directory directory;
  late Map<String, Box<dynamic>> boxes;
  late WebexServiceSession services;
  late List<_Api> clients;
  void Function(Token)? onCreate;
  Token credential(String name) => Token(
      accessToken: name,
      refreshToken: 'refresh-$name',
      expiresIn: DateTime.utc(2030));

  DatabaseSnapshot incoming({bool withToken = true}) => {
        for (final name in boxes.keys) name: <dynamic, dynamic>{},
        'settings': {
          if (withToken)
            constants.tokenSettingsKey: credential('imported').toJson(),
          constants.maxItemsSettingsKey: 55,
        },
        'messages': {'imported': 'new account cache'},
        'currentuser': {
          'me': {'email': 'imported@example.invalid'}
        },
      };

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('backup-lifecycle-');
    Hive.init(directory.path);
    boxes = {};
    for (final name in [
      'settings',
      'currentuser',
      'block',
      'people',
      'search',
      'rooms',
      'messages',
      'meetings',
      'calls',
      'favorites',
      constants.appName
    ]) {
      boxes[name] = await Hive.openBox<dynamic>(name);
    }
    app.settingsDatabase = boxes['settings'];
    app.currentUserDatabase = boxes['currentuser'];
    app.blockDatabase = boxes['block'];
    app.peopleDatabase = boxes['people'];
    app.searchDatabase = boxes['search'];
    app.roomsDatabase = boxes['rooms'];
    app.messagesDatabase = boxes['messages'];
    app.meetingsDatabase = boxes['meetings'];
    app.callsDatabase = boxes['calls'];
    app.favoritesDatabase = boxes['favorites'];
    app.databaseRestoreInProgress.value = false;
    app.databaseRestoreUiBarrier = null;
    app.maxItems = 20;
    clients = [];
    onCreate = null;
    services = WebexServiceSession(createApi: (value) {
      onCreate?.call(value);
      final api = _Api(value);
      clients.add(api);
      return api;
    });
    await boxes['settings']!.putAll({
      constants.tokenSettingsKey: credential('original').toJson(),
      constants.maxItemsSettingsKey: 20,
    });
    await boxes['currentuser']!
        .put('me', {'email': 'original@example.invalid'});
    await boxes['messages']!.put('original', 'original account cache');
    await app.applyStoredToken(credential('original').toJson(),
        services: services);
  });

  tearDown(() async {
    app.databaseRestoreUiBarrier = null;
    app.databaseRestoreInProgress.value = false;
    for (final client in clients) {
      final gate = client.stopGate;
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await services.update(null);
    app.activeWebexApi.value = null;
    await Hive.close();
    await directory.delete(recursive: true);
    app.settingsDatabase = null;
    app.currentUserDatabase = null;
    app.blockDatabase = null;
    app.peopleDatabase = null;
    app.searchDatabase = null;
    app.roomsDatabase = null;
    app.messagesDatabase = null;
    app.meetingsDatabase = null;
    app.callsDatabase = null;
    app.favoritesDatabase = null;
    app.token = null;
    app.accessToken = null;
  });

  test(
      'quiesces old account before writes and activates only complete cloned data',
      () async {
    final old = clients.single;
    old.stopGate = Completer<void>();
    var uiRemoved = false;
    app.databaseRestoreUiBarrier = () async {
      uiRemoved = true;
    };
    final snapshot = incoming();
    final backup = AppDatabaseBackup(services: services);
    final originalGeneration = app.currentAccountGeneration;
    onCreate = (value) {
      expect(value.accessToken, 'imported');
      expect(boxes['messages']!.toMap(), {'imported': 'new account cache'});
      expect(app.maxItems, 55);
    };
    final restoring = backup.restoreBackup(snapshot);
    await old.stopped.future;
    expect(uiRemoved, isTrue);
    expect(app.databaseRestoreInProgress.value, isTrue);
    expect(backup.canImport, isFalse);
    expect(app.currentAccountGeneration, greaterThan(originalGeneration));
    expect(app.messageNotifications.isBoundTo(old), isFalse);
    expect(boxes['messages']!.toMap(), {'original': 'original account cache'});
    await expectLater(backup.restoreBackup(incoming()), throwsStateError);
    snapshot['messages']!['mutated-after-validation'] = 'must not appear';
    await app.applyStoredTokenChange(
        BoxEvent(
            constants.tokenSettingsKey, credential('original').toJson(), false),
        services: services);
    expect(clients, hasLength(1));
    old.stopGate!.complete();
    await restoring;
    expect(app.databaseRestoreInProgress.value, isFalse);
    expect(app.activeWebexApi.value, same(clients.last));
    expect(app.accessToken, 'imported');
    expect(clients, hasLength(2));
  });

  test('invalid snapshot leaves session, caches and busy gate untouched',
      () async {
    final old = clients.single;
    await expectLater(
        AppDatabaseBackup(services: services).restoreBackup({'settings': {}}),
        throwsFormatException);
    expect(old.stopped.isCompleted, isFalse);
    expect(app.activeWebexApi.value, same(old));
    expect(app.accessToken, 'original');
    expect(app.databaseRestoreInProgress.value, isFalse);
    expect(boxes['messages']!.containsKey('original'), isTrue);
  });

  test(
      'ordinary failure restores original cache, identity, settings and account last',
      () async {
    onCreate = (value) {
      expect(value.accessToken, 'original');
      expect(
          boxes['messages']!.toMap(), {'original': 'original account cache'});
      expect(boxes['currentuser']!.get('me'),
          {'email': 'original@example.invalid'});
      expect(app.maxItems, 20);
    };
    await expectLater(
        AppDatabaseBackup(services: services, importer: _FailOnceImporter())
            .restoreBackup(incoming()),
        throwsStateError);
    expect(app.accessToken, 'original');
    expect(clients, hasLength(2));
    expect(app.activeWebexApi.value, same(clients.last));
    expect(app.databaseRestoreInProgress.value, isFalse);
  });

  test('unexpected concurrent login is never overwritten by rollback',
      () async {
    final importer = _FailOnceImporter()
      ..concurrentCredential = credential('newer').toJson();
    await expectLater(
        AppDatabaseBackup(services: services, importer: importer)
            .restoreBackup(incoming()),
        throwsStateError);
    expect(boxes['settings']!.get(constants.tokenSettingsKey),
        credential('newer').toJson());
    expect(boxes['messages']!.get('partial'), 'interrupted restore');
    expect(app.accessToken, 'newer');
    expect(app.databaseRestoreInProgress.value, isFalse);
  });

  test(
      'activation reconciles a newer persisted account arriving during API creation',
      () async {
    final newer = credential('newer').toJson();
    onCreate = (value) {
      if (value.accessToken == 'imported') {
        unawaited(boxes['settings']!.put(constants.tokenSettingsKey, newer));
      }
    };
    await AppDatabaseBackup(services: services).restoreBackup(incoming());
    expect(boxes['settings']!.get(constants.tokenSettingsKey), newer);
    expect(app.accessToken, 'newer');
    expect(app.activeWebexApi.value?.token?.accessToken, 'newer');
    expect(app.databaseRestoreInProgress.value, isFalse);
  });

  testWidgets(
      'root removes old UI and resumes fresh API rather than old stream snapshot',
      (tester) async {
    var disposed = false;
    final old = clients.single;
    old.stopGate = Completer<void>();
    await tester.pumpWidget(root.AppSessionRoot(
      initialWebexApis: old,
      services: services,
      authenticatedBuilder: (context, api) =>
          _AccountView(api.token!.accessToken, () => disposed = true),
      signedOutBuilder: (_) =>
          const Text('Sign in', textDirection: TextDirection.ltr),
    ));
    expect(find.text('original'), findsOneWidget);
    late Future<void> restoring;
    await tester.runAsync(() async {
      restoring =
          AppDatabaseBackup(services: services).restoreBackup(incoming());
    });
    await tester.pump();
    await tester.runAsync(() => old.stopped.future);
    expect(disposed, isTrue);
    expect(find.text('original'), findsNothing);
    expect(find.text('Sign in'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.runAsync(() async {
      old.stopGate!.complete();
      await restoring;
    });
    await tester.pumpAndSettle();
    expect(find.text('imported'), findsOneWidget);
    expect(find.text('original'), findsNothing);
    expect(find.text('Sign in'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('backup without credentials resumes the sign-in view',
      (tester) async {
    await tester.pumpWidget(root.AppSessionRoot(
      initialWebexApis: clients.single,
      services: services,
      authenticatedBuilder: (context, api) =>
          Text(api.token!.accessToken, textDirection: TextDirection.ltr),
      signedOutBuilder: (_) =>
          const Text('Sign in', textDirection: TextDirection.ltr),
    ));
    late Future<void> restoring;
    await tester.runAsync(() async {
      restoring = AppDatabaseBackup(services: services)
          .restoreBackup(incoming(withToken: false));
    });
    await tester.pump();
    await tester.runAsync(() => restoring);
    await tester.pumpAndSettle();
    expect(find.text('Sign in'), findsOneWidget);
    expect(app.activeWebexApi.value, isNull);
    expect(app.accessToken, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('ordinary queued logout and login still tear down each account',
      () async {
    final old = clients.single;
    old.stopGate = Completer<void>();
    final latestCreated = Completer<void>();
    onCreate = (value) {
      if (value.accessToken == 'latest') latestCreated.complete();
    };
    final subscription =
        app.watchStoredTokenChanges(services: services).listen((_) {});
    addTearDown(subscription.cancel);
    await boxes['settings']!.delete(constants.tokenSettingsKey);
    await old.stopped.future;
    expect(old.stopped.isCompleted, isTrue);
    await boxes['settings']!
        .put(constants.tokenSettingsKey, credential('middle').toJson());
    await boxes['settings']!.delete(constants.tokenSettingsKey);
    await boxes['settings']!
        .put(constants.tokenSettingsKey, credential('latest').toJson());
    old.stopGate!.complete();
    await latestCreated.future;
    await clients[1].stopped.future;
    expect(app.accessToken, 'latest');
    expect(clients, hasLength(3));
    expect(clients[1].stopped.isCompleted, isTrue);
    expect(app.accessToken, 'latest');
  });
}
