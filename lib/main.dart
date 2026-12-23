import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:packer/widgets/scaffold_key.dart';
import 'package:webexapis/webexapis.dart';
import 'package:provider/provider.dart';
import 'package:hive_ce/hive.dart';

import 'app_shell.dart';
import 'core/services/app_logging.dart';
import 'core/services/android_message_alerts.dart' as android_alerts;
import 'core/services/apple_message_alerts.dart';
import 'core/services/desktop_message_alerts.dart';
import 'init.dart';
import 'screens/login_page/login_page.dart';
import 'screens/login_page/login_controller.dart';
import 'screens/login_page/account_oauth_scope.dart';
import 'screens/accounts_page/accounts_page.dart';
import 'core/accounts/account_coordinator.dart';
import 'core/navigation/account_navigator.dart';
import 'core/theme/app_theme.dart';
import 'custom/widgets/staged_session_transfer.dart';
import 'custom/widgets/database_backup_dialog.dart';
import 'core/services/webex_service_session.dart';
import 'core/services/startup_failure.dart';
import 'core/services/automatic_database_recovery.dart';
import 'core/services/startup_platform.dart';
import 'core/services/startup_recovery.dart';
import 'core/services/account_platform.dart';
import 'core/services/app_updates.dart';
import 'core/services/database_backup_app.dart';
import 'screens/startup_failure_page.dart';
import 'screens/settings_repair_page.dart';
import 'screens/recovery_data_page.dart';
import 'screens/recovery_online_page.dart';
import 'screens/recovery_storage_page.dart';
import 'screens/recovery_log.dart';
import 'screens/recovery_data_platform_stub.dart'
    if (dart.library.io) 'screens/recovery_data_platform_native.dart';

const readOnlyStartupRecoveryRoute = '/read-only-startup-recovery';

@visibleForTesting
bool isReadOnlyStartupRecoveryRoute(String route) {
  final uri = Uri.tryParse(route);
  return uri != null &&
      !uri.hasScheme &&
      !uri.hasAuthority &&
      (uri.path == readOnlyStartupRecoveryRoute ||
          uri.path.startsWith('$readOnlyStartupRecoveryRoute/'));
}

@visibleForTesting
Widget selectStartupAppForRoute(String route,
        {required Widget Function() normal,
        required Widget Function() readOnlyRecovery}) =>
    isReadOnlyStartupRecoveryRoute(route) ? readOnlyRecovery() : normal();

Future<void> configureContextMenus() async {
  if (kIsWeb) await BrowserContextMenu.disableContextMenu();
}

@pragma("vm:entry-point")
Future<void> messageAlertWorker() => android_alerts.runMessageAlertWorker();

@pragma('vm:entry-point')
Future<void> appleMessageAlertWorker() => runAppleMessageAlertWorker();

@pragma('vm:entry-point')
Future<void> desktopMessageAlertWorker() => runDesktopMessageAlertWorker();

Future<void> main([List<String> arguments = const []]) async {
  // GTK can pass Dart argv before startup. Native still grants the worker run.
  if (!kIsWeb &&
      defaultTargetPlatform == TargetPlatform.linux &&
      arguments.length == 1 &&
      arguments.single == '--message-alert-worker') {
    await desktopMessageAlertWorker();
    return;
  }

  WidgetsFlutterBinding.ensureInitialized();
  final route = WidgetsBinding.instance.platformDispatcher.defaultRouteName;
  runApp(selectStartupAppForRoute(
    route,
    readOnlyRecovery: () {
      const channel = MethodChannel('webexlite/read_only_recovery');
      final android =
          !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
      return ReadOnlyStartupRecoveryApp.fromRoute(route,
          repairDirectory: android
              ? () async => (await channel.invokeMethod<String>(
                  'settingsDirectory', kReleaseMode))!
              : null,
          closeRecovery: android
              ? () => channel.invokeMethod<void>('closeRecovery')
              : null,
          dataOperations: androidRecoveryDataOperations());
    },
    normal: () {
      final automaticRecovery =
          !kIsWeb && defaultTargetPlatform == TargetPlatform.android
              ? AutomaticDatabaseRecovery.withDiagnostics((failure) async {
                  await const MethodChannel('webexlite/startup')
                      .invokeMethod<void>(
                          'enterReadOnlyRecovery', failure.recoveryParameters);
                })
              : null;
      databaseRecovery = automaticRecovery;
      return AppBootstrap(
        automaticRecovery: automaticRecovery,
        initialize: _initializeApplication,
        initializeOptional: messageNotifications.initialize,
        initializeAfterStartup: appUpdates.initialize,
        startupBackup: AppDatabaseBackup(),
        recovery: StartupRecoveryController(
          platform: createStartupPlatformActions(),
          stopServices: stopServicesForStartupExit,
          closeStorage: Hive.close,
          releaseOwnership: releaseStorageOwnership,
          acquireOwnership: acquireStorageOwnership,
          onDiagnostic: _logStartupDiagnostic,
        ),
      );
    },
  ));
}

