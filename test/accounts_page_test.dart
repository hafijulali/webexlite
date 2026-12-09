import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/screens/accounts_page/accounts_page.dart';
import 'package:webexlite/screens/login_page/account_oauth_scope.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/init.dart' as app;

import 'redesign_login_test.dart' show MemoryLoginGateway;

class _Account extends Fake implements AccountRecord {
  _Account(this.uid, this.displayName, this.userEmail,
      [this.authState = AccountAuthState.signedIn]);
  @override
  final String uid;
  @override
  final String displayName;
  @override
  final String userEmail;
  @override
  final AccountAuthState authState;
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
  bool get legacyMode => imported;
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
  setUp(() {
    app.legacyAccountProfile.value = null;
    app.legacyProfileLoading.value = false;
  });
  tearDown(() {
    app.legacyAccountProfile.value = null;
    app.legacyProfileLoading.value = false;
  });

  testWidgets('working imported session is not shown as no saved accounts',
      (tester) async {
    final coordinator = _Coordinator()
      ..imported = true
      ..selected = null
      ..entries.clear();
    addTearDown(coordinator.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountsPage(coordinator: coordinator, chooser: true)));
    expect(find.text('Imported account'), findsOneWidget);
    expect(find.text('No saved accounts. Add an account to get started.'),
        findsNothing);
    expect(find.textContaining('Sign in with Webex to connect an account.'),
        findsNothing);
    expect(find.byTooltip('Refresh account details'), findsOneWidget);
  });

  testWidgets('imported profile refresh updates details without sign-in',
      (tester) async {
    final coordinator = _Coordinator()
      ..imported = true
      ..selected = null
      ..entries.clear();
    addTearDown(coordinator.dispose);
    final response = Completer<void>();
    var requests = 0;
    await tester.pumpWidget(MaterialApp(
        home: AccountsPage(
            coordinator: coordinator,
            refreshImportedProfile: () async {
              requests++;
              app.legacyProfileLoading.value = true;
              try {
                await response.future;
                app.legacyAccountProfile.value = {
                  'id': 'synthetic-person',
                  'displayName': 'Synthetic User',
                  'emails': ['synthetic@example.invalid'],
                };
              } finally {
                app.legacyProfileLoading.value = false;
              }
            })));
    await tester.tap(find.byTooltip('Refresh account details'));
    await tester.pump();
    expect(find.text('Loading account details…'), findsOneWidget);
    expect(
        tester
            .widget<IconButton>(
                find.byKey(const ValueKey('refresh-imported-profile')))
            .onPressed,
        isNull);
    expect(requests, 1);
    response.complete();
    await tester.pumpAndSettle();
    expect(find.text('Synthetic User'), findsOneWidget);
    expect(find.textContaining('synthetic@example.invalid'), findsOneWidget);
    expect(find.textContaining('Connected imported account'), findsOneWidget);
    expect(coordinator.switches, isEmpty);
    expect(coordinator.accounts, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('imported profile failure preserves the card and offers retry',
      (tester) async {
    final coordinator = _Coordinator()
      ..imported = true
      ..selected = null
      ..entries.clear();
    addTearDown(coordinator.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountsPage(
            coordinator: coordinator,
            refreshImportedProfile: () async {
              throw StateError('private credential detail');
            })));
    await tester.tap(find.byTooltip('Refresh account details'));
    await tester.pumpAndSettle();
    expect(find.text('Imported account'), findsOneWidget);
    expect(
        find.text(
            'Could not load account details. Your imported chats remain available.'),
        findsOneWidget);
    expect(find.textContaining('private credential'), findsNothing);
    expect(
        tester
            .widget<IconButton>(
                find.byKey(const ValueKey('refresh-imported-profile')))
            .onPressed,
        isNotNull);
    expect(coordinator.switches, isEmpty);
  });

  testWidgets('legacy profile cannot appear in the canonical account list',
      (tester) async {
    app.legacyAccountProfile.value = {
      'id': 'old-synthetic-person',
      'displayName': 'Retired imported profile',
    };
    final coordinator = _Coordinator();
    addTearDown(coordinator.dispose);
    await tester
        .pumpWidget(MaterialApp(home: AccountsPage(coordinator: coordinator)));
    expect(
        find.byKey(const ValueKey('imported-account-profile')), findsNothing);
    expect(find.text('Retired imported profile'), findsNothing);
    expect(find.text('Alice'), findsOneWidget);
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
