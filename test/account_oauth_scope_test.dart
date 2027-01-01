import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/login_page/account_oauth_scope.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';

import 'redesign_login_test.dart' show MemoryLoginGateway;

class _Api extends Fake implements WebexApis {}

class _RetainedAccount extends StatefulWidget {
  const _RetainedAccount({required this.onDispose});
  final VoidCallback onDispose;
  @override
  State<_RetainedAccount> createState() => _RetainedAccountState();
}

class _RetainedAccountState extends State<_RetainedAccount> {
  int actions = 0;
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
      body: Center(
          child: TextButton(
              onPressed: () => setState(() => actions++),
              child: Text('Old account action $actions'))));
}

void main() {
  tearDown(() {
    app.activeWebexApi.value = null;
  });

  testWidgets('malformed live callback is contained without replacing account',
      (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.app_links/messages'),
        (_) async => null);
    late MockStreamHandlerEventSink events;
    messenger.setMockStreamHandler(
        const EventChannel('com.llfbandit.app_links/events'),
        MockStreamHandler.inline(onListen: (_, sink) {
          events = sink;
        }));
    final activeApi = _Api();
    app.activeWebexApi.value = activeApi;
    late LoginController controller;
    await tester.pumpWidget(MaterialApp(
        home: AccountOAuthScope(child: Builder(builder: (context) {
      controller = AccountOAuthScope.maybeControllerOf(context)!;
      return const Scaffold(body: Text('Selected account retained'));
    }))));
    await tester.pump();
    events.success('webexlite://callback?code=%FF&state=synthetic');
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(controller.phase, LoginPhase.error);
    expect(app.activeWebexApi.value, same(activeApi));
    expect(find.text('Selected account retained'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('root cancellation revokes a persisted attempt after reload',
      (tester) async {
    final gateway = MemoryLoginGateway();
    final beforeReload = LoginController(gateway: gateway);
    await beforeReload.begin();
    beforeReload.dispose();
    final resumed = LoginController(gateway: gateway);
    addTearDown(resumed.dispose);
    await tester.pumpWidget(MaterialApp(
        home: AccountOAuthScope(
            controller: resumed,
            child: const Scaffold(body: Text('Old account stays selected')))));
    await app.cancelPendingAccountOAuth!();
    expect(gateway.pending, isNull);
    expect(gateway.saves, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('cancel while exchanging keeps old content and rejects late save',
      (tester) async {
    final gateway = MemoryLoginGateway()..exchangeBarrier = Completer<Token>();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    app.activeWebexApi.value = _Api();
    var disposals = 0;
    await tester.pumpWidget(MaterialApp(
        home: AccountOAuthScope(
            controller: controller,
            child: _RetainedAccount(onDispose: () => disposals++))));
    await tester.tap(find.text('Old account action 0'));
    await tester.pump();
    await controller.begin();
    final pending = gateway.pending!;
    final exchange = controller.handleCallback(Uri.parse(
        'webexlite://callback?code=single-use&state=${pending.state}'));
    await tester.pump();
    expect(find.text('Old account action 1'), findsOneWidget);
    expect(find.text('Verifying account…'), findsOneWidget);
    await tester.tap(find.text('Old account action 1'));
    await tester.pump();
    expect(find.text('Old account action 2'), findsOneWidget);
    expect(disposals, 0);
    await tester.tap(find.text('Cancel sign-in'));
    await tester.pump();
    expect(controller.phase, LoginPhase.idle);
    gateway.exchangeBarrier!.complete(Token(
        accessToken: 'synthetic',
        refreshToken: '',
        expiresIn: DateTime.utc(2030)));
    await exchange;
    await tester.pump();
    expect(gateway.saves, 0);
    expect(find.text('Old account action 2'), findsOneWidget);
    expect(disposals, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    expect(disposals, 1);
  });
}
