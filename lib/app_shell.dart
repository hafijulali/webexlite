import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';

import 'screens/home_page/home_page.dart';
import 'screens/login_page/login_page.dart';
import 'screens/meetings_page/bloc/meetings_bloc.dart';
import 'screens/rooms_page/bloc/rooms_bloc.dart';
import 'screens/rooms_page/bloc/rooms_event.dart';
import 'screens/search_page/bloc/search_bloc.dart';
import 'screens/calls_page/bloc/calls_bloc.dart';
import 'core/services/local_unread.dart';
import 'core/services/background_sync.dart';
import 'init.dart'
    show
        accountCoordinator,
        accountPreferencesDatabase,
        accountUnreadSnapshots,
        currentAccountGeneration,
        roomsInboxCache,
        settingsDatabase,
        startRestoredLegacySession;

class AppShell extends StatelessWidget {
  const AppShell({super.key});

  static Future<void> _afterInboxFrame() {
    final binding = WidgetsBinding.instance;
    final painted = Completer<void>();
    binding.addPostFrameCallback((_) => painted.complete());
    binding.ensureVisualUpdate();
    return painted.future;
  }

  @override
  Widget build(BuildContext context) {
    final webexApis = context.read<WebexApis?>();

    if (webexApis == null) {
      return const LoginPage();
    }

    return ChangeNotifierProvider<LocalUnread>(
      key: ValueKey((webexApis, currentAccountGeneration)),
      create: (_) => LocalUnread(
          api: webexApis,
          settings: accountPreferencesDatabase ?? settingsDatabase,
          snapshots: accountUnreadSnapshots),
      child: MultiBlocProvider(
        providers: [
          RepositoryProvider.value(value: webexApis),
          BlocProvider<RoomsBloc>(
            create: (context) {
              final generation = currentAccountGeneration;
              final inbox = roomsInboxCache;
              final rooms = RoomsBloc(
                webexApis: webexApis,
                beforeInitialRefresh: _afterInboxFrame,
              );
              unawaited(rooms.initialNetworkReady.then((_) {
                if (!context.mounted ||
                    rooms.isClosed ||
                    generation != currentAccountGeneration) {
                  return;
                }
                if (inbox != null) unawaited(inbox.afterInboxPaint());
                startRestoredLegacySession(webexApis);
                accountCoordinator?.startActiveConnection(webexApis);
              }));
              rooms.add(const LoadRooms());
              return rooms;
            },
          ),
          BlocProvider<MeetingsBloc>(
            create: (BuildContext context) =>
                MeetingsBloc(webexApis: webexApis),
          ),
          BlocProvider<SearchBloc>(
            create: (BuildContext context) => SearchBloc(webexApis: webexApis),
          ),
          BlocProvider<CallsBloc>(
            create: (BuildContext context) => CallsBloc(webexApis: webexApis),
          ),
        ],
        child: const BackgroundSyncScope(child: HomePage()),
      ),
    );
  }
}
