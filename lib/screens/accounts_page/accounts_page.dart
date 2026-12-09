import 'package:flutter/material.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/init.dart' as app;

import '../login_page/account_oauth_scope.dart';
import '../login_page/login_controller.dart';
import 'account_action_errors.dart';

class AccountsPage extends StatefulWidget {
  const AccountsPage(
      {super.key,
      this.coordinator,
      this.chooser = false,
      this.refreshImportedProfile});
  final AccountCoordinator? coordinator;
  final bool chooser;
  final Future<void> Function()? refreshImportedProfile;

  @override
  State<AccountsPage> createState() => _AccountsPageState();
}

class _AccountsPageState extends State<AccountsPage> {
  String? _error;
  bool _actionPending = false;

  Future<void> _run(Future<void> Function() action, String failure) async {
    if (_actionPending) {
      return;
    }
    setState(() {
      _actionPending = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) {
        setState(() => _error = failure);
      } else {
        showAccountActionFailure(failure);
      }
    } finally {
      if (mounted) {
        setState(() => _actionPending = false);
      }
    }
  }

  void _begin(LoginController? login, AccountCoordinator accounts,
      [AccountRecord? target]) {
    if (login == null) {
      setState(() =>
          _error = 'Sign-in is unavailable. Restart the app and try again.');
      return;
    }
    login.begin(
        purpose: target == null ? 'addAccount' : 'reauthenticate',
        previousUid: accounts.activeUid,
        targetUid: target?.uid);
  }

  @override
  Widget build(BuildContext context) {
    final accounts = widget.coordinator ?? app.accountCoordinator;
    final login = AccountOAuthScope.maybeControllerOf(context);
    if (accounts == null) {
      return Scaffold(
          appBar: AppBar(title: const Text('Accounts')),
          body: const Center(
              child: Text('Accounts are temporarily unavailable.')));
    }
    return AnimatedBuilder(
        animation: Listenable.merge([
          accounts,
          if (login != null) login,
          app.legacyAccountProfile,
          app.legacyProfileLoading,
        ]),
        builder: (context, _) {
          final busy = accounts.busy || _actionPending;
          return Scaffold(
              appBar: AppBar(
                  automaticallyImplyLeading: !widget.chooser,
                  title:
                      Text(widget.chooser ? 'Choose an account' : 'Accounts')),
              body: Center(
                  child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 720),
                      child: ListView(
                          padding: const EdgeInsets.all(16),
                          children: [
                            const Text(
                                'Only the selected account is connected. Other accounts keep their saved data; their unread counts are not live.'),
                            const SizedBox(height: 16),
                            if (accounts.legacyMode)
                              const Padding(
                                  padding: EdgeInsets.only(bottom: 16),
                                  child: Text(
                                      'Using your imported sign-in. Local chats and favorites stay in their original storage.')),
                            if (accounts.legacyMode) _importedProfileTile(busy),
                            for (final account in accounts.accounts)
                              _accountTile(account, accounts, login, busy),
                            if (accounts.accounts.isEmpty &&
                                !accounts.legacyMode)
                              const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 24),
                                  child: Text(
                                      'No saved accounts. Add an account to get started.')),
                            const SizedBox(height: 16),
                            FilledButton.icon(
                                onPressed: busy || login?.canBegin == false
                                    ? null
                                    : () => _begin(login, accounts),
                                icon: const Icon(Icons.person_add_outlined),
                                label: const Text('Add account')),
                            if (busy)
                              const Padding(
                                  padding: EdgeInsets.only(top: 16),
                                  child: LinearProgressIndicator()),
                            if (login?.canCancel == true) ...[
                              const SizedBox(height: 12),
                              Text(login!.phase == LoginPhase.exchanging
                                  ? 'Verifying account…'
                                  : 'Complete sign-in in Webex.'),
                              TextButton(
                                  onPressed: login.cancel,
                                  child: const Text('Cancel sign-in')),
                            ],
                            if (_error != null ||
                                login?.phase == LoginPhase.error)
                              Padding(
                                  padding: const EdgeInsets.only(top: 16),
                                  child: Text(
                                      _error ??
                                          login!.message ??
                                          'Sign-in could not finish. Try again.',
                                      style: TextStyle(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .error))),
                          ]))));
        });
  }

  Widget _importedProfileTile(bool busy) {
    final profile = app.legacyAccountProfile.value;
    final loading = app.legacyProfileLoading.value;
    final name = profile?['displayName'];
    final emails = profile?['emails'];
    final email = emails is List
        ? emails
            .whereType<String>()
            .where((item) => item.trim().isNotEmpty)
            .firstOrNull
        : null;
    final title = name is String && name.trim().isNotEmpty
        ? name
        : email ?? 'Imported account';
    return ListTile(
        key: const ValueKey('imported-account-profile'),
        leading: const Icon(Icons.account_circle_outlined),
        title: Text(title),
        subtitle: Text(loading
            ? 'Loading account details…'
            : profile == null
                ? 'Account details are not loaded. Your imported chats remain available.'
                : [
                    if (email != null && email != title) email,
                    'Connected imported account'
                  ].join('\n')),
        trailing: IconButton(
            key: const ValueKey('refresh-imported-profile'),
            tooltip: 'Refresh account details',
            onPressed: busy || loading
                ? null
                : () => _run(
                    widget.refreshImportedProfile ??
                        app.refreshLegacyAccountProfile,
                    'Could not load account details. Your imported chats remain available.'),
            icon: loading
                ? const SizedBox(
                    height: 20,
                    width: 20,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh)));
  }

  Widget _accountTile(AccountRecord account, AccountCoordinator accounts,
      LoginController? login, bool busy) {
    final selected = accounts.currentContext?.uid == account.uid;
    final needsSignIn = account.authState == AccountAuthState.signInRequired;
    final name = account.displayName?.trim();
    final title = name != null && name.isNotEmpty
        ? name
        : account.userEmail ?? 'Webex account';
    final status = selected
        ? 'Selected'
        : needsSignIn
            ? 'Sign-in required'
            : 'Not connected';
    return Card(
        child: ListTile(
            contentPadding:
                const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            leading: Icon(
                selected ? Icons.check_circle : Icons.account_circle_outlined),
            title: Text(title),
            subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (account.userEmail != null) Text(account.userEmail!),
                  Text(status)
                ]),
            onTap: busy || selected
                ? null
                : () {
                    if (needsSignIn) {
                      _begin(login, accounts, account);
                    } else {
                      _run(() async {
                        await accounts.switchTo(account.uid);
                      }, 'Could not switch accounts. Try again or sign in again.');
                    }
                  },
            trailing: PopupMenuButton<String>(
                enabled: !busy,
                tooltip: 'Account actions for $title',
                onSelected: (action) {
                  if (action == 'reauthenticate') {
                    _begin(login, accounts, account);
                  } else {
                    _run(() async {
                      await accounts.signOut(account.uid);
                    }, 'Could not sign out this account. Try again.');
                  }
                },
                itemBuilder: (_) => [
                      const PopupMenuItem(
                          value: 'reauthenticate',
                          child: Text('Sign in again')),
                      if (!needsSignIn)
                        const PopupMenuItem(
                            value: 'signOut',
                            child: Text('Sign out this account')),
                    ])));
  }
}
