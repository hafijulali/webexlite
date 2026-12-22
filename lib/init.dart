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
import 'core/services/android_message_alerts.dart';
import 'core/services/apple_message_alerts.dart';
import 'core/services/desktop_message_alerts.dart';
import 'core/services/account_platform.dart';
import 'core/services/account_refresh_binding.dart';
import 'core/services/legacy_account_migration.dart';
import 'core/services/legacy_account_profile.dart';
import 'core/services/webex_service_session.dart';
import 'core/services/webex_rest_transport.dart';
import 'core/services/message_notifications.dart';
import 'core/services/message_drafts.dart';
import 'core/services/notification_platform.dart';
import 'core/services/app_logging.dart';
import 'core/services/startup_failure.dart';
import 'core/services/settings_issue.dart';
import 'core/services/automatic_database_recovery.dart';
import 'core/services/protected_database_box.dart';
import 'core/services/database_capacity.dart';
import 'core/services/android_storage_budget.dart';
import 'core/services/hive_capacity_stub.dart'
    if (dart.library.io) 'core/services/hive_capacity_native.dart'
    show guardHiveOpen;
import 'core/services/recovery_profiles_stub.dart'
    if (dart.library.io) 'core/services/recovery_profiles.dart'
    show resolveRecoveryProfile;
import 'core/services/settings_journal_recovery_stub.dart'
    if (dart.library.io) 'core/services/settings_journal_recovery.dart';
import 'core/services/history_storage.dart';
import 'core/services/room_inbox_cache.dart';
import 'core/services/unread_room_snapshots.dart';
import 'screens/home_page/home_page.dart';
import 'screens/login_page/login_page.dart';
import 'screens/messages_page/messages_page.dart';
import 'screens/messages_page/send_messages_page.dart';
import 'screens/rooms_page/rooms_page.dart';
import 'screens/settings_page/settings_page.dart';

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
const _startupChatCacheRequestKey = 'clear_downloaded_chat_cache_v1';
const _legacyChatCacheScope = 'legacy';
String? startupChatCacheNotice;

String? get startupChatCacheScope {
  final settings = settingsDatabase;
  final accounts = accountsDatabase;
  final control = restoreControlDatabase;
  if (_historyStorage?.directory == null ||
      settings == null ||
      !settings.isOpen ||
      accounts == null ||
      !accounts.isOpen ||
      control == null ||
      !control.isOpen ||
      databaseRestoreNeedsRecovery) {
    return null;
  }
  try {
    final raw = settings.get('accountState');
    if (raw != null && raw is! Map) return null;
    final state =
        raw == null ? const AccountState() : AccountState.fromMap(raw);
    final uid = state.activeUid;
    if (uid != null) {
      final record = accounts.get(uid);
      return record is Map && AccountRecord.fromMap(record).uid == uid
          ? uid
          : null;
    }
    return accounts.isEmpty &&
            settings.get(Constants().tokenSettingsKey) != null
        ? _legacyChatCacheScope
        : null;
  } on FormatException {
    return null;
  }
}

Future<void> requestStartupChatCacheClear(String scope) async {
  if (startupChatCacheScope != scope) {
    throw StateError('The active account could not be verified.');
  }
  final control = restoreControlDatabase!;
  await control.put(_startupChatCacheRequestKey, scope);
  await control.flush();
}

Future<void> _applyStartupChatCacheRequest() async {
  startupChatCacheNotice = null;
  final control = restoreControlDatabase!;
  final request = control.get(_startupChatCacheRequestKey);
  if (request == null || databaseRestoreNeedsRecovery) return;
  try {
    if (request is! String || request != startupChatCacheScope) {
      throw const FormatException('Chat cache account changed.');
    }
    await _historyStorage!.clearDownloadedChatCache(
        accountUid: request == _legacyChatCacheScope ? null : request);
    startupChatCacheNotice =
        'Downloaded chats were cleared. They’ll reload from Webex.';
  } catch (_) {
    // Optional cache maintenance must never block a usable account. The
    // operation only touches rebuildable cache keys under storage ownership.
    startupChatCacheNotice =
        'WebexLite couldn’t finish clearing downloaded chats. '
        'Saved accounts and settings were kept.';
  }
  try {
    await control.delete(_startupChatCacheRequestKey);
    await control.flush();
  } catch (_) {
    // An interrupted request can be retried after process restart.
    debugPrint('WebexLite could not finish recording chat cache recovery.');
  }
}

