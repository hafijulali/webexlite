import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/main.dart' as root;
import 'package:webexlite/custom/widgets/staged_session_transfer.dart';
import 'package:webexlite/screens/accounts_page/accounts_page.dart';
import 'package:webexlite/screens/login_page/account_oauth_scope.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/screens/login_page/login_page.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';

import 'redesign_login_test.dart' show MemoryLoginGateway;

class _Api extends Fake implements WebexApis {}

class _Box extends Fake implements Box<dynamic> {
  int watches = 0;
  int clears = 0;
  final entries = <dynamic, dynamic>{'preference': 'keep'};
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      entries[key] ?? defaultValue;
  @override
  bool get isOpen => true;
  @override
  Stream<BoxEvent> watch({dynamic key}) {
    watches++;
    return const Stream.empty();
  }

  @override
  Future<int> clear() async {
    clears++;
    entries.clear();
    return 0;
  }

  @override
  Future<void> delete(dynamic key) async {
    entries.remove(key);
  }
}

AccountRecord _record(String id) => AccountRecord(
    uid: id == 'a'
        ? '11111111-1111-4111-8111-111111111111'
        : '22222222-2222-4222-8222-222222222222',
    userId: id,
    displayName: id.toUpperCase(),
    userEmail: '$id@example.invalid',
    token: Token(
        accessToken: 'synthetic-$id',
        refreshToken: '',
        expiresIn: DateTime.utc(2030)),
    authState: AccountAuthState.signedIn);

class _Context extends Fake implements AccountContext {
  _Context(this.account, this.api, this.epoch);
  @override
  final AccountRecord account;
  @override
  final WebexApis api;
  @override
  final int epoch;
  @override
  final AccountBoxes storage = AccountBoxes({'preferences': _Box()});
  @override
  String get uid => account.uid;
}

class _Coordinator extends ChangeNotifier implements AccountCoordinator {
  final records = <AccountRecord>[_record('a'), _record('b')];
  AccountContext? selected;
  bool legacy = false;
  bool failSwitchAfterDetach = false;
  bool failSignOutAfterDetach = false;
  final signouts = <String>[];
  @override
  List<AccountRecord> get accounts => records;
  @override
  AccountContext? get currentContext => selected;
  @override
  String? get activeUid => selected?.uid;
  @override
  bool get pendingCredentialRecovery => legacy;
  @override
  bool get busy => false;

  @override
  void startActiveConnection(WebexApis api) {}

  void select(AccountRecord record, WebexApis api, int epoch) {
    selected = _Context(record, api, epoch);
    app.activeWebexApi.value = api;
    notifyListeners();
  }

  @override
  Future<void> signOut(String uid) async {
    signouts.add(uid);
    if (failSignOutAfterDetach) {
      await _failAfterDetach();
    }
    selected = null;
    app.activeWebexApi.value = null;
    notifyListeners();
  }

  @override
  Future<void> switchTo(String uid) async {
    if (failSwitchAfterDetach) {
      await _failAfterDetach();
    }
  }

