import 'dart:convert';
import 'dart:async';

import 'package:flutter/services.dart';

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
import 'core/services/webex_service_session.dart';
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
// WARN: This `secureDatabase` object is only for compatibility reasons.
// As of 2025 there is no stable cross-paltform solution to securely store data.
// Flutter Secure Storage doesn't work well on Web, which is a deal-breaker.
// Web version of this app is hosted publicly, and needs secure way to login and access data.

final messageNotifications = MessageNotifications(
  platform: createNotificationPlatform(),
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
bool showSubtitle = settingsDatabase?.get(
  Constants().showSubtitleKey,
  defaultValue: false,
);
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
  if (kIsWeb) {
    Hive.initFlutter(Constants().appName);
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

Future<WebexApis?> initServices() async {
  final storedToken = settingsDatabase?.get(Constants().tokenSettingsKey);
  return applyStoredToken(storedToken);
}

/// Hive deletion events contain the removed value, not a null credential.
/// Honor deletion before parsing the snapshot so logout cannot replay its token.
Future<WebexApis?> applyStoredTokenChange(BoxEvent event,
        {WebexServiceSession? services}) =>
    applyStoredToken(event.deleted ? null : event.value, services: services);

/// Apply the event's exact snapshot so queued logout/login events keep order.
Future<WebexApis?> applyStoredToken(dynamic storedToken,
    {WebexServiceSession? services}) async {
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
  return api;
}

Future<void> signOutServices({WebexServiceSession? services}) async {
  // Invalidate identity synchronously, before asynchronous transport teardown.
  // Attach error handling now so failed cache deletion cannot become unhandled
  // while the socket is still disconnecting. Credential deletion still runs.
  final identityCleanup = clearCurrentAccountIdentity().catchError((Object _) {
    logger?.warn('Identity cache cleanup failed during sign-out',
        source: 'initServices');
  });
  try {
    await (services ?? _serviceSession).update(null);
  } catch (_) {
    // Transport cleanup cannot prevent local logout and credential revocation.
    logger?.warn('Real-time cleanup failed during sign-out',
        source: 'initServices');
  } finally {
    token = null;
    accessToken = null;
    // Attempt both independently: failed token storage cleanup must not leave
    // the previous identity available, and vice versa. Preserve local favorites.
    await identityCleanup;
    await settingsDatabase?.delete(Constants().tokenSettingsKey);
  }
}

final WebexServiceSession _serviceSession = WebexServiceSession(
  createApi: (initialToken) {
    late final WebexApis api;
    api = WebexApis(
      token: initialToken,
      clientId: dotenv.env['CLIENT_ID'],
      clientSecret: dotenv.env['CLIENT_SECRET'],
      onTokenRefreshed: (newToken) async {
        // An in-flight REST refresh from a signed-out instance must not log in again.
        if (!identical(_serviceSession.current, api)) return;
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
