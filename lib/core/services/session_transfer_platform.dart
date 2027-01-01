import 'webex_rest_diagnostics.dart';
import 'package:dio/dio.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart' as app;
import '../../screens/login_page/login_gateway.dart';
import 'session_transfer.dart';

SessionTransferService createSessionTransferService() {
  final env = dotenv.isInitialized ? dotenv.env : const <String, String>{};
  final id = env['CLIENT_ID'] ?? '';
  final secret = env['CLIENT_SECRET'] ?? '';
  final generation = app.currentAccountGeneration;
  final initialAccessToken = app.token?.accessToken;
  late final SessionTransferService service;
  void requireUnchangedAccount() {
    if (service.isClosed ||
        generation != app.currentAccountGeneration ||
        initialAccessToken != app.token?.accessToken) {
      throw StateError('The active account changed.');
    }
  }

  service = SessionTransferService(
    clientId: id,
    clientSecret: secret,
    verify: (value) =>
        verifySessionAccount(value, clientId: id, clientSecret: secret),
    save: (value) async {
      requireUnchangedAccount();
      final gateway = WebexLoginGateway();
      await gateway.clearPending();
      requireUnchangedAccount();
      await gateway.saveToken(value, canSave: () => !service.isClosed);
    },
  );
  return service;
}

Future<SessionAccount> verifySessionAccount(Token token,
    {required String clientId, required String clientSecret}) async {
  // Separate REST client: verification and refresh cannot change the live session.
  final dio = Dio(BaseOptions(
      baseUrl: 'https://webexapis.com/v1',
      connectTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 20),
      sendTimeout: const Duration(seconds: 20),
      followRedirects: false));
  attachWebexRestDiagnostics(dio, operation: 'sessionVerification');
  final api = WebexApis(
      token: token,
      clientId: clientId,
      clientSecret: clientSecret,
      customApiClient: DioApiClient(dio: dio));
  try {
    final me = await api.getMe().timeout(const Duration(seconds: 30));
    final id = me['id'];
    if (id is! String || id.isEmpty || id.length > 1024) {
      throw StateError('Account could not be verified.');
    }
    final name = me['displayName'];
    final emails = me['emails'];
    final email = emails is List && emails.isNotEmpty && emails.first is String
        ? emails.first as String
        : null;
    final label = name is String && name.trim().isNotEmpty
        ? '${name.length > 200 ? name.substring(0, 200) : name}${email == null ? '' : ' ($email)'}'
        : email ?? id;
    return SessionAccount(id: id, label: label, token: api.token!);
  } catch (_) {
    // Never expose response bodies, request options, or credentials to UI/logs.
    throw StateError(
        'Webex could not verify this session. Sign in again or check your connection.');
  } finally {
    dio.close(force: true);
  }
}