  Future<void> _failAfterDetach() async {
    final previous = selected;
    app.databaseRestoreInProgress.value = true;
    selected = null;
    app.activeWebexApi.value = null;
    notifyListeners();
    await app.databaseRestoreUiBarrier!();
    selected = previous;
    app.activeWebexApi.value = previous?.api;
    app.databaseRestoreInProgress.value = false;
    notifyListeners();
    throw StateError('private failed account transition');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Probe extends StatefulWidget {
  const _Probe({required this.onDispose});
  final VoidCallback onDispose;
  @override
  State<_Probe> createState() => _ProbeState();
}

class _ProbeState extends State<_Probe> {
  int count = 0;
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
          body: Column(children: [
        TextButton(
            onPressed: () => setState(() => count++),
            child: Text('Counter $count')),
        TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => const SettingsPage(accountId: 'a'))),
            child: const Text('Open settings')),
      ]));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Coordinator accounts;
  late _Box settings;
  late LoginController login;
  late MemoryLoginGateway gateway;
  setUp(() {
    app.restoreControlDatabase = null;
    accounts = _Coordinator();
    settings = _Box();
    gateway = MemoryLoginGateway();
    login = LoginController(gateway: gateway);
    app.accountCoordinator = accounts;
    app.settingsDatabase = settings;
    app.favoritesDatabase = _Box();
    app.databaseRestoreInProgress.value = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dev.fluttercommunity.plus/package_info'),
            (_) async => {
                  'appName': 'WebexLite',
                  'packageName': 'webexlite',
                  'version': '1.0',
                  'buildNumber': '1',
                  'buildSignature': '',
                });
    for (final name in [
      'com.llfbandit.app_links/methods',
      'com.llfbandit.app_links/events'
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
  });
  tearDown(() {
    app.restoreControlDatabase = null;
    app.accountCoordinator = null;
    app.settingsDatabase = null;
    app.favoritesDatabase = null;
    app.activeWebexApi.value = null;
    app.databaseRestoreInProgress.value = false;
    accounts.dispose();
    login.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('dev.fluttercommunity.plus/package_info'),
            null);
    for (final name in [
      'com.llfbandit.app_links/methods',
      'com.llfbandit.app_links/events'
    ]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), null);
    }
  });

  Widget mount({VoidCallback? disposed}) => root.AppSessionRoot(
      initialWebexApis: accounts.currentContext?.api,
      oauthController: login,
      authenticatedBuilder: (context, api) {
        final probe = _Probe(onDispose: disposed ?? () {});
        // The historical injected-builder contract supplied the entire app.
        // Canonical mode supplies a Navigator and API provider itself.
        return Navigator.maybeOf(context) == null
            ? MaterialApp(home: probe)
            : probe;
      });

  testWidgets(
      'interrupted import opens only recovery UI until durable marker clears',
      (tester) async {
    accounts.select(accounts.records.first, _Api(), 1);
    final control = _Box()..entries['pending'] = true;
    app.restoreControlDatabase = control;
    await tester.pumpWidget(mount());
    expect(find.byType(_Probe), findsNothing);
    expect(find.byType(LoginPage), findsNothing);
    expect(find.byType(AccountsPage), findsNothing);
    expect(find.textContaining('An import was interrupted'), findsOneWidget);
    expect(find.text('Import ZIP'), findsOneWidget);
    expect(tester.element(find.text('Import ZIP')).read<WebexApis?>(), isNull);
    control.entries.remove('pending');
    accounts.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(_Probe), findsOneWidget);
    expect(find.textContaining('An import was interrupted'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'signed-in OAuth error banner owns an Overlay for dismissal tooltip',
      (tester) async {
    accounts.select(accounts.records.first, _Api(), 1);
    await tester.pumpWidget(mount());
    await tester.tap(find.text('Counter 0'));
    await tester.pump();
    await login.begin(purpose: 'addAccount', previousUid: accounts.activeUid);
    await login.handleCallback(Uri(
        scheme: 'webexlite',
        host: 'callback',
        queryParameters: {
          'error': 'access_denied',
          'state': gateway.launchedState!
        }));
    await tester.pump();
    expect(login.phase, LoginPhase.error);
    expect(tester.takeException(), isNull);
    expect(find.text('Counter 1'), findsOneWidget);
    final dismiss = find.byTooltip('Dismiss sign-in error');
    expect(dismiss, findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(() => mouse.removePointer());
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getCenter(dismiss));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Dismiss sign-in error'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(dismiss);
    await tester.pumpAndSettle();
    expect(find.byTooltip('Dismiss sign-in error'), findsNothing);
    expect(find.text('Counter 1'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'canonical root owns one stable themed OAuth scope without legacy token watcher',
      (tester) async {
    accounts.select(accounts.records.first, _Api(), 1);
    await tester.pumpWidget(mount());
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(find.byType(AccountOAuthScope), findsOneWidget);
    expect(settings.watches, 0);
    final content = tester.element(find.byType(_Probe));
    expect(content.read<WebexApis>(), same(accounts.currentContext!.api));
    expect(content.read<WebexApis?>(), same(accounts.currentContext!.api));
    final scope = tester.element(find.byType(AccountOAuthScope));
    final material = tester.element(find.byType(MaterialApp));
    accounts.select(accounts.records.last, _Api(), 2);
    await tester.pumpAndSettle();
    expect(identical(tester.element(find.byType(AccountOAuthScope)), scope),
        isTrue);
    expect(
        identical(tester.element(find.byType(MaterialApp)), material), isTrue);
    expect(
        AccountOAuthScope.maybeControllerOf(
            tester.element(find.byType(_Probe))),
        same(login));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'transition barrier disposes complete old Navigator and Settings before returning',
      (tester) async {
    accounts.select(accounts.records.first, _Api(), 1);
    var disposals = 0;
    await tester.pumpWidget(mount(disposed: () => disposals++));
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
    app.databaseRestoreInProgress.value = true;
    final barrier = app.databaseRestoreUiBarrier!();
    await tester.pump();
    await barrier;
    expect(disposals, 1);
    expect(find.byType(SettingsPage), findsNothing);
    expect(find.byType(Navigator), findsNothing);
    expect(find.byType(AccountOAuthScope), findsOneWidget);
    accounts.select(accounts.records.last, _Api(), 2);
    app.databaseRestoreInProgress.value = false;
    await tester.pumpAndSettle();
    expect(find.text('Counter 0'), findsOneWidget);
    expect(find.byType(SettingsPage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('same-account token refresh keeps Navigator and local state',
      (tester) async {
    final api = _Api();
    accounts.select(accounts.records.first, api, 5);
    await tester.pumpWidget(mount());
    await tester.tap(find.text('Counter 0'));
    await tester.pump();
    final navigator = tester.element(find.byType(Navigator));
    accounts.select(accounts.records.first, api, 5);
    await tester.pump();
    expect(find.text('Counter 1'), findsOneWidget);
    expect(
        identical(tester.element(find.byType(Navigator)), navigator), isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('none selected shows chooser, empty catalog shows login',
      (tester) async {
    await tester.pumpWidget(mount());
    expect(find.byType(AccountsPage), findsOneWidget);
    expect(find.text('Choose an account'), findsOneWidget);
    expect(
        find.ancestor(
            of: find.byType(AccountsPage),
            matching: find.byType(StagedSessionTransfer)),
        findsOneWidget);
    accounts.records.clear();
    accounts.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(LoginPage), findsOneWidget);
    expect(find.byType(AccountsPage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'Settings exposes Accounts and sign-out preserves preferences and favorites',
      (tester) async {
    accounts.select(accounts.records.first, _Api(), 1);
    final uid = accounts.activeUid;
    final favorites = app.favoritesDatabase as _Box;
    await tester.pumpWidget(mount());
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    expect(find.text('Accounts'), findsOneWidget);
    await tester.ensureVisible(find.text('Accounts'));
    await tester.tap(find.text('Accounts'));
    await tester.pumpAndSettle();
    expect(find.byType(AccountsPage), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Sign out'), 400,
        scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(find.ancestor(
        of: find.text('Sign out'), matching: find.byType(ListTile)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(find.textContaining('wipe all'), findsNothing);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('Sign out')));
    await tester.pumpAndSettle();
    expect(accounts.signouts, [uid]);
    expect(settings.clears, 0);
    expect(favorites.clears, 0);
    expect(settings.entries['preference'], 'keep');
    expect(accounts.records, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('canonical Settings sign-out never wipes saved account data',
      (tester) async {
    accounts.select(accounts.records.first, _Api(), 1);
    final uid = accounts.activeUid;
    final favorites = app.favoritesDatabase as _Box;
    await tester.pumpWidget(mount());
    await tester.tap(find.text('Open settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('Sign out'), 400,
        scrollable: find.byType(Scrollable).first);
    await tester.tap(find.text('Sign out'));
    await tester.pumpAndSettle();
    expect(find.textContaining('wipe all'), findsNothing);
    await tester.tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('Sign out')));
    await tester.pumpAndSettle();
    expect(accounts.signouts, [uid]);
    expect(settings.clears, 0);
    expect(favorites.clears, 0);
    expect(settings.entries['preference'], 'keep');
    expect(accounts.records, hasLength(2));
    await tester.pumpWidget(const SizedBox());
  });

  for (final signOut in [false, true]) {
    testWidgets(
        'transition error remains visible after initiating page disposal (signout: $signOut)',
        (tester) async {
      accounts.select(accounts.records.first, _Api(), 1);
      accounts.failSwitchAfterDetach = !signOut;
      accounts.failSignOutAfterDetach = signOut;
      await tester.pumpWidget(mount());
      await tester.tap(find.text('Open settings'));
      await tester.pumpAndSettle();
      if (signOut) {
        await tester.scrollUntilVisible(find.text('Sign out'), 400,
            scrollable: find.byType(Scrollable).first);
        await tester.tap(find.text('Sign out'));
        await tester.pumpAndSettle();
        await tester.tap(find.descendant(
            of: find.byType(AlertDialog), matching: find.text('Sign out')));
      } else {
        await tester.tap(find.text('Accounts'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('B'));
      }
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsNothing);
      expect(find.byType(AccountsPage), findsNothing);
      expect(find.text('Counter 0'), findsOneWidget);
      expect(
          find.textContaining(signOut
              ? 'Could not sign out this account'
              : 'Could not switch accounts'),
          findsOneWidget);
      expect(find.textContaining('private failed'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }
}
