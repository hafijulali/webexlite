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
import 'screens/search_page/bloc/search_event.dart';
import 'screens/calls_page/bloc/calls_bloc.dart';
import 'core/services/local_unread.dart';
import 'core/services/background_sync.dart';
import 'init.dart' show settingsDatabase, accountPreferencesDatabase, currentAccountGeneration;

class AppShell extends StatelessWidget {
  const AppShell({super.key});

  @override
  Widget build(BuildContext context) {
    final webexApis = context.read<WebexApis?>();

    if (webexApis == null) {
      return const LoginPage();
    }

    return ChangeNotifierProvider<LocalUnread>(
      key: ValueKey((webexApis, currentAccountGeneration)),
      create: (_) => LocalUnread(api: webexApis,
          settings: accountPreferencesDatabase ?? settingsDatabase),
      child: MultiBlocProvider(
        providers: [
          RepositoryProvider.value(value: webexApis),
          BlocProvider<RoomsBloc>(
            create: (BuildContext context) =>
                RoomsBloc(webexApis: webexApis)..add(LoadRooms()),
          ),
          BlocProvider<MeetingsBloc>(
            create: (BuildContext context) =>
                MeetingsBloc(webexApis: webexApis),
          ),
          BlocProvider<SearchBloc>(
            create: (BuildContext context) => SearchBloc(webexApis: webexApis)
              ..add(const LoadRecentSearches()),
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
