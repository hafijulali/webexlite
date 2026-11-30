import 'package:webexapis/core/apicontract.dart';
import '../accounts/accounts.dart';

/// One transport's credential-write authority. Only publishing that transport's
/// canonical context may advance it to a revision written by another transport.
class AccountRefreshBinding {
  AccountRefreshBinding(this.repository, AccountRecord owner)
      : uid = owner.uid, _revision = owner.credentialRevision;
  final AccountRepository repository;
  final String uid;
  int _revision;

  void acceptCanonical(AccountRecord owner) {
    if (owner.uid != uid) throw StateError('Refresh owner does not match.');
    if (owner.credentialRevision > _revision) _revision = owner.credentialRevision;
  }

  Future<bool> persist(Token token) async {
    final expected = _revision;
    final accepted = await repository.persistRefresh(uid, expected, token);
    if (accepted && _revision <= expected) _revision = expected + 1;
    return accepted;
  }
}