Box<dynamic>? accountPreferencesDatabase;
Future<void> Function()? cancelPendingAccountOAuth;
final legacyDatabaseBoxes = <String, Box<dynamic>>{};
Future<Box<dynamic>> Function(String)? _legacyBoxLoader;
HistoryStorage? _historyStorage;
Map<String, HistoryCache> _historyCaches = const {};

Future<Box<dynamic>> _legacyBox(String name) async {
  final existing = legacyDatabaseBoxes[name];
  if (existing != null && existing.isOpen) return existing;
  final load = _legacyBoxLoader;
  if (load == null) throw StateError('Legacy storage is unavailable.');
  databaseRecovery?.checkAccess();
  final box = await load(name);
  return legacyDatabaseBoxes[name] = _protectDatabase(box);
}

Box<dynamic> _protectDatabase(Box<dynamic> box) =>
    kIsWeb ? box : guardEagerBox(box);

/// Backup and restore deliberately request the complete legacy store set.
Future<Map<String, BoxBase<dynamic>>> openLegacyBackupBoxes() async {
  final stores = <String, BoxBase<dynamic>>{};
  for (final name in const {
    'settings',
    'block',
    'people',
    'currentuser',
    'search',
    'rooms',
    'messages',
    'calls',
    'meetings',
    'favorites',
    'webexlite',
  }) {
    final existing = legacyDatabaseBoxes[name];
    final history = _historyStorage;
    stores[name] = history != null &&
            AccountStorage.deferredNames.contains(name)
        ? await history.openLogical(name,
            legacyMetadata: AccountStorage.legacyMetadataNames.contains(name))
        : existing?.isOpen == true
            ? existing!
            : await _legacyBox(name);
  }
  return stores;
}

UnreadRoomSnapshots? get accountUnreadSnapshots {
  final coordinator = accountCoordinator;
  final history = coordinator?.storage.historyStorage;
  final owner = coordinator?.currentContext;
  if (coordinator == null ||
      coordinator.legacyMode ||
      history?.directory == null ||
      owner == null ||
      !identical(owner.storage.preferences, accountPreferencesDatabase)) {
    return null;
  }
  return UnreadRoomSnapshots(history!);
}

HistoryCache? get messagesHistory => _historyFor('messages', messagesDatabase);
HistoryCache? get callsHistory => _historyFor('calls', callsDatabase);
HistoryCache? get teamsHistory => _historyCaches[AccountStorage.teamsCacheName];
HistoryCache? get meetingsHistory => _historyFor('meetings', meetingsDatabase);
HistoryCache? get deferredPeopleCache => _historyCaches['people'];
HistoryCache? get deferredSearchCache => _historyCaches['search'];
HistoryCache? get roomsInboxCache =>
    _historyCaches[AccountStorage.roomsInboxName];
HistoryCache? get roomsStore {
  final injected = roomsDatabase;
  if (injected == null) return _historyCaches['rooms'];
  final generation = currentAccountGeneration;
  return HistoryCache(() async => injected,
      isCurrent: () =>
          generation == currentAccountGeneration &&
          identical(injected, roomsDatabase) &&
          !databaseRestoreInProgress.value &&
          !databaseRestoreNeedsRecovery);
}

HistoryCache? get attachmentHistory => _historyFor(
    'webexlite',
    accountCoordinator?.currentContext?.storage.boxes['webexlite'] ??
        (_legacyBoxLoader == null && Hive.isBoxOpen('webexlite')
            ? _protectDatabase(Hive.box<dynamic>('webexlite'))
            : null));

