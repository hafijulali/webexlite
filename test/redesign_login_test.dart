import 'package:webexlite/core/constants/oauth.dart';
import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';
import 'package:webexlite/screens/login_page/login_page.dart';
import 'package:webexlite/screens/login_page/callback_uri.dart';

class MemoryLoginGateway implements LoginGateway {
  PendingLogin? pending;
  int launches = 0;
  int exchanges = 0;
  int saves = 0;
  String? launchedState;
  String? exchangedVerifier;
  String? exchangedRedirectUri;
  Completer<void>? launchBarrier;
  Completer<void>? storeBarrier;
  Completer<Token>? exchangeBarrier;
  Object? exchangeError;

  @override
  String get redirectUri => 'webexlite://callback';
  @override
  bool get isBrowser => false;
  @override
  Future<PendingLogin?> readPending() async => pending;
  @override
  Future<void> storePending(PendingLogin value) async {
    await storeBarrier?.future;
    pending = value;
  }

  @override
  Future<void> clearPending() async => pending = null;
  @override
  Future<void> launch(PendingLogin value) async {
    launches++;
    launchedState = value.state;
    await launchBarrier?.future;
  }

  @override
  Future<Token> exchange(String code, PendingLogin value) async {
    exchanges++;
    exchangedVerifier = value.verifier;
    exchangedRedirectUri = value.redirectUri;
    if (exchangeError != null) throw exchangeError!;
    if (exchangeBarrier != null) return await exchangeBarrier!.future;
    return Token(
        accessToken: 'test', refreshToken: 'test', expiresIn: DateTime(2030));
  }

  @override
  Future<void> saveToken(Token value) async => saves++;
}

class BrowserLoginGateway extends MemoryLoginGateway {
  BrowserLoginGateway(this.callbackUri);
  final String callbackUri;

  @override
  String get redirectUri => callbackUri;
  @override
  bool get isBrowser => true;
}

Future<void> callback(LoginController controller, MemoryLoginGateway gateway,
        {String? state}) =>
    controller.handleCallback(Uri(
      scheme: 'webexlite',
      host: 'callback',
      queryParameters: {
        'code': 'single-use',
        'state': state ?? gateway.launchedState!
      },
    ));

