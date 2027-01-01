import 'dart:async';

import 'core/theme/material_compat.dart';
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
import 'core/services/automatic_database_recovery.dart';
import 'core/services/history_snapshot_pages.dart';
import 'init.dart'
    show
        accountCoordinator,
        accountPreferencesDatabase,
        accountUnreadSnapshots,
        currentAccountGeneration,
        enableFavoritesAlertPollingAfterPaint,
        databaseRestoreInProgress,
        databaseRestoreNeedsRecovery,
        roomsInboxCache,
        settingsDatabase;

class AppShell extends StatelessWidget {
  const AppShell({super.key});

  @override
  Widget build(BuildContext context) {
    final webexApis = context.read<WebexApis?>();

    if (webexApis == null) {
      return const LoginPage();
    }

    return _AccountWorkspace(
      key: ValueKey((webexApis, currentAccountGeneration)),
      api: webexApis,
    );
  }
}

class _AccountWorkspace extends StatefulWidget {
  const _AccountWorkspace({super.key, required this.api});

  final WebexApis api;

  @override
  State<_AccountWorkspace> createState() => _AccountWorkspaceState();
}

class _AccountWorkspaceState extends State<_AccountWorkspace> {
  final _firstPage = Completer<void>();
  final _generation = currentAccountGeneration;

  void _pagePainted() {
    if (!mounted ||
        _generation != currentAccountGeneration ||
        databaseRestoreInProgress.value ||
        databaseRestoreNeedsRecovery ||
        databaseRecovery?.requested == true ||
        _firstPage.isCompleted) {
      return;
    }
    accountCoordinator?.startActiveConnection(widget.api);
    _firstPage.complete();
    enableFavoritesAlertPollingAfterPaint();
  }

  @override
  void dispose() {
    // Release any room load awaiting the gate. Its bloc checks ownership
    // again when it resumes.
    if (!_firstPage.isCompleted) _firstPage.complete();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final webexApis = widget.api;
    return ChangeNotifierProvider<LocalUnread>(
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
                beforeInitialRefresh: afterHistoryFrame,
                beforeStartupRequest: () => _firstPage.future,
              );
              unawaited(rooms.initialNetworkReady.then((_) {
                if (!context.mounted ||
                    rooms.isClosed ||
                    generation != currentAccountGeneration) {
                  return;
                }
                if (inbox != null) unawaited(inbox.afterInboxPaint());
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
        child: BackgroundSyncScope(
          startAfter: _firstPage.future,
          child: HomePage(onStartupPagePainted: _pagePainted),
        ),
      ),
    );
  }
}
