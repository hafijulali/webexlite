import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:packer/widgets/scaffold_key.dart';
import 'package:webexapis/webexapis.dart';
import 'package:provider/provider.dart';

import 'app_shell.dart';
import 'init.dart';
import 'screens/login_page/login_page.dart';
import 'core/constants/constants.dart';
import 'core/theme/app_theme.dart';
import 'custom/widgets/staged_session_transfer.dart';

Future<void> configureContextMenus() async {
  if (kIsWeb) await BrowserContextMenu.disableContextMenu();
}

Future<dynamic> main() async {
  await initApp();
  await configureContextMenus();
  final initialWebexApis = await initServices();

  logger?.debug(
      'before runApp - settingsDatabase is null: ${settingsDatabase == null}',
      source: 'main');
  runApp(
    StreamBuilder<WebexApis?>(
      initialData: initialWebexApis,
      stream: settingsDatabase
              ?.watch(key: Constants().tokenSettingsKey)
              .asyncExpand((event) async* {
            logger?.debug(
                'StreamBuilder - event received: ${!event.deleted && event.value != null ? "token changed" : "token removed"}',
                source: 'main');
            yield await applyStoredTokenChange(event);
          }) ??
          Stream.value(
              null), // Provide a default stream if settingsDatabase is null
      builder: (context, snapshot) {
        final currentWebexApis = snapshot.data;
        logger?.debug(
            'StreamBuilder builder - snapshot.hasData: ${snapshot.hasData}, currentWebexApis: $currentWebexApis',
            source: 'main');

        if (currentWebexApis != null) {
          return Provider<WebexApis?>.value(
            value: currentWebexApis,
            child: const MyApp(),
          );
        } else {
          return ValueListenableBuilder<String>(
            valueListenable: appThemeNotifier,
            builder: (context, setting, _) => MaterialApp(
              debugShowCheckedModeBanner: false,
              scaffoldMessengerKey: rootScaffoldMessengerKey,
              home: const LoginPage(),
              theme: AppTheme.lightFor(setting),
              darkTheme: AppTheme.darkFor(setting),
              themeMode: AppTheme.modeFor(setting),
            ),
          );
        }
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
          debugShowCheckedModeBanner: false,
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