/// A standalone entry point that skips normal bootstrap. Optional platform
/// actions require an explicit tap.
class ReadOnlyStartupRecoveryApp extends StatelessWidget {
  const ReadOnlyStartupRecoveryApp(
      {super.key,
      this.failure = const StartupFailure.readOnlyRecovery(),
      this.repairDirectory,
      this.closeRecovery,
      this.buildLabel,
      this.dataOperations,
      this.storageOperations,
      this.initialDataAction});

  factory ReadOnlyStartupRecoveryApp.fromRoute(
    String route, {
    Future<String> Function()? repairDirectory,
    Future<void> Function()? closeRecovery,
    RecoveryDataOperations? dataOperations,
  }) {
    final uri = Uri.parse(route);
    final label = uri.queryParameters['build'];
    final valid = label != null &&
        RegExp(r'^\d+(?:\.\d+){1,3}(?:[-.][0-9A-Za-z.-]{1,30})?\+\d{1,12}$')
            .hasMatch(label);
    return ReadOnlyStartupRecoveryApp(
      failure: StartupFailure.fromRecoveryParameters(
          uri.pathSegments.skip(1).toList()),
      repairDirectory: repairDirectory,
      closeRecovery: closeRecovery,
      buildLabel: valid ? label : null,
      dataOperations: dataOperations,
      storageOperations: androidRecoveryStorageOperations(repairDirectory),
      initialDataAction: switch (uri.queryParameters['data']) {
        'import' => RecoveryDataAction.import,
        'export' => RecoveryDataAction.export,
        _ => null,
      },
    );
  }

  final StartupFailure failure;
  final Future<String> Function()? repairDirectory;
  final Future<void> Function()? closeRecovery;
  final String? buildLabel;
  final RecoveryDataOperations? dataOperations;
  final RecoveryStorageOperations? storageOperations;
  final RecoveryDataAction? initialDataAction;

  Future<void> _showSettingsRepair(BuildContext context, RecoveryLog log) =>
      Navigator.of(context).push<void>(MaterialPageRoute<void>(
        builder: (_) => SettingsRepairPage(
          findDirectory: repairDirectory!,
          startupFailure: failure,
          recoveryLog: log,
          usePlatformMaintenance: dataOperations != null,
        ),
      ));

  @override
  Widget build(BuildContext context) => StartupFailureApp(
        failure: failure,
        openSettingsRepair:
            repairDirectory == null ? null : _showSettingsRepair,
        openManageStorage: storageOperations == null
            ? null
            : (context, log) => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                    builder: (context) => RecoveryStoragePage(
                        operations: storageOperations!,
                        log: log,
                        openRepair: repairDirectory == null
                            ? null
                            : () => _showSettingsRepair(context, log)))),
        openReadOnlyOnline: (context) => Navigator.of(context).push(
            MaterialPageRoute<void>(
                builder: (_) => const RecoveryOnlinePage())),
        readOnlyRecovery: true,
        recoveryBuildLabel: buildLabel,
        initialRecoveryPage: initialDataAction == null
            ? null
            : (context) => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => RecoveryDataPage(
                    action: initialDataAction!,
                    operations: dataOperations,
                    standalone: true))),
        openImportData: (context) => _openRecoveryData(
            context, RecoveryDataAction.import, dataOperations),
        openExportData: (context) => _openRecoveryData(
            context, RecoveryDataAction.export, dataOperations),
        onExit: closeRecovery,
        manualRecoveryGuidance: repairDirectory == null
            ? 'Close recovery and open WebexLite normally to reach chats.'
            : 'Close recovery and open WebexLite normally to reach chats. '
                'To inspect saved settings, choose Enter settings repair. '
                'Any change requires separate confirmation.',
        reopenGuidance:
            'Close this screen, then launch WebexLite normally to retry startup.',
      );
}

