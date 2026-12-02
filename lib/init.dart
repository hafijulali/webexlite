import 'dart:convert';
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:collection/collection.dart';

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:hive_ce_flutter/adapters.dart';

import 'package:path_provider/path_provider.dart';
import 'package:timezone/data/latest_all.dart' as tz_latest;
import 'package:timezone/timezone.dart' as tz;
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:packer/logging/logging.dart';

import 'core/constants/constants.dart';
import 'core/accounts/accounts.dart';
import 'core/services/chat_notification_preferences.dart';
import 'core/services/account_platform.dart';
import 'core/services/account_refresh_binding.dart';
import 'core/services/legacy_account_migration.dart';
import 'core/services/webex_service_session.dart';
import 'core/services/webex_rest_transport.dart';
import 'core/services/message_notifications.dart';
import 'core/services/notification_platform.dart';
import 'core/services/app_logging.dart';
import 'screens/home_page/home_page.dart';
import 'screens/login_page/login_page.dart';
import 'screens/messages_page/messages_page.dart';
import 'screens/messages_page/send_messages_page.dart';
import 'screens/rooms_page/rooms_page.dart';
import 'screens/settings_page/settings_page.dart';
import 'screens/favorites_page/favorites_page.dart';

final ValueNotifier<String> appThemeNotifier =
    ValueNotifier<String>('System Theme');

Map<String, dynamic>? config;
Box? roomsDatabase;
Box? messagesDatabase;
Box? meetingsDatabase;
Box? callsDatabase;
Box? favoritesDatabase;
Box? peopleDatabase;
Box? searchDatabase;
Box? currentUserDatabase;
Box<dynamic>? settingsDatabase;
Box<dynamic>? blockDatabase;
AccountCoordinator? accountCoordinator;
Box<dynamic>? accountsDatabase;
Box<dynamic>? restoreControlDatabase;
bool get databaseRestoreNeedsRecovery =>
    restoreControlDatabase?.get('pending') != null;
Box<dynamic>? accountPreferencesDatabase;
Future<void> Function()? cancelPendingAccountOAuth;
final legacyDatabaseBoxes = <String, Box<dynamic>>{};

final chatNotificationPreferences = ChatNotificationPreferences(
  read: (key) => settingsDatabase?.get(key),
  write: (key, value) async {
    final settings = settingsDatabase;
    if (databaseRestoreInProgress.value || settings == null || !settings.isOpen) {
      throw StateError('Notification preferences storage is unavailable.');
    }
    await settings.put(key, value);
  },
  storeForAccount: (accountId) {
    final coordinator = accountCoordinator;
    final context = coordinator?.currentContext;
    final box = context?.account.userId == accountId
        ? context?.storage.preferences
        : coordinator == null || coordinator.legacyMode ? settingsDatabase : null;
    return ChatNotificationStore(
      read: (key) => box?.isOpen == true ? box!.get(key) : null,
      write: (key, value) async {
        if (databaseRestoreInProgress.value || box == null || !box.isOpen) {
          throw StateError('Notification preferences storage is unavailable.');
        }
        await box.put(key, value);
      },
    );
  },
);

final messageNotifications = MessageNotifications(
  platform: createNotificationPlatform(),
  preferences: chatNotificationPreferences,
  onDiagnostic: (message) => unawaited(
      logger?.warn(message, source: 'notifications').catchError((Object _) {})),
);

Box<dynamic>? secureDatabase;
String? roomsDatabaseFilePath;
String? messagesDatabaseFilePath;
String? meetingsDatabaseFilePath;
String? callsDatabaseFilePath;
String? favoritesDatabaseFilePath;
String? settingsDatabaseFilePath;
String? blockDatabaseFilePath;
String? peopleDatabaseFilePath;
String? searchDatabaseFilePath;
String? currentUserDatabaseFilePath;
Directory? databaseDirectory;
Token? token;
String? currentUserEmail;
// Identity requests must capture this value and ignore responses crossing an
// account boundary. Legacy unbound `me` records are not proof of identity.
int currentAccountGeneration = 0;

