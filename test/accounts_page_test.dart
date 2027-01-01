import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/screens/accounts_page/accounts_page.dart';
import 'package:webexlite/screens/login_page/account_oauth_scope.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';

import 'redesign_login_test.dart' show MemoryLoginGateway;

class _Account extends Fake implements AccountRecord {
  _Account(this.uid, this.displayName, this.userEmail,
      [this.authState = AccountAuthState.signedIn,
      this.requiresAppLoginSecret = false]);
  @override
  final String uid;
  @override
  final String displayName;
  @override
  final String userEmail;
  @override
  final AccountAuthState authState;
  @override
  final bool requiresAppLoginSecret;
}

class _RecoveryGateway extends MemoryLoginGateway implements AppLoginGateway {
  @override
  final bool canAppLogin = true;
  @override
  bool needsAppLoginSecret = true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Coordinator extends ChangeNotifier implements AccountCoordinator {
  final entries = <AccountRecord>[
    _Account('a', 'Alice', 'alice@example.invalid'),
    _Account('b', 'Bob', 'bob@example.invalid'),
    _Account(
        'c', 'Carol', 'carol@example.invalid', AccountAuthState.signInRequired),
  ];
  String? selected = 'a';
  final switches = <String>[];
  final signouts = <String>[];
  bool failSwitch = false;
  bool disconnected = false;
  bool imported = false;
  @override
  AccountContext? get currentContext =>
      disconnected || selected == null ? null : _SelectedContext(selected!);
  @override
  List<AccountRecord> get accounts => entries;
  @override
  String? get activeUid => selected;
  @override
  bool get busy => false;
  @override
  bool get pendingCredentialRecovery => imported;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #switchTo) {
      switches.add(invocation.positionalArguments.single as String);
      if (failSwitch) return Future<void>.error(StateError('private details'));
      selected = switches.last;
      notifyListeners();
      return Future<void>.value();
    }
    if (invocation.memberName == #signOut) {
      signouts.add(invocation.positionalArguments.single as String);
      return Future<void>.value();
    }
    return super.noSuchMethod(invocation);
  }
}

class _SelectedContext extends Fake implements AccountContext {
  _SelectedContext(this.uid);
  @override
  final String uid;
}