void _openRecoveryData(BuildContext context, RecoveryDataAction action,
    RecoveryDataOperations? operations) {
  showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => RecoveryDataPage(action: action, operations: operations));
}

Future<void> _enterDataRecovery(
    BuildContext context, RecoveryDataAction action) async {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    try {
      await const MethodChannel('webexlite/startup')
          .invokeMethod<void>('enterDataRecovery', action.name);
      return;
    } catch (_) {
      // Keep a visible explanation when Android cannot start a separate process.
    }
  }
  if (context.mounted) _openRecoveryData(context, action, null);
}

/// Paints a safe first frame before storage, credentials or services are opened.
/// The injected initializer also keeps startup ordering testable without real
/// application storage or platform credentials.
class AppBootstrap extends StatefulWidget {
  const AppBootstrap(
      {super.key,
      required this.initialize,
      this.initializeOptional,
      this.initializeAfterStartup,
      this.startupBackup,
      this.recovery,
      this.automaticRecovery});

  final Future<Widget> Function() initialize;
  final Future<void> Function()? initializeOptional;
  final Future<void> Function()? initializeAfterStartup;
  final DatabaseBackupOperations? startupBackup;
  final StartupRecoveryController? recovery;
  final AutomaticDatabaseRecovery? automaticRecovery;

  @override
  State<AppBootstrap> createState() => _AppBootstrapState();
}