// The root keeps watching credentials while the old authenticated subtree is
// removed. Storage publication alone must not start a session mid-restore.
final databaseRestoreInProgress = ValueNotifier<bool>(false);
final activeWebexApi = ValueNotifier<WebexApis?>(null);
Future<void> Function()? databaseRestoreUiBarrier;

Future<void> pauseServicesForDatabaseRestore(
    {WebexServiceSession? services}) async {
  ++currentAccountGeneration;
  accountPreferencesDatabase = null;
  _pendingLegacyConnection = null;
  _pendingLegacyAuthority = null;
  currentUserEmail = null;
  messageNotifications.endSession();
  activeWebexApi.value = null;
  token = null;
  accessToken = null;
  await databaseRestoreUiBarrier?.call();
  // Drain queued service changes and close Mercury before touching databases.
  await (services ?? _legacyAccountServices ?? _serviceSession).update(null);
}

Future<WebexApis?> resumeServicesAfterDatabaseRestore(
    {WebexServiceSession? services}) async {
  final activeServices = services ?? _serviceSession;
  final key = Constants().tokenSettingsKey;
  while (true) {
    final stored = settingsDatabase?.get(key);
    final api = await _applyStoredToken(stored, services: activeServices);
    final latest = settingsDatabase?.get(key);
    final unchanged = stored is Map && latest is Map
        ? mapEquals(stored, latest)
        : stored == latest;
    if (unchanged) {
      // Open the UI gate in the same synchronous turn as the final read. A
      // later credential event is then handled normally, never dropped busy.
      databaseRestoreInProgress.value = false;
      return api;
    }
    // A caller outside the UI can still publish credentials while activation
    // awaits transport setup. Never overwrite it or expose the superseded API.
    ++currentAccountGeneration;
    currentUserEmail = null;
    messageNotifications.endSession();
    activeWebexApi.value = null;
    token = null;
    accessToken = null;
    await activeServices.update(null);
  }
}

Future<void> clearCurrentAccountIdentity() async {
  ++currentAccountGeneration;
  messageNotifications.endSession();
  currentUserEmail = null;
  await currentUserDatabase?.delete('me');
}

PackerLogger? logger;

// Current room context for profile page
String? currentRoomId;
String? currentRoomTitle;
String? currentRoomType;

TextEditingController searchTextController = TextEditingController();
TextEditingController apiKeyTextController = TextEditingController();
bool enableDebug = false;
int currentPageIndex = settingsDatabase?.get(
  Constants().landingPageSettingsKey,
  defaultValue: 0,
);
String currentPath = Constants().currentPageRoute;
String appVersion = '';
bool useMaterial3 = settingsDatabase?.get(
  Constants().material3SettingsKey,
  defaultValue: true,
);
double fontSize = settingsDatabase?.get(
  Constants().fontSizeSettingsKey,
  defaultValue: 10.0,
);
int maxItems = settingsDatabase?.get(
  Constants().maxItemsSettingsKey,
  defaultValue: 20,
);
String? accessToken; // This will be populated from the token object

Map<String, WidgetBuilder> routes = <String, WidgetBuilder>{
  Constants().roomsPageRoute: (_) => const RoomsPage(),
  Constants().messagesPageRoute: (_) =>
      const MessagesPage(roomId: '', roomTitle: '', roomType: ''),
  Constants().homePageRoute: (_) => const HomePage(),
  Constants().settingsPageRoute: (_) => const SettingsPage(),
  Constants().loginPageRoute: (_) => LoginPage(),
  Constants().favoritesPageRoute: (_) => const FavoritesPage(),
};

Map<String, WidgetBuilder> tabs = <String, WidgetBuilder>{
  Constants().roomsPageRoute: (_) => const RoomsPage(),
  Constants().sendMessagePageRoute: (_) => const SendMessagesPage(roomId: ''),
};

Future<void> _initConfig() async {
  final configString = await rootBundle.loadString('assets/config.json');
  config = json.decode(configString);
}

