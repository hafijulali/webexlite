import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/constants/oauth.dart';
import 'package:webexlite/init.dart';

import 'login_controller.dart';

/// Adapter for the existing OAuth contract. Browser token exchange still needs
/// server-side support for production: a bundled client secret is not private.
class WebexLoginGateway implements LoginGateway {
  static const pendingKey = 'oauth_pending_login';
  static const scopes = [
    'spark:calls_read',
    'spark:people_read',
    'spark:people_write',
    'spark:rooms_write',
    'spark:messages_read',
    'spark-compliance:rooms_read',
    'spark-compliance:team_memberships_write',
    'spark:kms',
    'spark:rooms_read',
    'spark:memberships_read',
    'spark-admin:messages_read',
    'spark:messages_write',
    'spark-compliance:teams_read',
    'spark:teams_read',
    'spark-compliance:messages_read',
    'meeting:schedules_write',
    'meeting:schedules_read',
  ];

  @override
  String get redirectUri => OAuthConstants.getRedirectUri();
  @override
  bool get isBrowser => kIsWeb;

  // Keep credential reads out of widget initialization and builds. A missing
  // configuration is reported through the controller's safe recovery state.
  WebexApis _api() {
    final id = dotenv.env['CLIENT_ID'];
    final secret = dotenv.env['CLIENT_SECRET'];
    if (id == null ||
        id.trim().isEmpty ||
        secret == null ||
        secret.trim().isEmpty) {
      throw StateError('OAuth configuration unavailable');
    }
    return WebexApis(clientId: id, clientSecret: secret);
  }

  @override
  Future<PendingLogin?> readPending() async {
    final data = settingsDatabase?.get(pendingKey);
    if (data is! Map) return null;
    try {
      return PendingLogin.fromJson(data);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> storePending(PendingLogin value) async {
    final database = settingsDatabase;
    if (database == null || !database.isOpen) {
      throw StateError('Storage unavailable');
    }
    await database.put(pendingKey, value.toJson());
    // Remove the unbound legacy verifier; old callbacks must start fresh.
    await database.delete('code_verifier');
  }

  @override
  Future<void> clearPending() async {
    final database = settingsDatabase;
    if (database == null || !database.isOpen) {
      throw StateError('Storage unavailable');
    }
    await database.delete(pendingKey);
  }

  @override
  Future<void> launch(PendingLogin value) async {
    final id = dotenv.env['CLIENT_ID'];
    if (id == null || id.trim().isEmpty) {
      throw StateError('OAuth configuration unavailable');
    }
    final uri = Uri.https('webexapis.com', '/v1/authorize', {
      'client_id': id,
      'response_type': 'code',
      'redirect_uri': value.redirectUri,
      'scope': scopes.join(' '),
      'state': value.state,
      'code_challenge': value.challenge,
      'code_challenge_method': 'S256',
    });
    // Same-window web navigation avoids popup blockers after async persistence.
    // No provider URL or credential is logged by this adapter.
    final launched = await launchUrl(uri, webOnlyWindowName: '_self');
    if (!launched) throw StateError('Authorization launch unavailable');
  }

  @override
  Future<Token> exchange(String code, PendingLogin value) =>
      _api().exchangeCodeForToken(
        code: code,
        redirectUri: value.redirectUri,
        codeVerifier: value.verifier,
      );

  @override
  Future<void> saveToken(Token value, {bool Function()? canSave}) async {
    final database = settingsDatabase;
    if (database == null || !database.isOpen) {
      throw StateError('Storage unavailable');
    }
    if (canSave != null && !canSave()) throw StateError('Sign-in was canceled');
    // A fresh OAuth login may belong to another person. Invalidate identity
    // before publishing credentials or allowing new account-scoped requests.
    final cleanup = clearCurrentAccountIdentity();
    final generation = currentAccountGeneration;
    await cleanup;
    if (generation != currentAccountGeneration ||
        (canSave != null && !canSave())) {
      throw StateError('Sign-in was superseded');
    }
    await database.put(Constants().tokenSettingsKey, value.toJson());
    // Hive can publish the update while the durable write is completing. Never
    // overwrite a newer account's globals when that await resumes.
    if (generation != currentAccountGeneration) {
      throw StateError('Sign-in was superseded');
    }
    token = value;
    accessToken = value.accessToken;
  }
}
