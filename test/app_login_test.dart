import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/app_login_secret.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/screens/login_page/app_login_button.dart';
import 'package:webexlite/screens/login_page/app_login_popup.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';

import 'redesign_login_test.dart' show MemoryLoginGateway;

class _Popup implements AppLoginPopup {
  final callback = Completer<Uri?>();
  late Uri authorization;
  bool closed = false;

  @override
  Future<Uri?> authorize(Uri uri) {
    authorization = uri;
    return callback.future;
  }

  @override
  void close() {
    closed = true;
    if (!callback.isCompleted) callback.complete(null);
  }
}

class _Gateway extends MemoryLoginGateway implements AppLoginGateway {
  @override
  final redirectUri = 'https://fixture.invalid/webexlite/';
  @override
  final canAppLogin = true;
  @override
  bool needsAppLoginSecret = true;
  AppLoginSecret? sessionSecret;
  PendingLogin? intent;
  String? savedTargetUid;

  @override
  Uri appLoginAuthorization(PendingLogin attempt) {
    intent = attempt;
    return Uri.https('provider.invalid', '/authorize', {
      'state': attempt.state,
      'code_challenge': attempt.challenge,
    });
  }

  @override
  Future<Token> exchangeAppLogin(
    String code,
    PendingLogin attempt,
    AppLoginSecret secret,
  ) {
    expect(secret.value, 'synthetic-fixture');
    expect(attempt.verifier, isNotEmpty);
    return exchange(code, attempt);
  }

  @override
  Future<void> saveAppLogin(
    Token token,
    AppLoginSecret secret, {
    required bool Function() canSave,
    String? targetUid,
  }) async {
    expect(canSave(), isTrue);
    sessionSecret = secret;
    savedTargetUid = targetUid;
    await saveToken(token);
  }
}

class _LoopbackHttpOverrides extends HttpOverrides {}

void main() {
  for (final result in [
    'success',
    'denied',
    'invalid',
    'wrong URI',
    'closed',
    'cancel',
  ]) {
    test('App Login $result uses only its opener attempt', () async {
      final gateway = _Gateway();
      final controller = LoginController(gateway: gateway);
      addTearDown(controller.dispose);
      final popup = _Popup();
      final secret = AppLoginSecret('synthetic-fixture');
      final attempt = controller.beginAppLogin(
        popup,
        secret,
        targetUid: 'synthetic-target-account',
      );
      expect(gateway.pending, isNull);
      expect(
        popup.authorization.queryParameters,
        isNot(contains('client_secret')),
      );
      final callback = Uri.parse(gateway.redirectUri).replace(
        path: result == 'wrong URI' ? '/other/' : null,
        queryParameters: {
          'state':
              result == 'invalid' ? 'invalid-state' : gateway.intent!.state,
          if (result == 'denied')
            'error': 'access_denied'
          else
            'code': 'test-code',
        },
      );
      if (result == 'cancel') {
        await controller.cancel();
      } else {
        popup.callback.complete(result == 'closed' ? null : callback);
      }
      await attempt;
      await controller.handleCallback(callback);
      expect(gateway.pending, isNull);
      expect(popup.closed, isTrue);
      final succeeded = result == 'success';
      expect(gateway.exchanges, succeeded ? 1 : 0);
      expect(gateway.saves, succeeded ? 1 : 0);
      expect(
        gateway.savedTargetUid,
        succeeded ? 'synthetic-target-account' : null,
      );
      expect(secret.value, succeeded ? 'synthetic-fixture' : null);
      expect(controller.completedAppLogin, succeeded);
    });
  }

  testWidgets('Dialog masks the field, gates Continue, and cancels locally', (
    tester,
  ) async {
    final gateway = _Gateway();
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: AppLoginButton(controller, enabled: true)),
      ),
    );
    await tester.tap(find.text('App Login'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    final continueButton = find.widgetWithText(FilledButton, 'Continue');
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
    await tester.enterText(find.byType(TextField), '  ');
    await tester.pump();
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
    await tester.enterText(find.byType(TextField), 'synthetic-fixture');
    await tester.pump();
    expect(tester.widget<FilledButton>(continueButton).onPressed, isNotNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(gateway.intent, isNull);
    expect(controller.phase, LoginPhase.idle);
    gateway.needsAppLoginSecret = false;
    await tester.tap(find.text('App Login'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(controller.message, contains('blocked'));
  });

  test('SDK refresh uses the session lease and stops after sign-out or reload',
      () async {
    final directory = await Directory.systemTemp.createTemp('app-login-test');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
    messenger.setMockMethodCallHandler(
      pathProvider,
      (_) async => directory.path,
    );
    addTearDown(() async {
      // The pinned SDK logger writes through unawaited initialization futures.
      await Future<void>.delayed(const Duration(milliseconds: 25));
      messenger.setMockMethodCallHandler(pathProvider, null);
      await directory.delete(recursive: true);
    });
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final forms = <Map<String, String>>[];
    server.listen((request) async {
      forms.add(Uri.splitQueryString(await utf8.decoder.bind(request).join()));
      request.response.headers.contentType = ContentType.json;
      request.response.write(
        jsonEncode({
          'access_token': 'synthetic-refreshed',
          'refresh_token': 'synthetic-next',
          'expires_in': 3600,
        }),
      );
      await request.response.close();
    });
    final token = Token(
      accessToken: 'synthetic-access',
      refreshToken: 'synthetic-refresh',
      expiresIn: DateTime.utc(2030),
    );
    Dio transport() =>
        Dio(BaseOptions(baseUrl: 'http://127.0.0.1:${server.port}'));
    final lease = AppLoginSecret('synthetic-fixture');
    final api = createWebexRestApi(
      token: token,
      clientId: 'synthetic-client',
      appLoginSecret: lease,
      dio: transport(),
    );
    expect(
      await HttpOverrides.runWithHttpOverrides(
        () => api.getValidAccessToken(forceRefresh: true),
        _LoopbackHttpOverrides(),
      ),
      'synthetic-refreshed',
    );
    expect(forms.single['client_secret'], 'synthetic-fixture');
    await api.signOut();
    expect(lease.value, isNull);
    expect(api.clientSecret, isNull);
    final restored = createWebexRestApi(
      token: token,
      clientId: 'synthetic-client',
      dio: transport(),
    );
    expect(
      await restored.getValidAccessToken(forceRefresh: true),
      token.accessToken,
    );
    expect(forms, hasLength(1));
    await restored.signOut();
  });
}
