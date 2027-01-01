import '../../core/services/webex_rest_diagnostics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/constants/oauth.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/services/app_login_secret.dart';
import 'package:webexlite/init.dart';

import '../../core/services/legacy_database_policy.dart';
import 'login_controller.dart';

/// Adapter for the existing OAuth contract. Browser token exchange still needs
/// server-side support for production: a bundled client secret is not private.
class WebexLoginGateway implements AttemptBoundLoginGateway, AppLoginGateway {
  WebexLoginGateway({AccountCoordinator? coordinator})
      : _coordinator = coordinator;
  final AccountCoordinator? _coordinator;
  static Future<void> _pendingWrites = Future<void>.value();

  static Future<T> _serializePending<T>(Future<T> Function() action) {
    final result = _pendingWrites.then((_) => action());
    _pendingWrites =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return result;
  }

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

  @override
  bool get canAppLogin =>
      kIsWeb && (_coordinator ?? accountCoordinator) != null;

  String? get _configuredSecret => dotenv.env['CLIENT_SECRET'];

  @override
  bool get needsAppLoginSecret => _configuredSecret?.trim().isNotEmpty != true;

  // Keep credential reads out of widget initialization and builds. A missing
  // configuration is reported through the controller's safe recovery state.
  WebexApis _api([String? overrideSecret]) {
    final id = dotenv.env['CLIENT_ID'];
    final secret = overrideSecret ?? _configuredSecret;
    if (id == null ||
        id.trim().isEmpty ||
        secret == null ||
        secret.trim().isEmpty) {
      throw StateError('OAuth configuration unavailable');
    }
    return WebexApis(clientId: id, clientSecret: secret)
      ..apiClient
          .interceptors
          .add(webexRestDiagnosticInterceptor(operation: 'oauth'));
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
  Future<void> storePending(PendingLogin value) => _serializePending(() async {
        final database = settingsDatabase;
        if (database == null || !database.isOpen) {
          throw StateError('Storage unavailable');
        }
        await database.put(pendingKey, value.toJson());
        // Remove the unbound legacy verifier; old callbacks must start fresh.
        await database.delete('code_verifier');
      });

  @override
  Future<void> clearPending() => _serializePending(() async {
        final database = settingsDatabase;
        if (database == null || !database.isOpen) {
          throw StateError('Storage unavailable');
        }
        await database.delete(pendingKey);
      });

  @override
  Future<void> clearAttempt(PendingLogin attempt) =>
      _serializePending(() async {
        final pending = await readPending();
        if (pending?.sameAttempt(attempt) != true) {
          return;
        }
        final database = settingsDatabase;
        if (database == null || !database.isOpen) {
          throw StateError('Storage unavailable');
        }
        await database.delete(pendingKey);
      });

  @override
  Future<void> saveAttemptToken(Token value, PendingLogin attempt,
      {required bool Function() canSave}) async {
    if (databaseRestoreNeedsRecovery) {
      throw StateError('Import recovery is required');
    }
    if (!canSave()) {
      throw StateError('Sign-in was canceled');
    }
    final accounts = _coordinator ?? accountCoordinator;
    if (accounts != null) {
      await accounts.addAccount(value,
          reauthUid: attempt.targetUid,
          canActivate: () => canSave() && !databaseRestoreNeedsRecovery);
      return;
    }
    await saveToken(value, canSave: canSave);
  }

  @override
  Uri appLoginAuthorization(PendingLogin value) {
    final id = dotenv.env['CLIENT_ID'];
    if (id == null || id.trim().isEmpty) {
      throw StateError('OAuth configuration unavailable');
    }
    return Uri.https('webexapis.com', '/v1/authorize', {
      'client_id': id,
      'response_type': 'code',
      'redirect_uri': value.redirectUri,
      'scope': scopes.join(' '),
      'state': value.state,
      'code_challenge': value.challenge,
      'code_challenge_method': 'S256',
      if (value.purpose == 'addAccount' || value.purpose == 'appLogin')
        'prompt': 'select_account',
    });
  }

  @override
  Future<void> launch(PendingLogin value) async {
    // Same-window web navigation avoids popup blockers after async persistence.
    // No provider URL or credential is logged by this adapter.
    final launched = await launchUrl(appLoginAuthorization(value),
        webOnlyWindowName: '_self');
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
  Future<Token> exchangeAppLogin(
      String code, PendingLogin attempt, AppLoginSecret secret) async {
    if (needsAppLoginSecret && secret.value == null) {
      throw StateError('App Login requires a client secret');
    }
    return _api(secret.value).exchangeCodeForToken(
      code: code,
      redirectUri: attempt.redirectUri,
      codeVerifier: attempt.verifier,
    );
  }

  @override
  Future<void> saveAppLogin(Token value, AppLoginSecret secret,
      {required bool Function() canSave, String? targetUid}) async {
    final accounts = _coordinator ?? accountCoordinator;
    if (accounts == null || databaseRestoreNeedsRecovery || !canSave()) {
      throw StateError('App Login is no longer active');
    }
    bool canActivate() =>
        canSave() &&
        !databaseRestoreNeedsRecovery &&
        (targetUid == null ||
            accounts.repository.get(targetUid)?.requiresAppLoginSecret == true);
    if (secret.value == null) {
      await accounts.addAccount(value,
          reauthUid: targetUid, canActivate: canActivate);
    } else {
      await accounts.addAppLoginAccount(value,
          reauthUid: targetUid,
          canActivate: canActivate,
          sessionFactory: (owner) =>
              createAppLoginSession(accounts.repository, owner, secret));
    }
  }

  @override
  Future<void> saveToken(Token value, {bool Function()? canSave}) async {
    if (databaseRestoreNeedsRecovery) {
      throw StateError('Import recovery is required');
    }
    final accounts = _coordinator ?? accountCoordinator;
    if (accounts != null) {
      await accounts.addAccount(value,
          canActivate: () =>
              !databaseRestoreNeedsRecovery && (canSave?.call() ?? true));
      return;
    }
    requireLegacyDatabases();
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
        databaseRestoreNeedsRecovery ||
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