class _AppBootstrapState extends State<AppBootstrap> {
  Widget? _application;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_initialize());
    });
  }

  Future<void> _initializeOptional() async {
    try {
      await widget.initializeOptional?.call();
    } catch (_) {
      // Optional platform work must not prevent startup or leak private errors.
    }
  }

  Future<void> _initialize() async {
    StartupBreadcrumbs.clear();
    // On Android postpone optional platform setup until storage is admitted.
    if (widget.automaticRecovery == null) unawaited(_initializeOptional());
    Widget application;
    var initialized = false;
    try {
      application = await widget.initialize();
      StartupBreadcrumbs.clear();
      initialized = true;
    } catch (error) {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        syncMessageAlerts(restoring: true);
      }
      final failure = StartupFailure.capture(StartupPhase.bootstrap, error)
          .withObservedBreadcrumbs();
      final automatic = widget.automaticRecovery;
      if (automatic?.requested == true || automatic?.enter(failure) == true) {
        return;
      }
      _logStartupDiagnostic(failure.diagnostic);
      final recovery = widget.recovery;
      final backup = widget.startupBackup;
      final canImport = backup != null &&
          restoreControlDatabase?.isOpen != false &&
          failure.phase != StartupPhase.ownership &&
          failure.phase != StartupPhase.protectedSettings &&
          failure.phase != StartupPhase.credentialVault &&
          failure.phase != StartupPhase.accountCatalog &&
          failure.phase != StartupPhase.restoreControl &&
          backup.canImport;
      final canExport = canImport && !databaseRestoreNeedsRecovery;
      final cacheScope = recovery?.platform.supportsLocalReset == true &&
              failure.phase != StartupPhase.ownership &&
              failure.phase != StartupPhase.protectedSettings &&
              failure.phase != StartupPhase.accountCatalog &&
              failure.phase != StartupPhase.credentialVault &&
              failure.phase != StartupPhase.restoreControl
          ? startupChatCacheScope
          : null;
      application = StartupFailureApp(
        failure: failure,
        openImportData: (context) =>
            unawaited(_enterDataRecovery(context, RecoveryDataAction.import)),
        openExportData: (context) {
          final operations = canExport
              ? androidRecoveryDataOperations(
                  exportLogical: backup.exportBackup)
              : null;
          if (operations != null) {
            _openRecoveryData(context, RecoveryDataAction.export, operations);
          } else {
            unawaited(_enterDataRecovery(context, RecoveryDataAction.export));
          }
        },
        onRetry: failure.retrySafe ? _retry : null,
        onExit: recovery?.platform.canExit == true
            ? () => recovery!.exit(failure)
            : null,
        onReset: recovery?.platform.supportsLocalReset == true &&
                failure.phase != StartupPhase.ownership &&
                failure.phase != StartupPhase.protectedSettings
            ? () => recovery!.resetLocalData(confirmed: true)
            : null,
        onClearDownloadedCache: cacheScope == null
            ? null
            : () async {
                await requestStartupChatCacheClear(cacheScope);
                await recovery!.exit(failure);
              },
        onImportBackup: (kIsWeb ||
                    defaultTargetPlatform != TargetPlatform.android) &&
                canImport
            ? (context) =>
                _showStartupBackup(context, backup, DatabaseBackupAction.import)
            : null,
        onExportBackup: (kIsWeb ||
                    defaultTargetPlatform != TargetPlatform.android) &&
                canExport
            ? (context) =>
                _showStartupBackup(context, backup, DatabaseBackupAction.export)
            : null,
        backupUnavailableGuidance: backup == null || canExport
            ? null
            : canImport
                ? 'Import a complete backup before exporting again.'
                : 'Import and export are unavailable until protected storage '
                    'can be opened safely.',
        reopenGuidance: recovery?.platform.reopenGuidance ??
            'Quit WebexLite, then reopen it. Local data has not been reset.',
        manualRecoveryGuidance: _manualStartupRecoveryGuidance(),
      );
    }
    if (!mounted || widget.automaticRecovery?.requested == true) return;
    setState(() => _application = application);
    if (initialized && widget.automaticRecovery != null) {
      unawaited(_initializeOptional());
    }
    if (initialized && widget.initializeAfterStartup != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.automaticRecovery?.requested != true) {
          unawaited(_initializeAfterStartup());
        }
      });
    }
  }

  Future<void> _initializeAfterStartup() async {
    try {
      await widget.initializeAfterStartup?.call();
    } catch (_) {
      // Update checks must never replace or delay the usable application.
    }
  }

  Future<void> _retry() async {
    if (!mounted) return;
    setState(() => _application = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_initialize());
    });
  }

  @override
  Widget build(BuildContext context) =>
      _application ??
      const MaterialApp(
          debugShowCheckedModeBanner: kDebugMode,
          home: Scaffold(
              body: SafeArea(
                  child: Center(
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
            CircularProgressIndicator(),
            SizedBox(height: 16),
            Text('Starting WebexLite…'),
          ])))));
}

Future<void> _showStartupBackup(BuildContext context,
    DatabaseBackupOperations operations, DatabaseBackupAction action) async {
  if (action == DatabaseBackupAction.import) {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Import a WebexLite backup?'),
        content: const Text('Import replaces local data with the selected '
            'backup, including account settings and drafts.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Choose backup')),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
  }
  await showDatabaseBackupDialog(context,
      operations: operations, initialAction: action);
}

Future<Widget> _initializeApplication() async {
  // This clock starts only after the bootstrap's first frame. Phase names and
  // elapsed time deliberately contain no account, request or storage values.
  final startup = Stopwatch()..start();
  await initApp();
  databaseRecovery?.checkAccess();
  await startupPhase(StartupPhase.contextMenus, configureContextMenus);
  logAppDebug(AppDebugEvent.startupStorage, AppDebugOutcome.complete,
      clock: startup);
  WebexApis? initialWebexApis;
  var startupMessage = startupChatCacheNotice;
  var sessionOutcome = AppDebugOutcome.complete;
  try {
    databaseRecovery?.checkAccess();
    initialWebexApis = await initServices();
  } catch (error, stack) {
    sessionOutcome = AppDebugOutcome.failed;
    final failure = StartupFailure.capture(StartupPhase.services, error);
    if ((databaseRecovery != null && failure.requiresNoDatabaseRecovery) ||
        accountCoordinator == null) {
      Error.throwWithStackTrace(failure, stack);
    }
    _logStartupDiagnostic(failure.diagnostic);
    initialWebexApis = activeWebexApi.value;
    startupMessage =
        'We couldn’t connect the selected account. Choose an account to try again, or sign in again.';
  }

  logAppDebug(AppDebugEvent.startupSession, sessionOutcome, clock: startup);
  return AppSessionRoot(
      initialWebexApis: initialWebexApis, startupMessage: startupMessage);
}

