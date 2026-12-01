import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:packer/widgets/scaffold_key.dart';
import 'package:webexapis/webexapis.dart';
import 'package:provider/provider.dart';

import 'app_shell.dart';
import 'init.dart';
import 'screens/login_page/login_page.dart';
import 'screens/login_page/login_controller.dart';
import 'screens/login_page/account_oauth_scope.dart';
import 'screens/accounts_page/accounts_page.dart';
import 'core/accounts/account_coordinator.dart';
import 'core/theme/app_theme.dart';
import 'custom/widgets/staged_session_transfer.dart';
import 'custom/widgets/database_backup_dialog.dart';
import 'core/services/webex_service_session.dart';

Future<void> configureContextMenus() async {
  if (kIsWeb) await BrowserContextMenu.disableContextMenu();
}

Future<dynamic> main() async {
  try {
    await initApp();
    await configureContextMenus();
  } catch (_) {
    // Do not release ownership or retry initialization while partially opened
    // Hive writers may still be alive. A process restart reclaims them safely.
    runApp(const _StartupFailureApp());
    return;
  }
  WebexApis? initialWebexApis;
  String? startupMessage;
  try {
    initialWebexApis = await initServices();
  } catch (_) {
    if (accountCoordinator == null) {
      runApp(const _StartupFailureApp());
      return;
    }
    initialWebexApis = activeWebexApi.value;
    startupMessage =
        'We couldn’t connect the selected account. Choose an account to try again, or sign in again.';
  }

  logger?.debug(
      'before runApp - settingsDatabase is null: ${settingsDatabase == null}',
      source: 'main');
  runApp(AppSessionRoot(
      initialWebexApis: initialWebexApis, startupMessage: startupMessage));
}

class _StartupFailureApp extends StatelessWidget {
  const _StartupFailureApp();
  @override
  Widget build(BuildContext context) => const MaterialApp(
      debugShowCheckedModeBanner: kDebugMode,
      home: Scaffold(
          body: SafeArea(
              child: Center(
                  child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                          'WebexLite could not start safely. Close other WebexLite windows or tabs, then quit and reopen the app.',
                          textAlign: TextAlign.center))))));
}

/// Keeps the credential watcher alive while restore disposes the entire old
/// navigator/bloc subtree. Its stream snapshot is not an account authority.
class AppSessionRoot extends StatefulWidget {
  const AppSessionRoot(
      {super.key,
      this.initialWebexApis,
      this.services,
      this.oauthController,
      this.startupMessage,
      this.authenticatedBuilder,
      this.signedOutBuilder});
  final WebexApis? initialWebexApis;
  final WebexServiceSession? services;
  final LoginController? oauthController;
  final String? startupMessage;
  final Widget Function(BuildContext, WebexApis)? authenticatedBuilder;
  final WidgetBuilder? signedOutBuilder;

  @override
  State<AppSessionRoot> createState() => _AppSessionRootState();
}

class _AppSessionRootState extends State<AppSessionRoot> {
  late final Stream<WebexApis?> _credentials;
  late final Future<void> Function() _restoreBarrier;