void main() {
  test('macOS Debug and Release reject each other’s OAuth callback', () async {
    final debug =
        OAuthConstants.nativeRedirectUri(TargetPlatform.macOS, debug: true);
    final release =
        OAuthConstants.nativeRedirectUri(TargetPlatform.macOS, debug: false);
    expect(debug, 'webexlitedebug://callback');
    expect(release, 'webexlite://callback');

    for (final (own, other) in [(debug, release), (release, debug)]) {
      final gateway = BrowserLoginGateway(own);
      final controller = LoginController(gateway: gateway);
      addTearDown(controller.dispose);
      await controller.begin();
      final parameters = {'code': 'test-code', 'state': gateway.launchedState!};
      await controller.handleCallback(
          Uri.parse(other).replace(queryParameters: parameters));
      expect(gateway.exchanges, 0);
      await controller
          .handleCallback(Uri.parse(own).replace(queryParameters: parameters));
      expect(gateway.exchanges, 1);
      expect(gateway.exchangedRedirectUri, own);
      expect(gateway.saves, 1);
    }
  });

  testWidgets('seven icon taps obey the debug-only database backup flag',
      (tester) async {
    final controller = LoginController(gateway: MemoryLoginGateway());
    addTearDown(controller.dispose);
    await tester
        .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));
    final logo = find.byIcon(Icons.forum_rounded).first;
    for (var i = 0; i < 6; i++) {
      await tester.tap(logo);
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(find.text('Database backup'), findsNothing);
    await tester.tap(logo);
    await tester.pumpAndSettle();
    const enabled = kDebugMode &&
        bool.fromEnvironment('WEBEXLITE_DEVELOPER_BACKUP', defaultValue: true);
    if (!enabled) {
      expect(find.text('Database backup'), findsNothing);
      final gesture = tester.widget<GestureDetector>(find
          .ancestor(of: logo, matching: find.byType(GestureDetector))
          .first);
      expect(gesture.onTap, isNull);
      expect(find.text('Export ZIP'), findsNothing);
      expect(find.text('Import ZIP'), findsNothing);
      return;
    }
    expect(find.text('Database backup'), findsOneWidget);
    expect(find.text('Export ZIP'), findsOneWidget);
    expect(find.text('Import ZIP'), findsOneWidget);
    expect(find.text('Developer options'), findsNothing);
    expect(find.text('Import session'), findsNothing);
  });

  testWidgets('slow icon taps reset the seven-tap sequence', (tester) async {
    final controller = LoginController(gateway: MemoryLoginGateway());
    addTearDown(controller.dispose);
    await tester
        .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));
    final logo = find.byIcon(Icons.forum_rounded).first;
    for (var i = 0; i < 6; i++) {
      await tester.tap(logo);
      await tester.pump(const Duration(milliseconds: 80));
    }
    await tester.pump(const Duration(seconds: 4));
    await tester.tap(logo);
    await tester.pumpAndSettle();
    expect(find.text('Database backup'), findsNothing);
  });

  testWidgets('brand text never reveals legacy session-transfer controls',
      (tester) async {
    final controller = LoginController(gateway: MemoryLoginGateway());
    addTearDown(controller.dispose);
    await tester
        .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));
    expect(find.text('Import session'), findsNothing);
    expect(find.text('Developer options'), findsNothing);
    for (var i = 0; i < 6; i++) {
      await tester.tap(find.text('WebexLite'));
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(find.text('Developer options'), findsNothing);
    await tester.tap(find.text('WebexLite'));
    await tester.pumpAndSettle();
    expect(find.text('Developer options'), findsNothing);
    expect(find.text('Import session'), findsNothing);
    expect(find.text('Export session'), findsNothing);
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('backup shortcut is unavailable during an active OAuth attempt',
      (tester) async {
    final controller = LoginController(gateway: MemoryLoginGateway());
    addTearDown(controller.dispose);
    await tester
        .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));
    await controller.begin();
    // Signing in deliberately keeps an indeterminate progress indicator alive.
    await tester.pump();
    expect(controller.phase, LoginPhase.signingIn);
    for (var i = 0; i < 7; i++) {
      await tester.tap(find.byIcon(Icons.forum_rounded).first);
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(find.text('Database backup'), findsNothing);
  });

  test('disposing during persistence never opens authorization', () async {
    final gateway = MemoryLoginGateway()..storeBarrier = Completer<void>();
    final controller = LoginController(gateway: gateway);
    final started = controller.begin();
    controller.dispose();
    gateway.storeBarrier!.complete();
    await started;
    expect(gateway.launches, 0);
    expect(gateway.pending, isNull);
  });

  test('disposing during exchange never saves obsolete credentials', () async {
    final gateway = MemoryLoginGateway()..exchangeBarrier = Completer<Token>();
    final controller = LoginController(gateway: gateway);
    await controller.begin();
    final exchanging = callback(controller, gateway);
    await Future<void>.delayed(Duration.zero);
    expect(gateway.exchanges, 1);
    controller.dispose();
    gateway.exchangeBarrier!.complete(Token(
        accessToken: 'obsolete', refreshToken: '', expiresIn: DateTime(2030)));
    await exchanging;
    expect(gateway.saves, 0);
  });

  test('callback cleanup preserves unrelated repeated query and fragment', () {
    final clean = clearOAuthParameters(Uri.parse(
        'https://app.test/login?code=private&state=random&error_description=private&filter=a&filter=b#room-1'));
    expect(clean.queryParametersAll, {
      'filter': ['a', 'b']
    });
    expect(clean.fragment, 'room-1');
    expect(
        clearOAuthParameters(Uri.parse('https://app.test/?code=private'))
            .hasQuery,
        isFalse);
  });

  test('a reloaded controller can finish only the persisted attempt', () async {
    final gateway = MemoryLoginGateway();
    await LoginController(gateway: gateway).begin();
    var cleaned = 0;
    final returned =
        LoginController(gateway: gateway, onCallbackConsumed: () => cleaned++);
    await callback(returned, gateway, state: 'not-this-attempt');
    expect(cleaned, 0);
    expect(gateway.pending, isNotNull);
    await callback(returned, gateway);
    expect(cleaned, 1);
    expect(returned.phase, LoginPhase.success);
  });

  test('persists a random bound attempt and prevents duplicate starts',
      () async {
    final gateway = MemoryLoginGateway()..launchBarrier = Completer<void>();
    final controller = LoginController(gateway: gateway);
    final first = controller.begin();
    await controller.begin();
    expect(controller.phase, LoginPhase.signingIn);
    gateway.launchBarrier!.complete();
    await first;
    expect(gateway.launches, 1);
    expect(gateway.pending!.state, isNot('set_state_here'));
    expect(gateway.pending!.state.length, greaterThanOrEqualTo(32));
    expect(gateway.pending!.verifier, isNotEmpty);
    final oldState = gateway.pending!.state;
    await controller.cancel();
    await controller.begin();
    expect(gateway.pending!.state, isNot(oldState));
  });

  test('rejects unmatched callback without a token request', () async {
    final gateway = MemoryLoginGateway();
    final controller = LoginController(gateway: gateway);
    await controller.begin();
    await callback(controller, gateway, state: 'wrong');
    expect(gateway.exchanges, 0);
    expect(controller.phase, LoginPhase.error);
    expect(controller.message, contains('fresh'));
  });

  test('canonical Pages callback keeps the registered token redirect',
      () async {
    const redirect = 'https://hafijulali.gitlab.io/webexlite/';
    final gateway = BrowserLoginGateway(redirect);
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final verifier = gateway.pending!.verifier;
    await controller.handleCallback(Uri.parse(redirect).replace(
      queryParameters: {'code': 'single-use', 'state': gateway.launchedState!},
    ));
    expect(controller.phase, LoginPhase.success);
    expect(gateway.exchanges, 1);
    expect(gateway.exchangedRedirectUri, redirect);
    expect(gateway.exchangedVerifier, verifier);
    expect(gateway.pending, isNull);
  });

  for (final entry in {
    'missing trailing slash': 'https://hafijulali.gitlab.io/webexlite',
    'double trailing slash': 'https://hafijulali.gitlab.io/webexlite//',
    'different path': 'https://hafijulali.gitlab.io/other/',
    'path suffix': 'https://hafijulali.gitlab.io/webexlite/other/',
    'different scheme': 'http://hafijulali.gitlab.io/webexlite/',
    'different host': 'https://other.gitlab.io/webexlite/',
    'different port': 'https://hafijulali.gitlab.io:8443/webexlite/',
  }.entries) {
    test('rejects browser callback with ${entry.key} before token exchange',
        () async {
      final gateway =
          BrowserLoginGateway('https://hafijulali.gitlab.io/webexlite/');
      final controller = LoginController(gateway: gateway);
      addTearDown(controller.dispose);
      await controller.begin();
      final pending = gateway.pending;
      await controller.handleCallback(Uri.parse(entry.value).replace(
        queryParameters: {
          'code': 'single-use',
          'state': gateway.launchedState!
        },
      ));
      expect(controller.phase, LoginPhase.error);
      expect(gateway.exchanges, 0);
      expect(gateway.saves, 0);
      expect(gateway.pending, same(pending));
    });
  }

  test('canonical browser callback still requires matching state', () async {
    const redirect = 'https://hafijulali.gitlab.io/webexlite/';
    final gateway = BrowserLoginGateway(redirect);
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    await controller.handleCallback(Uri.parse(redirect).replace(
      queryParameters: {'code': 'single-use', 'state': 'wrong'},
    ));
    expect(controller.phase, LoginPhase.error);
    expect(gateway.exchanges, 0);
    expect(gateway.saves, 0);
    expect(gateway.pending, isNotNull);
  });

  test('canonical browser callback cannot be replayed after consumption',
      () async {
    const redirect = 'https://hafijulali.gitlab.io/webexlite/';
    final gateway = BrowserLoginGateway(redirect);
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final returned = Uri.parse(redirect).replace(
      queryParameters: {'code': 'single-use', 'state': gateway.launchedState!},
    );
    await controller.handleCallback(returned);
    expect(controller.phase, LoginPhase.success);
    final reloaded = LoginController(gateway: gateway);
    addTearDown(reloaded.dispose);
    await reloaded.handleCallback(returned);
    expect(reloaded.phase, LoginPhase.error);
    expect(gateway.exchanges, 1);
    expect(gateway.saves, 1);
  });

  for (final offset in [
    const Duration(minutes: -1),
    const Duration(minutes: 15, microseconds: 1),
  ]) {
    test('canonical browser callback rejects attempt age $offset', () async {
      var now = DateTime.utc(2026, 12, 2);
      const redirect = 'https://hafijulali.gitlab.io/webexlite/';
      final gateway = BrowserLoginGateway(redirect);
      final controller = LoginController(gateway: gateway, now: () => now);
      addTearDown(controller.dispose);
      await controller.begin();
      now = now.add(offset);
      await controller.handleCallback(Uri.parse(redirect).replace(
        queryParameters: {
          'code': 'single-use',
          'state': gateway.launchedState!
        },
      ));
      expect(controller.phase, LoginPhase.error);
      expect(gateway.exchanges, 0);
      expect(gateway.saves, 0);
    });
  }

  test('consumes callback before exchanging and never retries the same code',
      () async {
    final gateway = MemoryLoginGateway()..exchangeBarrier = Completer<Token>();
    final controller = LoginController(gateway: gateway);
    await controller.begin();
    final first = callback(controller, gateway);
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase, LoginPhase.exchanging);
    expect(gateway.pending, isNull);
    await callback(controller, gateway);
    expect(gateway.exchanges, 1);
    gateway.exchangeBarrier!
        .completeError(StateError('invalid_grant secret URL'));
    await first;
    expect(controller.phase, LoginPhase.error);
    expect(controller.message, isNot(contains('secret URL')));
    expect(controller.message, contains('only once'));
    await callback(controller, gateway);
    expect(gateway.exchanges, 1);
    expect(gateway.saves, 0);
  });

  test('valid callback saves token and completes', () async {
    final gateway = MemoryLoginGateway();
    final controller = LoginController(gateway: gateway);
    await controller.begin();
    final verifier = gateway.pending!.verifier;
    await callback(controller, gateway);
    expect(gateway.exchangedVerifier, verifier);
    expect(gateway.saves, 1);
    expect(controller.phase, LoginPhase.success);
  });

  test('rejects expired attempts and provider cancellation safely', () async {
    var now = DateTime(2026, 11, 28);
    final gateway = MemoryLoginGateway();
    final controller = LoginController(gateway: gateway, now: () => now);
    await controller.begin();
    now = now.add(const Duration(hours: 1));
    await callback(controller, gateway);
    expect(gateway.exchanges, 0);
    expect(controller.phase, LoginPhase.error);
    await controller.begin();
    await controller.handleCallback(Uri.parse(
        'webexlite://callback?error=access_denied&state=${gateway.launchedState}'));
    expect(controller.message, contains('cancelled'));
    expect(gateway.pending, isNull);
  });

  testWidgets('one primary CTA shows pending and safe recovery states',
      (tester) async {
    final gateway = MemoryLoginGateway();
    final controller = LoginController(gateway: gateway);
    await tester
        .pumpWidget(MaterialApp(home: LoginPage(controller: controller)));
    expect(find.text('Continue with Webex'), findsOneWidget);
    expect(
        find.text(
            'You’ll continue to Webex to sign in. No copying or pasting codes.'),
        findsNothing);
    expect(find.text('SKIP'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Continue with Webex'));
    await tester.pump();
    expect(find.text('Waiting for Webex…'), findsOneWidget);
    await tester.tap(find.text('Cancel sign-in'));
    await tester.pumpAndSettle();
    expect(controller.phase, LoginPhase.idle);
    await controller
        .handleCallback(Uri.parse('webexlite://callback?code=old&state=old'));
    await tester.pump();
    expect(find.text('Start a fresh sign-in'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('narrow dark large-text layout scrolls without overflow',
      (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(
          colorScheme: ColorScheme.fromSeed(
              seedColor: Colors.teal, brightness: Brightness.dark)),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: const TextScaler.linear(2)),
        child: child!,
      ),
      home:
          LoginPage(controller: LoginController(gateway: MemoryLoginGateway())),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Continue with Webex'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