void _logStartupDiagnostic(String diagnostic) {
  // Exception messages/stack traces may include paths, tokens or account data.
  // Only the classifier's fixed phase/kind and type-only string reach logs.
  debugPrint(diagnostic);
  try {
    final logged = logger?.error(diagnostic, source: 'startup');
    if (logged != null) unawaited(logged.catchError((Object _) {}));
  } catch (_) {
    // Diagnostics remain visible even if file logging is the startup failure.
  }
}

String _manualStartupRecoveryGuidance() {
  const warning = 'Keep a separate backup before any reset. Reset removes '
      'saved accounts, credentials, drafts, cached messages and settings; '
      'you must sign in again. ';
  if (kIsWeb) {
    return '${warning}First close and reopen this tab. As a last resort, use '
        'browser site settings to clear data for this WebexLite origin. '
        'This also affects any other application sharing the same origin.';
  }
  return switch (defaultTargetPlatform) {
    TargetPlatform.android => '${warning}First reboot and reopen the app. '
        'In Android Settings → Apps → WebexLite → Storage & cache, Clear cache '
        'can remove local databases in debug/profile builds, so do not use it '
        'without identifying your build and preserving a backup. Clear storage '
        'is a destructive last resort, equivalent to Reset local data here.',
    TargetPlatform.iOS => '${warning}First close the app using the app switcher '
        'and reopen it. This screen cannot reset iOS app data. As a last '
        'resort, Settings → General → iPhone Storage → WebexLite → Delete App '
        'removes its local data; reinstall and sign in again. Offload App '
        'preserves data and is not a reset.',
    _ => '${warning}First quit all WebexLite processes and reopen the app. '
        'Automatic reset is not supported on this desktop. Copy Details and '
        'request profile-specific recovery assistance; do not delete random '
        'database, lock or credential files.',
  };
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
  late final AppLifecycleListener _accountLifecycle;
  late final Future<void> Function() _restoreBarrier;

  @override
  void initState() {
    super.initState();
    _accountLifecycle = AppLifecycleListener(onResume: () {
      if (databaseRestoreNeedsRecovery || databaseRestoreInProgress.value)
        return;
      unawaited(accountCoordinator
          ?.retryPendingCredential()
          .catchError((Object _) {}));
    });
    if (accountCoordinator == null) {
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
    _accountLifecycle.dispose();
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
      builder: (context, _) => ValueListenableBuilder<bool>(
          valueListenable: databaseRestoreInProgress,
          builder: (context, transitioning, _) => ValueListenableBuilder<WebexApis?>(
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
                              child:
                                  _accountNavigator(accounts, transitioning))))))));

  Widget _accountNavigator(AccountCoordinator accounts, bool transitioning) {
    if (transitioning) {
      // No selected Navigator, Settings, or BLoC survives this branch. The
      // registered endOfFrame barrier observes their actual disposal.
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final recovering = databaseRestoreNeedsRecovery;
    final owner = recovering ? null : accounts.currentContext;
    final api = owner?.api;
    final identity = recovering
        ? ('recovery', currentAccountGeneration)
        : owner == null
            ? (
                accounts.accounts.isEmpty ? 'login' : 'chooser',
                currentAccountGeneration
              )
            : (owner.uid, owner.epoch);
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
        final custom = widget.authenticatedBuilder;
        if (custom != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !identical(activeWebexApi.value, api)) return;
            accounts.startActiveConnection(api);
          });
          return custom(context, api);
        }
        return const StagedSessionTransfer(signedIn: true, child: AppShell());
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

    Widget selected = AccountNavigator(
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