  @override
  void initState() {
    super.initState();
    if (accountCoordinator == null || accountCoordinator!.legacyMode) {
      activeWebexApi.value = widget.initialWebexApis;
    }
    _restoreBarrier = () async {
      // The busy notifier schedules this frame. Await actual subtree disposal,
      // not just a loading overlay, before any database replacement writes.
      await WidgetsBinding.instance.endOfFrame;
    };
    databaseRestoreUiBarrier = _restoreBarrier;
    _credentials = watchStoredTokenChanges(services: widget.services);
    if (widget.startupMessage != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        rootScaffoldMessengerKey.currentState
            ?.showSnackBar(SnackBar(content: Text(widget.startupMessage!)));
      });
    }
  }

  @override
  void dispose() {
    if (identical(databaseRestoreUiBarrier, _restoreBarrier)) {
      databaseRestoreUiBarrier = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accounts = accountCoordinator;
    if (accounts != null) {
      return _accountRoot(accounts);
    }
    return _legacyRoot();
  }

  Widget _accountRoot(AccountCoordinator accounts) => AnimatedBuilder(
      animation: accounts,
      builder: (context, _) => StreamBuilder<WebexApis?>(
          // Legacy migration may be deferred offline. Stop watching the global
          // token permanently once canonical account ownership is established.
          stream: accounts.legacyMode ? _credentials : null,
          builder: (context, _) => ValueListenableBuilder<bool>(
              valueListenable: databaseRestoreInProgress,
              builder: (context, transitioning, _) =>
                  ValueListenableBuilder<WebexApis?>(
                      valueListenable: activeWebexApi,
                      builder: (context, api, _) => ValueListenableBuilder<String>(
                          valueListenable: appThemeNotifier,
                          builder: (context, setting, _) => MaterialApp(
                              debugShowCheckedModeBanner: kDebugMode,
                              scaffoldMessengerKey: rootScaffoldMessengerKey,
                              theme: AppTheme.lightFor(setting),
                              darkTheme: AppTheme.darkFor(setting),
                              themeMode: AppTheme.modeFor(setting),
                              builder: (context, _) => Overlay.wrap(
                                  child: AccountOAuthScope(
                                      controller: widget.oauthController,
                                      child: _accountNavigator(
                                          accounts, api, transitioning)))))))));

  Widget _accountNavigator(
      AccountCoordinator accounts, WebexApis? legacyApi, bool transitioning) {
    if (transitioning) {
      // No selected Navigator, Settings, or BLoC survives this branch. The
      // registered endOfFrame barrier observes their actual disposal.
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final recovering = databaseRestoreNeedsRecovery;
    final owner = recovering ? null : accounts.currentContext;
    final api = recovering
        ? null
        : accounts.legacyMode
            ? legacyApi
            : owner?.api;
    final identity = recovering
        ? ('recovery', currentAccountGeneration)
        : api == null
            ? (
                accounts.accounts.isEmpty ? 'login' : 'chooser',
                currentAccountGeneration
              )
            : accounts.legacyMode
                ? ('legacy', currentAccountGeneration)
                : (owner!.uid, owner.epoch);
    Widget home(BuildContext context) {
      if (recovering) {
        return Scaffold(
            body: SafeArea(
                child: Center(
                    child: SingleChildScrollView(
                        padding: const EdgeInsets.all(24),
                        child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 520),
                            child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const Text(
                                      'An import was interrupted. Import a complete backup again before signing in. No cached account data has been opened.'),
                                  const SizedBox(height: 20),
                                  FilledButton.icon(
                                      onPressed: () async {
                                        await showDatabaseBackupDialog(context,
                                            initialAction:
                                                DatabaseBackupAction.import);
                                      },
                                      icon: const Icon(
                                          Icons.file_download_outlined),
                                      label: const Text('Import ZIP')),
                                ]))))));
      }
      if (api != null) {
        if (accounts.legacyMode) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) startRestoredLegacySession(api);
          });
        }
        return widget.authenticatedBuilder?.call(context, api) ??
            const StagedSessionTransfer(signedIn: true, child: AppShell());
      }
      if (widget.signedOutBuilder != null) {
        return widget.signedOutBuilder!(context);
      }
      if (accounts.accounts.isEmpty) {
        return const LoginPage();
      }
      final login = AccountOAuthScope.maybeControllerOf(context);
      final chooser = AccountsPage(coordinator: accounts, chooser: true);
      if (login == null) {
        return StagedSessionTransfer(signedIn: false, child: chooser);
      }
      return ListenableBuilder(
          listenable: login,
          builder: (context, _) => StagedSessionTransfer(
              signedIn: false, enabled: login.canBegin, child: chooser));
    }

    Widget selected = Navigator(
        key: ValueKey(identity),
        onGenerateRoute: (settings) => MaterialPageRoute<void>(
            settings: settings,
            builder: recovering || settings.name == Navigator.defaultRouteName
                ? home
                : routes[settings.name] ?? home));
    // Existing consumers use both nullable and non-nullable API providers.
    selected = Provider<WebexApis?>.value(value: api, child: selected);
    if (api != null) {
      selected = Provider<WebexApis>.value(value: api, child: selected);
    }
    return selected;
  }

  Widget _legacyRoot() => StreamBuilder<WebexApis?>(
        stream: _credentials,
        initialData: widget.initialWebexApis,
        builder: (context, _) => ValueListenableBuilder<bool>(
          valueListenable: databaseRestoreInProgress,
          builder: (context, restoring, _) {
            if (restoring) {
              return const MaterialApp(
                  debugShowCheckedModeBanner: kDebugMode,
                  home: Scaffold(
                      body: Center(child: CircularProgressIndicator())));
            }
            return ValueListenableBuilder<WebexApis?>(
              valueListenable: activeWebexApi,
              builder: (context, api, _) {
                if (api != null) {
                  return widget.authenticatedBuilder?.call(context, api) ??
                      Provider<WebexApis?>.value(
                          value: api, child: const MyApp());
                }
                return widget.signedOutBuilder?.call(context) ??
                    ValueListenableBuilder<String>(
                      valueListenable: appThemeNotifier,
                      builder: (context, setting, _) => MaterialApp(
                        debugShowCheckedModeBanner: kDebugMode,
                        scaffoldMessengerKey: rootScaffoldMessengerKey,
                        home: const LoginPage(),
                        theme: AppTheme.lightFor(setting),
                        darkTheme: AppTheme.darkFor(setting),
                        themeMode: AppTheme.modeFor(setting),
                      ),
                    );
              },
            );
          },
        ),
      );
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appThemeNotifier,
      builder: (context, themeMode, _) {
        return MaterialApp(
          debugShowCheckedModeBanner: kDebugMode,
          scaffoldMessengerKey: rootScaffoldMessengerKey,
          home: const StagedSessionTransfer(signedIn: true, child: AppShell()),
          routes: routes,
          theme: AppTheme.lightFor(themeMode),
          darkTheme: AppTheme.darkFor(themeMode),
          themeMode: AppTheme.modeFor(themeMode),
        );
      },
    );
  }
}