void refreshHistoryWriteBudgets() => _historyStorage?.invalidateWriteBudgets();

/// Discard only presentation indexes before replacing durable room data.
Future<void> invalidateRoomsInboxForRestore(Iterable<String> uids,
    {HistoryStorage? accountStorage}) async {
  Future<void> invalidate(HistoryStorage? storage, String name) async {
    if (storage == null) return;
    await storage.runExclusive(() async {
      if (!Hive.isBoxOpen(name) && !await Hive.boxExists(name)) return;
      final BoxBase<dynamic> box;
      try {
        box = await storage.open(name);
      } on HistoryProjectionRejected {
        // This derived file cannot serve a stale index after restore.
        return;
      }
      if (!box.containsKey(RoomInboxCache.indexKey)) return;
      await box.delete(RoomInboxCache.indexKey);
      await box.flush();
      storage.invalidateWriteBudgets();
    });
  }

  await invalidate(_historyStorage, AccountStorage.roomsInboxName);
  for (final uid in uids) {
    await invalidate(accountStorage,
        AccountStorage.namespace(uid, AccountStorage.roomsInboxName));
  }
}

Future<T> runHistorySnapshot<T>(Future<T> Function() snapshot) {
  final storage = _historyStorage;
  return storage == null ? snapshot() : storage.runExclusive(snapshot);
}

HistoryCache? _historyFor(String name, Box<dynamic>? eager) {
  if (eager == null) return _historyCaches[name];
  // Compatibility for embedders, injected storage, and legacy test fixtures.
  final generation = currentAccountGeneration;
  return HistoryCache(() async => eager,
      isCurrent: () => generation == currentAccountGeneration);
}

void _bindHistory(HistoryStorage? storage, String? uid) {
  final preferences =
      uid == null ? settingsDatabase : accountPreferencesDatabase;
  final generation = currentAccountGeneration;
  _historyCaches = storage == null
      ? const {}
      : {
          for (final logical in {
            ...AccountStorage.deferredNames,
            AccountStorage.roomsInboxName,
            if (uid != null) AccountStorage.teamsCacheName,
          })
            logical: storage.scope(
                uid == null ? logical : AccountStorage.namespace(uid, logical),
                legacyMetadata:
                    AccountStorage.legacyMetadataNames.contains(logical),
                invalidations: logical == 'messages' ? preferences : null,
                isCurrent: () =>
                    generation == currentAccountGeneration &&
                    !databaseRestoreInProgress.value &&
                    !databaseRestoreNeedsRecovery),
        };
}