void main() {
  setUp(() {});
  tearDown(() {});

  testWidgets('startup chooser Back replaces its route with Settings',
      (tester) async {
    final coordinator = _Coordinator();
    addTearDown(coordinator.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountsPage(coordinator: coordinator, chooser: true)));
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(find.byType(AccountsPage, skipOffstage: false), findsNothing);
    expect(
        Navigator.of(tester.element(find.text('Settings'))).canPop(), isFalse);
  });

  testWidgets('Accounts only shows App Login for an account that used it',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final accounts = _Coordinator();
    final gateway = _RecoveryGateway();
    final login = LoginController(gateway: gateway);
    addTearDown(accounts.dispose);
    addTearDown(login.dispose);
    Widget buildAccounts() => MaterialApp(
        home: AccountOAuthScope(
            controller: login,
            child: AccountsPage(coordinator: accounts, chooser: true)));
    await tester.pumpWidget(buildAccounts());
    expect(find.text('App Login'), findsNothing);
    accounts.entries.add(_Account('app-login', 'Fixture account',
        'app-login@example.invalid', AccountAuthState.signedIn, true));
    final scrollable = find.byType(Scrollable).first;
    await tester.pumpWidget(buildAccounts());
    await tester.scrollUntilVisible(find.text('App Login'), 100,
        scrollable: scrollable);
    final recoveryRow = find.ancestor(
        of: find.text('Fixture account'), matching: find.byType(ListTile));
    expect(find.descendant(of: recoveryRow, matching: find.text('App Login')),
        findsOneWidget);
    expect(find.text('App Login'), findsOneWidget);
    expect(find.text('Add account'), findsOneWidget);
    gateway.needsAppLoginSecret = false;
    await tester.pumpWidget(buildAccounts());
    expect(find.text('App Login'), findsNothing);
  });

  testWidgets(
      'saved imported account is selectable without a verification step',
      (tester) async {
    final coordinator = _Coordinator()..entries.clear();
    coordinator.entries.add(_Account('12345678-imported', 'Claimed Alice',
        'claimed@example.invalid', AccountAuthState.verificationRequired));
    addTearDown(coordinator.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountsPage(coordinator: coordinator, chooser: true)));
    expect(find.text('Claimed Alice'), findsOneWidget);
    expect(find.text('claimed@example.invalid'), findsOneWidget);
    expect(find.text('Verify account'), findsNothing);
    await tester.tap(find.text('Claimed Alice'));
    await tester.pumpAndSettle();
    expect(coordinator.switches, ['12345678-imported']);
  });
  testWidgets(
      'persisted selected account without a live context can retry selection',
      (tester) async {
    final coordinator = _Coordinator()..disconnected = true;
    addTearDown(coordinator.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountsPage(coordinator: coordinator, chooser: true)));
    expect(find.text('Selected'), findsNothing);
    await tester.tap(find.text('Alice'));
    await tester.pumpAndSettle();
    expect(coordinator.switches, ['a']);
  });
  testWidgets('accounts show identity and switch only the chosen UID',
      (tester) async {
    final coordinator = _Coordinator();
    addTearDown(coordinator.dispose);
    await tester
        .pumpWidget(MaterialApp(home: AccountsPage(coordinator: coordinator)));
    expect(find.text('alice@example.invalid'), findsOneWidget);
    expect(find.text('Selected'), findsOneWidget);
    await tester.tap(find.text('Bob'));
    await tester.pumpAndSettle();
    expect(coordinator.switches, ['b']);
    expect(coordinator.signouts, isEmpty);
  });

  testWidgets('add and reauthenticate persist distinct owned OAuth intent',
      (tester) async {
    final coordinator = _Coordinator();
    final gateway = MemoryLoginGateway();
    final controller = LoginController(gateway: gateway);
    addTearDown(coordinator.dispose);
    addTearDown(controller.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountOAuthScope(
            controller: controller,
            child: AccountsPage(coordinator: coordinator))));
    await tester.tap(find.text('Add account'));
    await tester.pump();
    expect(gateway.launches, 1);
    expect(gateway.pending!.purpose, 'addAccount');
    expect(gateway.pending!.previousUid, 'a');
    expect(gateway.pending!.attemptId, isNotEmpty);
    await tester.tap(find.text('Cancel sign-in'));
    await tester.pump();
    expect(coordinator.selected, 'a');
    expect(coordinator.signouts, isEmpty);
    await tester.tap(find.text('Carol'));
    await tester.pump();
    expect(gateway.launches, 2);
    expect(gateway.pending!.purpose, 'reauthenticate');
    expect(gateway.pending!.targetUid, 'c');
    expect(coordinator.switches, isEmpty);
    await controller.cancel();
  });

  testWidgets('sign out action names and affects only the chosen account',
      (tester) async {
    final coordinator = _Coordinator();
    addTearDown(coordinator.dispose);
    await tester
        .pumpWidget(MaterialApp(home: AccountsPage(coordinator: coordinator)));
    await tester.tap(find.byTooltip('Account actions for Bob'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sign out this account'));
    await tester.pumpAndSettle();
    expect(coordinator.signouts, ['b']);
    expect(coordinator.selected, 'a');
    expect(coordinator.switches, isEmpty);
  });

  testWidgets(
      'switch failures retain selection and show only safe recovery text',
      (tester) async {
    final coordinator = _Coordinator()..failSwitch = true;
    addTearDown(coordinator.dispose);
    await tester
        .pumpWidget(MaterialApp(home: AccountsPage(coordinator: coordinator)));
    await tester.tap(find.text('Bob'));
    await tester.pumpAndSettle();
    expect(coordinator.selected, 'a');
    expect(find.textContaining('Could not switch accounts'), findsOneWidget);
    expect(find.textContaining('private details'), findsNothing);
  });

  testWidgets('chooser remains usable at narrow width and large text',
      (tester) async {
    tester.view.physicalSize = const Size(320, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final coordinator = _Coordinator()..selected = null;
    addTearDown(coordinator.dispose);
    await tester.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!),
        home: AccountsPage(coordinator: coordinator, chooser: true)));
    expect(find.text('Choose an account'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