Future<void> _initDatabase() async {
  logger?.debug('start', source: 'initDatabase');
  await acquireStorageOwnership();
  if (kIsWeb) {
    await Hive.initFlutter(Constants().appName);
    logger?.debug('Hive initialized for web with ${Constants().appName}',
        source: 'initDatabase');
  } else {
    final databaseFilePath = kReleaseMode
        ? (await getApplicationDocumentsDirectory()).path
        : (await getTemporaryDirectory()).path;
    Hive.init(databaseFilePath);
    logger?.debug('Hive initialized for non-web with path: $databaseFilePath',
        source: 'initDatabase');
  }

  try {
    settingsDatabase = await Hive.openBox<dynamic>(
      Constants().settingsDatabaseFileName,
    );
    logger?.debug(
        'settingsDatabase opened successfully. Is null: ${settingsDatabase == null}',
        source: 'initDatabase');
  } catch (e) {
    logger?.error('Error opening settingsDatabase: $e', source: 'initDatabase');
    settingsDatabase = null;
  }

  try {
    blockDatabase = await Hive.openBox<dynamic>(
      Constants().blockDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening blockDatabase: $e', source: 'initDatabase');
    blockDatabase = null;
  }

  try {
    peopleDatabase = await Hive.openBox<dynamic>(
      Constants().peopleDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening peopleDatabase: $e', source: 'initDatabase');
    peopleDatabase = null;
  }

  try {
    currentUserDatabase = await Hive.openBox<dynamic>(
      Constants().currentUserDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening currentUserDatabase: $e',
        source: 'initDatabase');
    currentUserDatabase = null;
  }

  try {
    searchDatabase = await Hive.openBox<dynamic>(
      Constants().searchDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening searchDatabase: $e', source: 'initDatabase');
    searchDatabase = null;
  }

  try {
    roomsDatabase = await Hive.openBox<dynamic>(
      Constants().roomsDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening roomsDatabase: $e', source: 'initDatabase');
    roomsDatabase = null;
  }

  try {
    messagesDatabase = await Hive.openBox<dynamic>(
      Constants().messagesDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening messagesDatabase: $e', source: 'initDatabase');
    messagesDatabase = null;
  }

  try {
    meetingsDatabase = await Hive.openBox<dynamic>(
      Constants().meetingsDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening meetingsDatabase: $e', source: 'initDatabase');
    meetingsDatabase = null;
  }

  try {
    callsDatabase = await Hive.openBox<dynamic>(
      Constants().callsDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening callsDatabase: $e', source: 'initDatabase');
    callsDatabase = null;
  }

  try {
    favoritesDatabase = await Hive.openBox<dynamic>(
      Constants().favoritesDatabaseFileName,
    );
  } catch (e) {
    logger?.error('Error opening favoritesDatabase: $e',
        source: 'initDatabase');
    favoritesDatabase = null;
  }

  try {
    await Hive.openBox<dynamic>(Constants().appName);
  } catch (e) {
    logger?.error('Error opening webexlite Hive box: $e',
        source: 'initDatabase');
  }

  roomsDatabaseFilePath = roomsDatabase?.path.toString();
  messagesDatabaseFilePath = messagesDatabase?.path.toString();
  meetingsDatabaseFilePath = meetingsDatabase?.path.toString();
  callsDatabaseFilePath = callsDatabase?.path.toString();
  favoritesDatabaseFilePath = favoritesDatabase?.path.toString();
  settingsDatabaseFilePath = settingsDatabase?.path.toString();
  peopleDatabaseFilePath = peopleDatabase?.path.toString();
  searchDatabaseFilePath = searchDatabase?.path.toString();
  if (!kIsWeb && roomsDatabaseFilePath != null) {
    databaseDirectory = Directory(roomsDatabaseFilePath!).parent;
  }
  final legacy = <String, Box<dynamic>?>{
    'settings': settingsDatabase,
    'block': blockDatabase,
    'people': peopleDatabase,
    'currentuser': currentUserDatabase,
    'search': searchDatabase,
    'rooms': roomsDatabase,
    'messages': messagesDatabase,
    'meetings': meetingsDatabase,
    'calls': callsDatabase,
    'favorites': favoritesDatabase,
    'webexlite': Hive.isBoxOpen(Constants().appName)
        ? Hive.box<dynamic>(Constants().appName) : null,
  };
  if (legacy.values.any((box) => box == null || !box.isOpen)) {
    throw StateError('Local storage could not be opened. No data was replaced.');
  }
  legacyDatabaseBoxes
    ..clear()
    ..addAll(legacy.cast<String, Box<dynamic>>());
  accountsDatabase = await openAccountCatalog();
  restoreControlDatabase = await Hive.openBox<dynamic>('restore_control',
      crashRecovery: false);
}

Future<void> initApp() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _initConfig();
  logger = await createAppLogger(debugEnabled: () => enableDebug);
  logger?.debug("start", source: 'initApp');
  await dotenv.load(fileName: ".env");
  logger?.debug("dotenv loaded", source: 'initApp');
  await _initDatabase(); // Call _initDatabase first
  logger?.debug("database initialized", source: 'initApp');

  // Never request browser/OS permission without an explicit Settings gesture.
  await messageNotifications.initialize();

  // Initialize theme notifier
  appThemeNotifier.value = settingsDatabase?.get(
        Constants().appThemeSettingsKey,
        defaultValue: Constants().systemTheme,
      ) ??
      Constants().systemTheme;

  await _initCloud();
  await logger?.log('Application initialized', source: 'initApp');
  logger?.debug("cloud initialized", source: 'initApp');
}

Future<void> _initCloud() async {}

Future<WebexApis?> initServices({WebexServiceSession? services}) async {
  tz_latest.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Kolkata'));
  if (accountsDatabase != null) {
    await initializeAccountServices();
    final coordinator = accountCoordinator!;
    if (coordinator.legacyMode && !databaseRestoreNeedsRecovery) {
      return resumeLegacyAccountServices(
          coordinator: coordinator,
          expectedCredential:
              settingsDatabase?.get(Constants().tokenSettingsKey),
          expectedState: coordinator.repository.state,
          services: services);
    }
    return activeWebexApi.value;
  }
  final storedToken = settingsDatabase?.get(Constants().tokenSettingsKey);
  return applyStoredToken(storedToken, services: services);
}

/// Resumes the original unbound runtime only under explicit coordinator authority.
Future<WebexApis?> resumeLegacyAccountServices({
  required AccountCoordinator coordinator,
  required dynamic expectedCredential,
  required AccountState expectedState,
  WebexServiceSession? services,
}) async {
  const equality = DeepCollectionEquality();
  // Snapshot before the coordinator busy notification can invoke other writers.
  final credential = jsonDecode(jsonEncode(expectedCredential));
  final state = expectedState.toMap();
  final activeServices = services ?? _serviceSession;
  bool ownsCredential() =>
      identical(accountCoordinator, coordinator) &&
      !databaseRestoreNeedsRecovery &&
      equality.equals(coordinator.repository.state.toMap(), state) &&
      equality.equals(
          settingsDatabase?.get(Constants().tokenSettingsKey), credential);
  return coordinator.runLegacySession(
      (ownsSession) async {
        final saved =
            Token.fromStorage(Map<String, dynamic>.from(credential as Map));
        if (saved.accessToken.isEmpty) {
          throw const FormatException('Missing credential');
        }
        _publishAccountContext(null);
        final api = await activeServices.prepare(saved);
        if (!ownsSession()) throw StateError('Legacy session superseded');
        // All caches belong to this sole legacy runtime, never a canonical UID.
        currentUserDatabase = legacyDatabaseBoxes['currentuser'];
        blockDatabase = legacyDatabaseBoxes['block'];
        peopleDatabase = legacyDatabaseBoxes['people'];
        searchDatabase = legacyDatabaseBoxes['search'];
        roomsDatabase = legacyDatabaseBoxes['rooms'];
        messagesDatabase = legacyDatabaseBoxes['messages'];
        meetingsDatabase = legacyDatabaseBoxes['meetings'];
        callsDatabase = legacyDatabaseBoxes['calls'];
        favoritesDatabase = legacyDatabaseBoxes['favorites'];
        accountPreferencesDatabase = legacyDatabaseBoxes['settings'];
        token = saved;
        accessToken = saved.accessToken;
        _legacyAccountServices = activeServices;
        _pendingLegacyConnection = api;
        _pendingLegacyAuthority = ownsCredential;
        if (api != null) messageNotifications.bind(api);
        activeWebexApi.value = api;
        return api;
      },
      canActivate: ownsCredential,
      stop: () async {
        // Invalidate UI before draining the transport, including canceled entry.
        final api = activeServices.current;
        if (identical(accountCoordinator, coordinator) &&
            (activeWebexApi.value == null ||
                identical(activeWebexApi.value, api))) {
          await pauseServicesForDatabaseRestore(services: activeServices);
        } else {
          await activeServices.update(null);
        }
        if (identical(_legacyAccountServices, activeServices)) {
          _legacyAccountServices = null;
        }
      });
}

WebexServiceSession? _legacyAccountServices;
WebexApis? _pendingLegacyConnection;
bool Function()? _pendingLegacyAuthority;

/// Called only after the restored authenticated shell has painted its caches.
void startRestoredLegacySession(WebexApis api) {
  final coordinator = accountCoordinator;
  if (!(_pendingLegacyAuthority?.call() ?? false) ||
      !identical(_pendingLegacyConnection, api) ||
      !identical(activeWebexApi.value, api) ||
      !identical(_legacyAccountServices?.current, api) ||
      coordinator == null ||
      !coordinator.legacyMode ||
      coordinator.busy ||
      coordinator.accounts.isNotEmpty ||
      coordinator.activeUid != null ||
      databaseRestoreInProgress.value ||
      databaseRestoreNeedsRecovery) {
    return;
  }
  _pendingLegacyConnection = null;
  _pendingLegacyAuthority = null;
  _legacyAccountServices?.connect();
}

/// Wires the account authority once. Optional factories keep native vault and
/// transport dependencies out of deterministic ownership/lifecycle tests.
Future<void> initializeAccountServices({
  AccountStorage? storage,
  Future<VerifiedAccount> Function(Token)? verifyCandidate,
  WebexServiceSession Function(AccountRecord)? sessionFactory,
}) async {
  if (accountCoordinator != null) return;
  final catalog = accountsDatabase;
  final settings = settingsDatabase;
  if (catalog == null || settings == null) {
    throw StateError('Account storage is unavailable.');
  }
  final repository = AccountRepository(accountsBox: catalog, settingsBox: settings);
  final interruptedRestore = databaseRestoreNeedsRecovery;
  // Invalid durable metadata is a storage failure, not an online sign-in error.
  // Do not mount a writable empty chooser over a catalog that failed recovery.
  if (!interruptedRestore) await repository.recover();
  final stores = storage ?? AccountStorage();
  final verify = verifyCandidate ?? _verifyAccountCandidate;
  final migration = LegacyAccountMigration(
    repository: repository, storage: stores,
    legacyBoxes: legacyDatabaseBoxes,
    beforePublish: () async {
      // Retire the sole legacy transport before publishing a canonical account.
      await pauseServicesForDatabaseRestore();
    },
  );
  final coordinator = AccountCoordinator(
    repository: repository, storage: stores, verifyCandidate: verify,
    sessionFactory: sessionFactory ?? (owner) => _accountSession(repository, owner),
    migrateLegacy: migration.run,
    captureLegacyHandoff: migration.captureHandoff,
    onContext: _publishAccountContext,
    onTransition: (busy) => databaseRestoreInProgress.value = busy,
    awaitUiDisposed: () async => await databaseRestoreUiBarrier?.call(),
    cancelPendingOAuth: () async => await cancelPendingAccountOAuth?.call(),
  );
  accountCoordinator = coordinator;
  if (interruptedRestore) {
    // Raw restore may have stopped between namespace and catalog writes. Only
    // an explicit complete re-import may reconcile those stores; never load a
    // cached claimed account or retire credentials to get past this fence.
    _publishAccountContext(null);
    return;
  }
  try {
    await coordinator.initialize();
  } catch (_) {
    // Keep the catalog and chooser recoverable when only online verification
    // fails; the coordinator never spins on failed startup verification.
    logger?.warn('Account startup needs attention; choose an account to retry.',
        source: 'accounts');
    rethrow;
  }
}

Future<VerifiedAccount> _verifyAccountCandidate(Token candidate) async {
  if (databaseRestoreNeedsRecovery) {
    throw StateError('Finish restoring local data before signing in.');
  }
  final api = WebexApis(token: candidate,
      clientId: dotenv.env['CLIENT_ID'], clientSecret: dotenv.env['CLIENT_SECRET']);
  // No socket, event subscription, global token or cached identity is involved.
  final me = await api.getMe().timeout(const Duration(seconds: 20));
  final id = me['id'];
  if (id is! String || id.isEmpty || api.token == null) {
    throw StateError('Webex did not return a verified account identity.');
  }
  final emails = me['emails'];
  String? email;
  if (emails is List) {
    for (final item in emails.whereType<String>()) {
      if (item.trim().isNotEmpty) { email = item.trim(); break; }
    }
  }
  return VerifiedAccount(token: api.token!, userId: id, userEmail: email,
      displayName: me['displayName'] is String ? me['displayName'] as String : null);
}

final _refreshBindings = Expando<AccountRefreshBinding>();

/// Per-account-session dedupe for real-time connection failure logs: each
/// distinct reason warns once, and repeats are demoted to debug.
@visibleForTesting
class RealtimeUnavailableLog {
  final _warnedReasons = <String>{};

  ({String message, bool warn}) describe(String reason, {int? statusCode}) {
    final denied = statusCode == 403 || reason.contains('(403)');
    final hint = denied
        ? ' Webex denied real-time access (likely org policy restricting the '
            'spark:all scope); using REST polling.'
        : '';
    return (
      message: 'Real-time connection unavailable: $reason; '
          'REST remains available.$hint',
      warn: _warnedReasons.add(reason),
    );
  }

  /// Called once the connection is known to work again.
  void reset() => _warnedReasons.clear();
}

WebexServiceSession _accountSession(AccountRepository repository, AccountRecord owner) {
  if (databaseRestoreNeedsRecovery) {
    throw StateError('Finish restoring local data before connecting an account.');
  }
  final binding = AccountRefreshBinding(repository, owner);
  final connectionLog = RealtimeUnavailableLog();
  WebexApis? api;
  return WebexServiceSession(
    createApi: (credential) {
      final created = createWebexRestApi(token: credential,
        clientId: dotenv.env['CLIENT_ID'], clientSecret: dotenv.env['CLIENT_SECRET'],
        onTokenRefreshed: (refreshed) async {
          try {
            await binding.persist(refreshed);
          } catch (_) {
            // The SDK callback is not awaited by its transport. Contain storage
            // failures rather than leaking an unhandled credential exception.
            logger?.warn('Account credential update could not be saved.',
                source: 'accounts');
          }
        });
      api = created;
      _refreshBindings[created] = binding;
      // Bind only after the canonical context and UID stores are published.
      // A connection failure here is remembered for this exact API by the
      // notification coordinator and starts fallback when bind() follows.
      return created;
    },
    onEvent: (frame) {
      // A delivered frame proves the socket connected, so a later failure is
      // news again even if its reason matches an earlier one.
      connectionLog.reset();
      final current = api;
      if (current != null && messageNotifications.isBoundTo(current)) {
        unawaited(messageNotifications.handleEvent(frame));
      }
    },
    onConnectionError: (error) {
      final current = api;
      if (current != null) messageNotifications.startRestFallback(current);
      // MercuryException messages are sanitized by the transport (e.g. HTTP
      // status only); never stringify arbitrary exceptions.
      final reason = error is MercuryException
          ? error.message
          : error.runtimeType.toString();
      final entry = connectionLog.describe(reason,
          statusCode: error is MercuryException ? error.statusCode : null);
      // Token refresh reconnects about once a minute; a permanent refusal
      // (e.g. 403) would otherwise repeat the same warning indefinitely.
      if (entry.warn) {
        logger?.warn(entry.message, source: 'accounts');
      } else {
        logger?.debug(entry.message, source: 'accounts');
      }
    },
  );
}

void _publishAccountContext(AccountContext? context) {
  final api = context?.api;
  if (context != null) {
    _refreshBindings[context.api]?.acceptCanonical(context.account);
  }
  if (api != null && identical(activeWebexApi.value, api)) {
    // Refresh retains identity, navigator, subscriptions and cached stores.
    token = context!.account.token;
    accessToken = token?.accessToken;
    currentUserEmail = context.account.userEmail;
    return;
  }
  ++currentAccountGeneration;
  currentRoomId = null;
  currentRoomTitle = null;
  currentRoomType = null;
  token = context?.account.token;
  accessToken = token?.accessToken;
  currentUserEmail = context?.account.userEmail;
  accountPreferencesDatabase = context?.storage.preferences;
  if (context != null) {
    final boxes = context.storage.boxes;
    currentUserDatabase = boxes['currentuser'];
    blockDatabase = boxes['block'];
    peopleDatabase = boxes['people'];
    searchDatabase = boxes['search'];
    roomsDatabase = boxes['rooms'];
    messagesDatabase = boxes['messages'];
    meetingsDatabase = boxes['meetings'];
    callsDatabase = boxes['calls'];
    favoritesDatabase = boxes['favorites'];
    messageNotifications.bind(context.api);
  } else {
    messageNotifications.endSession();
  }
  activeWebexApi.value = api;
}

bool get _canonicalAccounts =>
    accountCoordinator != null && !accountCoordinator!.legacyMode;

/// Hive deletion events contain the removed value, not a null credential.
/// Honor deletion before parsing the snapshot so logout cannot replay its token.
Future<WebexApis?> applyStoredTokenChange(BoxEvent event,
        {WebexServiceSession? services}) =>
    applyStoredToken(event.deleted ? null : event.value, services: services);

/// Serializes exact auth events without pausing the Hive subscription. Capture
/// ownership at source arrival, before any teardown can queue later events.
Stream<WebexApis?> watchStoredTokenChanges({WebexServiceSession? services}) {
  StreamSubscription<BoxEvent>? subscription;
  var pending = Future<void>.value();
  var cancelled = false;
  late final StreamController<WebexApis?> changes;
  changes = StreamController<WebexApis?>(onListen: () {
    subscription = settingsDatabase
        ?.watch(key: Constants().tokenSettingsKey)
        .listen((event) {
      if (accountCoordinator != null || databaseRestoreNeedsRecovery) return;
      final generation = currentAccountGeneration;
      final duringRestore = databaseRestoreInProgress.value;
      pending = pending.then((_) async {
        if (cancelled || accountCoordinator != null || databaseRestoreNeedsRecovery ||
            duringRestore ||
            databaseRestoreInProgress.value ||
            generation != currentAccountGeneration) {
          return;
        }
        final api = await applyStoredTokenChange(event, services: services);
        if (!cancelled) changes.add(api);
      }).catchError((Object error, StackTrace stack) {
        if (!cancelled) changes.addError(error, stack);
      });
    });
  }, onCancel: () async {
    cancelled = true;
    await subscription?.cancel();
  });
  return changes.stream;
}

/// Apply the event's exact snapshot so queued logout/login events keep order.
Future<WebexApis?> applyStoredToken(dynamic storedToken,
    {WebexServiceSession? services}) async {
  if (databaseRestoreNeedsRecovery) return null;
  // The coordinator owns account selection, migration and restore authority.
  // Raw legacy-token events must never activate a parallel unbound session.
  if (accountCoordinator != null) return accountCoordinator!.currentContext?.api;
  if (databaseRestoreInProgress.value) return null;
  return _applyStoredToken(storedToken, services: services);
}

Future<WebexApis?> _applyStoredToken(dynamic storedToken,
    {WebexServiceSession? services}) async {
  if (databaseRestoreNeedsRecovery) return null;
  if (accountCoordinator != null) return accountCoordinator!.currentContext?.api;
  token = null;
  accessToken = null;
  if (storedToken != null) {
    try {
      token = Token.fromStorage(Map<String, dynamic>.from(storedToken));
      accessToken = token!.accessToken;
    } catch (_) {
      logger?.warn('Invalid stored credentials; sign-in required',
          source: 'initServices');
      await settingsDatabase?.delete(Constants().tokenSettingsKey);
    }
  }
  tz_latest.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Kolkata'));
  if (token == null) messageNotifications.endSession();
  final activeServices = services ?? _serviceSession;
  final generation = currentAccountGeneration;
  final api = await activeServices.update(token);
  if (generation != currentAccountGeneration) return null;
  if (api != null && identical(activeServices.current, api)) {
    messageNotifications.bind(api);
  }
  activeWebexApi.value = api;
  return api;
}

Future<void> signOutServices({WebexServiceSession? services}) async {
  if (databaseRestoreNeedsRecovery) {
    throw StateError('Finish restoring local data before changing accounts.');
  }
  if (_canonicalAccounts) {
    final uid = accountCoordinator!.activeUid;
    if (uid != null) await accountCoordinator!.signOut(uid);
    return;
  }
  // Invalidate identity synchronously, before asynchronous transport teardown.
  // Attach error handling now so failed cache deletion cannot become unhandled
  // while the socket is still disconnecting. Credential deletion still runs.
  final identityCleanup = clearCurrentAccountIdentity().catchError((Object _) {
    logger?.warn('Identity cache cleanup failed during sign-out',
        source: 'initServices');
  });
  try {
    await (services ?? _legacyAccountServices ?? _serviceSession).update(null);
  } catch (_) {
    // Transport cleanup cannot prevent local logout and credential revocation.
    logger?.warn('Real-time cleanup failed during sign-out',
        source: 'initServices');
  } finally {
    token = null;
    accessToken = null;
    activeWebexApi.value = null;
    // Attempt both independently: failed token storage cleanup must not leave
    // the previous identity available, and vice versa. Preserve local favorites.
    await identityCleanup;
    await settingsDatabase?.delete(Constants().tokenSettingsKey);
  }
}

final WebexServiceSession _serviceSession = WebexServiceSession(
  createApi: (initialToken) {
    late final WebexApis api;
    api = createWebexRestApi(
      token: initialToken,
      clientId: dotenv.env['CLIENT_ID'],
      clientSecret: dotenv.env['CLIENT_SECRET'],
      onTokenRefreshed: (newToken) async {
        // An in-flight REST refresh from a signed-out instance must not log in again.
        if (databaseRestoreInProgress.value ||
            !identical(_serviceSession.current, api)) {
          return;
        }
        api.setToken(newToken);
        token = newToken;
        accessToken = newToken.accessToken;
        await settingsDatabase?.put(
            Constants().tokenSettingsKey, newToken.toJson());
      },
    );
    return api;
  },
  onEvent: (frame) {
    final api = _serviceSession.current;
    if (api == null || !messageNotifications.isBoundTo(api)) return;
    // The coordinator contains REST/platform failures and bounds event work.
    unawaited(messageNotifications.handleEvent(frame));
  },
  onConnectionError: (error) {
    // MercuryException is sanitized by the transport; never stringify arbitrary
    // exceptions, which can contain request credentials or message contents.
    final reason = error is MercuryException
        ? error.message
        : error.runtimeType.toString();
    logger?.warn(
        'Real-time connection unavailable: $reason; REST remains available',
        source: 'initServices');
    final api = _serviceSession.current;
    if (api != null) messageNotifications.startRestFallback(api);
  },
);
