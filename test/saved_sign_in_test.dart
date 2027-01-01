import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/screens/login_page/login_page.dart';

import 'redesign_login_test.dart' show MemoryLoginGateway;

class _SavedCoordinator extends ChangeNotifier implements AccountCoordinator {
  bool working = false;
  int initializeCalls = 0;
  @override
  bool get pendingCredentialRecovery => true;
  @override
  bool get busy => working;
  @override
  Future<void> initialize() async {
    initializeCalls++;
  }
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  tearDown(() {
    app.accountCoordinator = null;
    app.activeWebexApi.value = null;
  });

  testWidgets('login has no manual saved-sign-in verification or retry loop',
      (tester) async {
    final accounts = _SavedCoordinator();
    final gateway = MemoryLoginGateway();
    final login = LoginController(gateway: gateway);
    addTearDown(accounts.dispose);
    addTearDown(login.dispose);
    app.accountCoordinator = accounts;
    await tester.pumpWidget(MaterialApp(home: LoginPage(controller: login)));
    await tester.pumpAndSettle();
    expect(find.text('Continue saved sign-in'), findsNothing);
    expect(find.text('Verifying saved sign-in…'), findsNothing);
    expect(accounts.initializeCalls, 0);
    expect(gateway.launches, 0);
    await tester.tap(find.text('Continue with Webex'));
    // OAuth is waiting for its callback, so its progress indicator keeps ticking.
    await tester.pump();
    await tester.pump();
    expect(gateway.launches, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('account transition still disables competing sign-in and backup',
      (tester) async {
    final accounts = _SavedCoordinator()..working = true;
    final gateway = MemoryLoginGateway();
    final login = LoginController(gateway: gateway);
    addTearDown(accounts.dispose);
    addTearDown(login.dispose);
    app.accountCoordinator = accounts;
    await tester.pumpWidget(MaterialApp(home: LoginPage(controller: login)));
    await tester.pump();
    final sso = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Continue with Webex'));
    expect(sso.onPressed, isNull);
    for (var i = 0; i < 7; i++) {
      await tester.tap(find.byIcon(Icons.forum_rounded));
    }
    await tester.pump();
    expect(find.text('Database backup'), findsNothing);
    expect(gateway.launches, 0);
    expect(accounts.initializeCalls, 0);
    await tester.pumpWidget(const SizedBox());
  });
}
