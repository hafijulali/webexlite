import 'package:webexapis/core/apicontract.dart';

enum AccountAuthState { signedIn, verificationRequired, signInRequired }

final _uidPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');

void validateAccountUid(String uid) {
  if (!_uidPattern.hasMatch(uid)) {
    throw const FormatException('Invalid account UID');
  }
}

class VerifiedAccount {
  const VerifiedAccount(
      {required this.token,
      required this.userId,
      this.webexEnvironment = 'public',
      this.userEmail,
      this.displayName});
  final Token token;
  final String userId;
  final String webexEnvironment;
  final String? userEmail;
  final String? displayName;
}

class AccountRecord {
  AccountRecord(
      {required this.uid,
      required this.userId,
      this.webexEnvironment = 'public',
      this.userEmail,
      this.displayName,
      this.token,
      this.credentialRevision = 0,
      this.notificationEpoch = 0,
      this.requiresAppLoginSecret = false,
      this.authState = AccountAuthState.verificationRequired}) {
    validateAccountUid(uid);
    if (userId.isEmpty ||
        webexEnvironment.isEmpty ||
        credentialRevision < 0 ||
        notificationEpoch < 0 ||
        (authState == AccountAuthState.signInRequired) != (token == null)) {
      throw const FormatException('Invalid account record');
    }
    if (token != null && token!.accessToken.isEmpty) {
      throw const FormatException('Invalid account credential');
    }
  }
  final String uid;
  final String webexEnvironment;
  final String userId;
  final String? userEmail;
  final String? displayName;
  final Token? token;
  final int credentialRevision;

  /// Changes only when login authority changes, not during token refresh.
  final int notificationEpoch;
  final AccountAuthState authState;

  /// Non-secret provenance for recovery after opener memory is lost.
  final bool requiresAppLoginSecret;

  Map<String, dynamic> toMap() => {
        'schemaVersion': 1,
        'uid': uid,
        'webexEnvironment': webexEnvironment,
        'userId': userId,
        'userEmail': userEmail,
        'displayName': displayName,
        'token': token?.toJson(),
        'credentialRevision': credentialRevision,
        'notificationEpoch': notificationEpoch,
        if (requiresAppLoginSecret) 'requiresAppLoginSecret': true,
        'authState': authState.name,
      };

  factory AccountRecord.fromMap(Map<dynamic, dynamic> value) {
    try {
      if (value['schemaVersion'] != 1) {
        throw const FormatException('Unsupported account record');
      }
      final rawToken = value['token'];
      return AccountRecord(
          uid: value['uid'] as String,
          userId: value['userId'] as String,
          webexEnvironment: value['webexEnvironment'] as String,
          userEmail: value['userEmail'] as String?,
          displayName: value['displayName'] as String?,
          token: rawToken == null
              ? null
              : Token.fromStorage(Map<String, dynamic>.from(rawToken as Map)),
          credentialRevision: value['credentialRevision'] as int,
          notificationEpoch: (value['notificationEpoch'] ?? 0) as int,
          requiresAppLoginSecret:
              (value['requiresAppLoginSecret'] ?? false) as bool,
          authState:
              AccountAuthState.values.byName(value['authState'] as String));
    } catch (_) {
      throw const FormatException('Invalid account record');
    }
  }
}

class AccountState {
  const AccountState(
      {this.activeUid, this.selectionRevision = 0, this.catalogRevision = 0});
  final String? activeUid;
  final int selectionRevision;
  final int catalogRevision;
  void validate() {
    if (activeUid != null) validateAccountUid(activeUid!);
    if (selectionRevision < 0 || catalogRevision < 0) {
      throw const FormatException('Invalid account state');
    }
  }

  Map<String, dynamic> toMap() => {
        'schemaVersion': 1,
        'activeUid': activeUid,
        'selectionRevision': selectionRevision,
        'catalogRevision': catalogRevision
      };
  factory AccountState.fromMap(Map<dynamic, dynamic> value) {
    try {
      if (value['schemaVersion'] != 1) throw const FormatException();
      final result = AccountState(
          activeUid: value['activeUid'] as String?,
          selectionRevision: value['selectionRevision'] as int,
          catalogRevision: value['catalogRevision'] as int);
      result.validate();
      return result;
    } catch (_) {
      throw const FormatException('Invalid account state');
    }
  }
}