final chatNotificationPreferences = ChatNotificationPreferences(
  read: (key) => settingsDatabase?.get(key),
  write: (key, value) async {
    final settings = settingsDatabase;
    if (databaseRestoreInProgress.value ||
        settings == null ||
        !settings.isOpen) {
      throw StateError('Notification preferences storage is unavailable.');
    }
    await settings.put(key, value);
  },
  storeForAccount: (accountId) {
    final coordinator = accountCoordinator;
    final context = coordinator?.currentContext;
    final box = context?.account.userId == accountId
        ? context?.storage.preferences
        : coordinator == null || coordinator.legacyMode
            ? settingsDatabase
            : null;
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

int _appleAlertPublication = 0;
bool _startingAndroidAlertAccount = false;

void syncMessageAlerts({bool restoring = false}) {
  if (kIsWeb) return;
  final target = defaultTargetPlatform;
  if (target != TargetPlatform.android &&
      target != TargetPlatform.iOS &&
      !isDesktopMessageAlertTarget) {
    return;
  }
  final context = accountCoordinator?.currentContext;
  final account = restoring ||
          databaseRestoreInProgress.value ||
          databaseRestoreNeedsRecovery ||
          !identical(context?.api, activeWebexApi.value)
      ? null
      : context?.account;
  if (target == TargetPlatform.android) {
    if (_startingAndroidAlertAccount) return;
    final policy = account == null || context == null
        ? null
        : _resolvedAndroidAlertPolicy(context);
    publishAndroidAlertAccount(policy == null ? null : account, policy ?? const {});
    return;
  }
  final preferences = account == null
      ? <String, Object>{}
      : chatNotificationPreferences.accountSnapshot(account.userId);
  if (isDesktopMessageAlertTarget) {
    publishDesktopMessageAlerts(account, preferences);
    return;
  }

  final publication = ++_appleAlertPublication;
  if (account?.token == null ||
      (preferences['enabled'] == false &&
          !(preferences['rooms'] as Map? ?? const {}).containsValue(true))) {
    publishAppleMessageAlerts(null, const {});
    return;
  }

  // The native publisher checks authorization against the registered Messages
  // channel. This initialization does not request permission.
  unawaited(messageNotifications.platform.initialize().then((_) {
    if (publication == _appleAlertPublication) {
      publishAppleMessageAlerts(account, preferences);
    }
  }).catchError((Object _) {
    if (publication == _appleAlertPublication) {
      publishAppleMessageAlerts(null, const {});
    }
  }));
}

Map<String, Object>? _resolvedAndroidAlertPolicy(AccountContext context) {
  final box = context.storage.preferences;
  if (!box.isOpen) return null;
  try {
    final policy = box.get(ChatNotificationPreferences.storageKey);
    if (policy == null) return const {};
    if (policy is! Map) return null;
    final person = context.account.userId;
    if (!policy.containsKey(person)) return const {};
    final entry = policy[person];
    if (entry is! Map || entry['enabled'] is! bool) return null;
    final rooms = entry['rooms'];
    if (rooms is! Map ||
        rooms.entries.any((entry) => entry.key is! String || entry.value is! bool)) {
      return null;
    }
    return {
      'enabled': entry['enabled'] as bool,
      'rooms': Map<String, bool>.from(rooms),
    };
  } catch (_) {
    return null;
  }
}

final messageNotifications = MessageNotifications(
  platform: createNotificationPlatform(),
  onPermissionGranted: syncMessageAlerts,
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
final _legacyProfiles = LegacyAccountProfileHydrator(currentSession: () {
  final coordinator = accountCoordinator;
  final api = activeWebexApi.value;
  final settings = settingsDatabase;
  final box = currentUserDatabase;
  if (coordinator == null ||
      !coordinator.legacyMode ||
      coordinator.busy ||
      api == null ||
      settings == null ||
      box == null) {
    return null;
  }
  final generation = currentAccountGeneration;
  final state = coordinator.repository.state.toMap();
  bool current() =>
      identical(accountCoordinator, coordinator) &&
      coordinator.legacyMode &&
      coordinator.accounts.isEmpty &&
      coordinator.currentContext == null &&
      coordinator.activeUid == null &&
      identical(activeWebexApi.value, api) &&
      identical(_legacyAccountServices?.current, api) &&
      identical(settingsDatabase, settings) &&
      identical(currentUserDatabase, box) &&
      identical(legacyDatabaseBoxes['currentuser'], box) &&
      generation == currentAccountGeneration &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      const DeepCollectionEquality()
          .equals(state, coordinator.repository.state.toMap());
  return LegacyProfileSession(
      api: api,
      settings: settings,
      profileBox: box,
      isCurrent: current,
      commit: (write) => coordinator.runSnapshot(write));
});

/// Verified display metadata only; it never claims ownership of imported caches.
final ValueNotifier<Map<String, dynamic>?> legacyAccountProfile =
    _legacyProfiles.profile;
final ValueNotifier<bool> legacyProfileLoading = _legacyProfiles.loading;

/// Returns the identity verified for the currently published legacy credential.
Map<String, dynamic>? verifiedLegacyChatIdentity(WebexApis api) =>
    _legacyProfiles.verifiedChatIdentity(api);

Future<void> refreshLegacyAccountProfile() {
  _observeLegacyProfileAuthority();
  return _legacyProfiles.refresh();
}

bool _legacyProfileObserversAttached = false;
void _observeLegacyProfileAuthority() {
  if (_legacyProfileObserversAttached) return;
  _legacyProfileObserversAttached = true;
  activeWebexApi.addListener(_legacyProfiles.invalidate);
  databaseRestoreInProgress.addListener(() {
    if (databaseRestoreInProgress.value) _legacyProfiles.invalidate();
  });
  _observeMessageAlertAuthority();
}

bool _messageAlertObserversAttached = false;
void _observeMessageAlertAuthority() {
  if (_messageAlertObserversAttached) return;
  _messageAlertObserversAttached = true;
  activeWebexApi.addListener(() {
    if (activeWebexApi.value == null) syncMessageAlerts();
  });
  chatNotificationPreferences.addListener(syncMessageAlerts);
  databaseRestoreInProgress.addListener(syncMessageAlerts);
}

Future<void> Function()? databaseRestoreUiBarrier;

/// Stops in-memory session authority before a startup exit. This deliberately
/// leaves catalog credentials, databases, ownership and OAuth intent storage
/// untouched. The caller must not release the lock if shutdown fails.
Future<void> stopServicesForStartupExit() async {
  ++currentAccountGeneration;
  messageDrafts.detach();
  await messageDrafts.drain;
  _pendingLegacyConnection = null;
  _pendingLegacyAuthority = null;
  activeWebexApi.value = null;
  token = null;
  accessToken = null;
  currentUserEmail = null;
  currentRoomId = null;
  currentRoomTitle = null;
  currentRoomType = null;
  accountPreferencesDatabase = null;
  messageNotifications.discardPendingIntents();
  messageNotifications.endSession();
  final coordinator = accountCoordinator;
  await coordinator?.close();
  if (identical(accountCoordinator, coordinator)) accountCoordinator = null;
  final legacy = _legacyAccountServices;
  await legacy?.update(null);
  if (identical(_legacyAccountServices, legacy)) _legacyAccountServices = null;
  await _serviceSession.update(null);
}

Future<void> pauseServicesForDatabaseRestore(
    {WebexServiceSession? services}) async {
  ++currentAccountGeneration;
  messageDrafts.detach();
  accountPreferencesDatabase = null;
  _pendingLegacyConnection = null;
  _pendingLegacyAuthority = null;
  currentUserEmail = null;
  messageNotifications.endSession();
  activeWebexApi.value = null;
  token = null;
  accessToken = null;
  await databaseRestoreUiBarrier?.call();
  await messageDrafts.drain;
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
  await startupPhase(StartupPhase.ownership, acquireStorageOwnership);
  StartupBreadcrumbs.record(StartupBreadcrumb.writerAcquired);
  String? directory;
  await startupPhase(StartupPhase.databaseInitialization, () async {
    if (kIsWeb) {
      await Hive.initFlutter(Constants().appName);
    } else {
      directory = kReleaseMode
          ? (await getApplicationDocumentsDirectory()).path
          : (await getTemporaryDirectory()).path;
      androidStorageBudget = await androidBudgetFor(directory!);
      directory = await resolveRecoveryProfile(directory!);
      Hive.init(directory);
    }
  });

  await openStartupDatabases(directory: directory);
}

@visibleForTesting
Future<void> openStartupDatabases({
  required String? directory,
  Future<Box<dynamic>> Function()? catalogOpener,
}) async {
  legacyDatabaseBoxes.clear();
  final loading = <String, Future<Box<dynamic>>>{};
  _legacyBoxLoader = (name) => loading.putIfAbsent(
      name,
      () => startupPhase(
              name == Constants().settingsDatabaseFileName
                  ? StartupPhase.protectedSettings
                  : StartupPhase.legacyDatabase, () async {
            if (directory != null) {
              for (final suffix in const ['hive', 'hivec']) {
                final file = File('${directory}/${name.toLowerCase()}.$suffix');
                if (await file.exists()) {
                  debugPrint(
                      'WebexLite startup store=$name type=$suffix bytes=${await file.length()}');
                }
              }
            }
            debugPrint('WebexLite startup opening store=$name');
            final box = await _openLegacyStartupBox(name, directory);
            debugPrint('WebexLite startup opened store=$name');
            return box;
          }));
  _historyStorage = HistoryStorage(directory, segmentRecords: true);
  restoreControlDatabase = _protectDatabase(
      await startupPhase(StartupPhase.restoreControl, () async {
    await guardHiveOpen(directory, 'restore_control');
    return Hive.openBox<dynamic>('restore_control',
        crashRecovery: false, compactionStrategy: (_, __) => false);
  }));
  StartupBreadcrumbs.record(StartupBreadcrumb.restoreControlOpened);
  if (directory != null) {
    StartupBreadcrumbs.record(StartupBreadcrumb.checkingSettings);
    debugPrint('WebexLite startup checking settings journal');
    await startupPhase(
        StartupPhase.protectedSettings,
        () => recoverSettingsJournal(directory,
            allowRoutineCompaction: !databaseRestoreNeedsRecovery,
            requireExplicitRepair: databaseRecovery != null));
    StartupBreadcrumbs.record(StartupBreadcrumb.settingsJournalReady);
    debugPrint('WebexLite startup settings journal ready');
  }
  StartupBreadcrumbs.record(StartupBreadcrumb.openingSettings);
  settingsDatabase = await _legacyBox(Constants().settingsDatabaseFileName);
  StartupBreadcrumbs.record(StartupBreadcrumb.settingsOpened);
  settingsDatabaseFilePath = settingsDatabase?.path;
  databaseDirectory = directory == null ? null : Directory(directory);
  accountsDatabase = _protectDatabase(
      await startupPhase(StartupPhase.accountCatalog, () async {
    await guardHiveOpen(directory, 'accounts');
    return (catalogOpener ?? openAccountCatalog)();
  }));
  StartupBreadcrumbs.record(StartupBreadcrumb.accountCatalogOpened);
  await _applyStartupChatCacheRequest();
}

Future<Box<dynamic>> _openLegacyStartupBox(
    String name, String? directory) async {
  if (name != Constants().settingsDatabaseFileName) {
    await guardHiveOpen(directory, name);
    return Hive.openBox<dynamic>(name,
        crashRecovery: false, compactionStrategy: (_, __) => false);
  }
  try {
    return await Hive.openBox<dynamic>(name,
        crashRecovery: false, compactionStrategy: (_, __) => false);
  } on FormatException {
    throw const SettingsIssue(
        SettingsStep.finalHiveOpen, SettingsReason.hiveDecode);
  } on HiveError {
    throw const SettingsIssue(
        SettingsStep.finalHiveOpen, SettingsReason.hiveDecode);
  } on FileSystemException {
    throw const SettingsIssue(
        SettingsStep.finalHiveOpen, SettingsReason.storageIo);
  }
}

Future<void> initApp() async {
  WidgetsFlutterBinding.ensureInitialized();
  await startupPhase(StartupPhase.configuration, _initConfig, retrySafe: true);
  logger = await startupPhase(StartupPhase.logging,
      () => createAppLogger(debugEnabled: () => enableDebug),
      retrySafe: true);
  onDatabaseCapacityDiagnostic = (diagnostic) {
    unawaited(logger
        ?.warn(diagnostic, source: 'storage-capacity')
        .catchError((Object _) {}));
  };
  logger?.debug("start", source: 'initApp');
  await startupPhase(
      StartupPhase.environment, () => dotenv.load(fileName: '.env'),
      retrySafe: true);
  logger?.debug("dotenv loaded", source: 'initApp');
  await startupPhase(StartupPhase.databaseInitialization, _initDatabase);
  logger?.debug("database initialized", source: 'initApp');

  // Optional notification setup starts after the bootstrap's first frame and
  // does not gate local storage or the inbox. Permission still requires an
  // explicit Settings gesture.

  // Initialize theme notifier
  await startupPhase(StartupPhase.settings, () async {
    final stored = settingsDatabase?.get(Constants().appThemeSettingsKey);
    if (stored != null && stored is! String) {
      throw const FormatException('Invalid saved theme');
    }
    appThemeNotifier.value = (stored as String?) ?? Constants().systemTheme;
  });

  await startupPhase(StartupPhase.services, _initCloud);
  await startupPhase(
      StartupPhase.logging,
      () async =>
          await logger?.log('Application initialized', source: 'initApp'));
  logger?.debug("cloud initialized", source: 'initApp');
}

Future<void> _initCloud() async {}

Future<WebexApis?> initServices({WebexServiceSession? services}) async {
  tz_latest.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Kolkata'));
  databaseRecovery?.checkAccess();
  if (accountsDatabase != null) {
    await initializeAccountServices();
    databaseRecovery?.checkAccess();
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
  _observeLegacyProfileAuthority();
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
        if (_legacyBoxLoader != null) {
          for (final name in const {
            'currentuser',
            'block',
            'favorites',
          }) {
            if (!ownsSession()) throw StateError('Legacy session superseded');
            await _legacyBox(name);
          }
        }
        final api = await activeServices.prepare(saved);
        if (!ownsSession()) throw StateError('Legacy session superseded');
        _bindHistory(_historyStorage, null);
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
  unawaited(refreshLegacyAccountProfile().catchError((Object _) {}));
}

/// Wires the account authority once. Optional factories keep native vault and
/// transport dependencies out of deterministic ownership/lifecycle tests.
Future<void> initializeAccountServices({
  AccountStorage? storage,
  Future<VerifiedAccount> Function(Token)? verifyCandidate,
  WebexServiceSession Function(AccountRecord)? sessionFactory,
}) async {
  if (accountCoordinator != null) return;
  final android = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  if (android) _startingAndroidAlertAccount = true;
  var resolved = false;
  try {
    if (android) await suspendAndroidAlertStartup();
    await _initializeAccountServices(
      storage: storage,
      verifyCandidate: verifyCandidate,
      sessionFactory: sessionFactory,
      android: android,
    );
    resolved = true;
  } finally {
    if (android) {
      _startingAndroidAlertAccount = false;
      syncMessageAlerts(restoring: !resolved);
    }
  }
}

Future<void> _initializeAccountServices({
  AccountStorage? storage,
  Future<VerifiedAccount> Function(Token)? verifyCandidate,
  WebexServiceSession Function(AccountRecord)? sessionFactory,
  required bool android,
}) async {
  _observeMessageAlertAuthority();
  final catalog = accountsDatabase;
  final settings = settingsDatabase;
  if (catalog == null || settings == null) {
    throw StateError('Account storage is unavailable.');
  }
  final repository =
      AccountRepository(accountsBox: catalog, settingsBox: settings);
  final interruptedRestore = databaseRestoreNeedsRecovery;
  // Invalid durable metadata is a storage failure, not an online sign-in error.
  // Do not mount a writable empty chooser over a catalog that failed recovery.
  if (!interruptedRestore) {
    await startupPhase(StartupPhase.accountRecovery, repository.recover);
  }
  if (!interruptedRestore &&
      _legacyBoxLoader != null &&
      settings.get(Constants().tokenSettingsKey) != null) {
    await _legacyBox('currentuser');
  }
  final stores = storage ??
      AccountStorage(
        historyStorage: _historyStorage,
        openBox: kIsWeb
            ? null
            : (name) async {
                databaseRecovery?.checkAccess();
                try {
                  if (!Hive.isBoxOpen(name)) {
                    await guardHiveOpen(_historyStorage?.directory, name);
                  }
                  return _protectDatabase(await Hive.openBox<dynamic>(name,
                      crashRecovery: false,
                      compactionStrategy: (_, __) => false));
                } catch (error) {
                  reportDatabaseIoFailure(error);
                  rethrow;
                }
              },
      );
  final verify = verifyCandidate ?? _verifyAccountCandidate;
  final migration = LegacyAccountMigration(
    repository: repository,
    storage: stores,
    legacyBoxes: legacyDatabaseBoxes,
    beforePublish: () async {
      // Retire the sole legacy transport before publishing a canonical account.
      await pauseServicesForDatabaseRestore();
    },
  );
  final coordinator = AccountCoordinator(
    repository: repository,
    storage: stores,
    verifyCandidate: verify,
    sessionFactory:
        sessionFactory ?? (owner) => _accountSession(repository, owner),
    migrateLegacy: migration.run,
    captureLegacyHandoff: migration.captureHandoff,
    onContext: _publishAccountContext,
    onTransition: (busy) => databaseRestoreInProgress.value = busy,
    awaitUiDisposed: () async {
      await databaseRestoreUiBarrier?.call();
      await messageDrafts.drain;
    },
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
  final saved = repository.state.activeUid;
  final savedAccount = saved == null ? null : repository.get(saved);
  if (android) {
    final canonical = savedAccount?.token != null &&
        settings.get(Constants().tokenSettingsKey) == null;
    await prepareAndroidAlertStartup(canonical ? savedAccount : null);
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
  final api = WebexApis(
      token: candidate,
      clientId: dotenv.env['CLIENT_ID'],
      clientSecret: dotenv.env['CLIENT_SECRET']);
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
      if (item.trim().isNotEmpty) {
        email = item.trim();
        break;
      }
    }
  }
  return VerifiedAccount(
      token: api.token!,
      userId: id,
      userEmail: email,
      displayName:
          me['displayName'] is String ? me['displayName'] as String : null);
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

WebexServiceSession _accountSession(
    AccountRepository repository, AccountRecord owner) {
  if (databaseRestoreNeedsRecovery) {
    throw StateError(
        'Finish restoring local data before connecting an account.');
  }
  final binding = AccountRefreshBinding(repository, owner);
  final connectionLog = RealtimeUnavailableLog();
  WebexApis? api;
  return WebexServiceSession(
    createApi: (credential) {
      final created = createWebexRestApi(
          token: credential,
          clientId: dotenv.env['CLIENT_ID'],
          clientSecret: dotenv.env['CLIENT_SECRET'],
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
    messageDrafts.bind(
        accountUid: context.uid, box: context.storage.boxes['drafts']!);
    messageNotifications.bind(api,
        accountUid: context.uid,
        ownPersonId: context.account.userId,
        notificationEpoch: context.account.notificationEpoch);
    syncMessageAlerts();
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
    _bindHistory(accountCoordinator?.storage.historyStorage, context.uid);
    currentUserDatabase = boxes['currentuser'];
    blockDatabase = boxes['block'];
    peopleDatabase = boxes['people'];
    searchDatabase = boxes['search'];
    roomsDatabase = boxes['rooms'];
    messagesDatabase = boxes['messages'];
    meetingsDatabase = boxes['meetings'];
    callsDatabase = boxes['calls'];
    favoritesDatabase = boxes['favorites'];
    messageDrafts.bind(accountUid: context.uid, box: boxes['drafts']!);
    messageNotifications.bind(context.api,
        accountUid: context.uid,
        ownPersonId: context.account.userId,
        notificationEpoch: context.account.notificationEpoch);
  } else {
    _historyCaches = const {};
    messageDrafts.detach();
    messageNotifications.endSession();
  }
  activeWebexApi.value = api;
  syncMessageAlerts(restoring: context == null);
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
        if (cancelled ||
            accountCoordinator != null ||
            databaseRestoreNeedsRecovery ||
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
  if (accountCoordinator != null)
    return accountCoordinator!.currentContext?.api;
  if (databaseRestoreInProgress.value) return null;
  return _applyStoredToken(storedToken, services: services);
}

Future<WebexApis?> _applyStoredToken(dynamic storedToken,
    {WebexServiceSession? services}) async {
  if (databaseRestoreNeedsRecovery) return null;
  if (accountCoordinator != null)
    return accountCoordinator!.currentContext?.api;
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
