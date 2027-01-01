import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart'
    show
        activeWebexApi,
        blockDatabase,
        currentAccountGeneration,
        databaseRestoreInProgress,
        databaseRestoreNeedsRecovery,
        favoritesDatabase,
        accountPreferencesDatabase,
        savedMessages,
        messageNotifications,
        accountCoordinator;
import '../../screens/rooms_page/bloc/rooms_bloc.dart';
import '../../screens/rooms_page/bloc/rooms_event.dart';
import '../../screens/rooms_page/bloc/rooms_state.dart';
import 'local_unread.dart';
import 'important_updates_interval.dart';
import 'webex_rest_transport.dart';
import 'automatic_database_recovery.dart';
import 'chat_sections.dart';
import 'mercury_events.dart';
import 'reminder_due_monitor.dart';

/// Mounted once below the account-keyed providers, never below a tab.
class BackgroundSyncScope extends StatefulWidget {
  const BackgroundSyncScope({required this.child, this.startAfter, super.key});
  final Widget child;
  final Future<void>? startAfter;
  @override
  State<BackgroundSyncScope> createState() => _BackgroundSyncScopeState();
}

class _BackgroundSyncScopeState extends State<BackgroundSyncScope>
    with WidgetsBindingObserver {
  BackgroundSync? _sync;
  ReminderDueMonitor? _reminders;
  bool _resumed = false;
  @override
  void initState() {
    super.initState();
    final generation = currentAccountGeneration;
    final startAfter = widget.startAfter;
    if (startAfter == null) {
      _start();
    } else {
      unawaited(startAfter.then((_) {
        if (mounted && generation == currentAccountGeneration) _start();
      }));
    }
    WidgetsBinding.instance.addObserver(this);
  }

  void _start() {
    final rooms = context.read<RoomsBloc>();
    final account = accountCoordinator?.currentContext;
    if (account != null) {
      final generation = currentAccountGeneration;
      _reminders = ReminderDueMonitor(
        savedMessages: () => savedMessages!,
        platform: messageNotifications.platform,
        accountUid: account.uid,
        notificationEpoch: account.account.notificationEpoch,
        isCurrent: () =>
            mounted &&
            generation == currentAccountGeneration &&
            identical(accountCoordinator?.currentContext, account),
      );
      if (WidgetsBinding.instance.lifecycleState == null ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        _reminders?.resume();
      }
    }
    _sync = BackgroundSync(
        api: context.read<WebexApis>(),
        rooms: rooms,
        unread: context.read<LocalUnread>(),
        startAfter: rooms.initialNetworkReady,
        foreground: WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed);
    if (_resumed) _sync?.resume();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _resumed = state == AppLifecycleState.resumed;
    if (_resumed) {
      _sync?.resume();
      _reminders?.resume();
    } else {
      _sync?.pauseFavorites();
      _reminders?.pause();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sync?.dispose();
    _reminders?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// One account's REST reconciliation owner. Mercury is only an invalidation
/// signal; its connection/retry/heartbeat lifecycle remains owned by the API.
class BackgroundSync {
  BackgroundSync(
      {required WebexApis api,
      required RoomsBloc rooms,
      required LocalUnread unread,
      Future<void>? startAfter,
      bool foreground = true,
      DateTime Function()? clock,
      Duration debounce = const Duration(milliseconds: 200),
      Duration reconciliationPeriod = const Duration(minutes: 2)})
      : _api = api,
        _rooms = rooms,
        _unread = unread,
        _debounce = debounce,
        _foreground = foreground,
        _clock = clock ?? DateTime.now,
        _generation = currentAccountGeneration {
    if (startAfter == null) {
      _start(reconciliationPeriod);
    } else {
      unawaited(startAfter.then((_) => _start(reconciliationPeriod)));
    }
  }

  void _start(Duration reconciliationPeriod) {
    if (!_active) return;
    _started = true;
    _favoritesChecked = _clock();
    _scheduleFavorites();
    _intervalChanges = _preferences
        ?.watch(key: importantUpdatesIntervalKey)
        .listen((_) => _scheduleFavorites());
    _events = _api.mercuryMessages.listen(_onEvent, onError: (Object _) {});
    _states = _rooms.stream.listen(_onState);
    _favorites = favoritesDatabase?.watch().listen((_) {
      if (_active) _observe();
    });
    _sections = accountPreferencesDatabase
        ?.watch(key: ChatSections.storageKey)
        .listen((_) {
      if (_active) _observe();
    });
    _observe();
    _connect();
    // A cached first page must not postpone reopen catch-up for the cache TTL.
    _startup = !_rooms.hasFreshRooms;
    if (_startup || _pending) _schedule();
    _periodic = Timer.periodic(reconciliationPeriod, (_) {
      if (!_active) {
        dispose();
        return;
      }
      _connect();
      _pending = true;
      _schedule();
    });
  }

  final WebexApis _api;
  final RoomsBloc _rooms;
  final LocalUnread _unread;
  final Duration _debounce;
  final DateTime Function() _clock;
  final _preferences = accountPreferencesDatabase;
  final _favoriteStore = favoritesDatabase;
  final _blocks = blockDatabase;
  bool _foreground;
  late DateTime _favoritesChecked;
  Timer? _favoriteTimer;
  CancelToken? _favoriteRun;
  int _favoriteOffset = 0;
  StreamSubscription<BoxEvent>? _intervalChanges;
  final int _generation;
  final _known = <String, ({String id, String? lastActivity})>{};
  final _affected = <String>{};
  Set<String> _verifying = {};
  bool _verifyAll = false;
  bool _verifyingAll = false;
  bool _pending = false;
  bool _startup = false;
  bool _refreshing = false;
  bool _connecting = false;
  bool _started = false;
  bool _disposed = false;
  Timer? _timer;
  Timer? _periodic;
  StreamSubscription<Map<String, dynamic>>? _events;
  StreamSubscription<RoomsState>? _states;
  StreamSubscription<BoxEvent>? _favorites;
  StreamSubscription<BoxEvent>? _sections;

  bool get _active =>
      !_disposed &&
      _generation == currentAccountGeneration &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      databaseRecovery?.requested != true &&
      !_rooms.isClosed;
  bool get _busy =>
      _rooms.state is RoomsLoading ||
      (_rooms.state is RoomsLoaded &&
          ((_rooms.state as RoomsLoaded).isLoadingMore ||
              (_rooms.state as RoomsLoaded).isRefreshing));

  bool get _canPollFavorites =>
      _started &&
      _active &&
      _foreground &&
      identical(_api, activeWebexApi.value) &&
      _api is WebexSearchReader &&
      identical(_preferences, accountPreferencesDatabase) &&
      identical(_favoriteStore, favoritesDatabase) &&
      identical(_blocks, blockDatabase) &&
      _preferences?.isOpen == true &&
      _blocks?.isOpen == true &&
      _favoriteStore?.isOpen == true;

  void _scheduleFavorites() {
    _favoriteTimer?.cancel();
    if (!_canPollFavorites || _favoriteRun != null) return;
    final seconds =
        importantUpdatesSeconds(_preferences!.get(importantUpdatesIntervalKey));
    final due = _favoritesChecked.add(Duration(seconds: seconds));
    _favoriteTimer = Timer(due.difference(_clock()), _pollFavorites);
  }

  void _pollFavorites() async {
    if (!_canPollFavorites || _favoriteRun != null) return;
    _favoritesChecked = _clock();
    final cancel = CancelToken();
    _favoriteRun = cancel;
    final budget = Timer(const Duration(seconds: 20), cancel.cancel);
    try {
      final token = _api.token;
      if (token == null ||
          token.accessToken.trim().isEmpty ||
          (!token.expiresIn.isAfter(_clock()) && token.refreshToken.isEmpty)) {
        return;
      }
      final favorites = importantUpdateRoomIds(_favoriteStore, _blocks);
      if (favorites.isEmpty) return;
      final offset = _favoriteOffset % favorites.length;
      final rooms = [...favorites.skip(offset), ...favorites.take(offset)];
      String? lastRequested;
      await _unread.pollFavorites(
        rooms.map((id) => _known[id] ?? (id: id, lastActivity: null)),
        cancel,
        (id) =>
            !cancel.isCancelled &&
            _canPollFavorites &&
            _favoriteStore!.containsKey(id) &&
            !_blocks!.containsKey(id),
        clock: _clock,
        onRequest: (id) => lastRequested = id,
      );
      if (lastRequested != null) {
        _favoriteOffset =
            (favorites.indexOf(lastRequested!) + 1) % favorites.length;
      }
    } finally {
      budget.cancel();
      _favoriteRun = null;
      _scheduleFavorites();
    }
  }

  void pauseFavorites() {
    _foreground = false;
    _favoriteTimer?.cancel();
    _favoriteRun?.cancel();
  }

  void _remember() {
    void rememberSaved(dynamic raw) {
      if (raw is! Map) return;
      final id = raw['id'];
      final lastActivity = raw['lastActivity'];
      if (id is String) {
        _known[id] = (
          id: id,
          lastActivity: lastActivity is String ? lastActivity : null
        );
      }
    }

    for (final section in ChatSections.capture().sections) {
      for (final raw in section.roomValues) {
        rememberSaved(raw);
      }
    }
    for (final raw in favoritesDatabase?.values ?? const <dynamic>[]) {
      rememberSaved(raw);
    }
    final state = _rooms.state;
    if (state is RoomsLoaded) {
      for (final row in state.roomRows) {
        _known[row.id] = (id: row.id, lastActivity: row.lastActivity);
      }
    }
  }

  void _observe({Set<String> force = const {}, bool all = false}) {
    if (!_active) return;
    _remember();
    final forced =
        _known.values.where((room) => all || force.contains(room.id)).toList();
    final ordinary = _known.values
        .where((room) => !all && !force.contains(room.id))
        .toList();
    if (ordinary.isNotEmpty) unawaited(_unread.observeRoomActivity(ordinary));
    if (forced.isNotEmpty) {
      unawaited(_unread.observeRoomActivity(forced, force: true));
    }
  }

  void _onEvent(Map<String, dynamic> frame) {
    if (!_active || frame['type'] != null) return;
    final data = frame['data'];
    if (data is! Map) return;
    final type = data['eventType'];
    if (type != 'conversation.activity' &&
        type != 'mercury.buffer_state' &&
        type != 'mercury.registration_status') {
      return;
    }
    _remember();
    if (type != 'conversation.activity') {
      _verifyAll = true;
    } else {
      _affected.addAll(
          _known.keys.where((id) => mercuryEventAffectsRoom(frame, id)));
    }
    _pending = true;
    _schedule();
  }

  void _onState(RoomsState state) {
    if (!_active) return;
    if (_startup && _rooms.hasFreshRooms) _startup = false;
    if (!_busy && _refreshing) {
      _refreshing = false;
      _observe(force: _verifying, all: _verifyingAll);
      _verifying = {};
      _verifyingAll = false;
    } else {
      _observe();
    }
    if (!_busy && (_pending || _startup)) _schedule();
  }

  void _schedule() {
    if (!_active || _timer != null) return;
    _timer = Timer(_debounce, () {
      _timer = null;
      if (!_active || (!_pending && !_startup) || _busy || _refreshing) return;
      _pending = false;
      _verifying = Set.of(_affected);
      _affected.clear();
      _verifyingAll = _verifyAll || _startup;
      _verifyAll = false;
      _startup = false;
      _refreshing = true;
      _rooms.add(const LoadRooms(forceRefresh: true, background: true));
    });
  }

  Future<void> _connect() async {
    if (!_active || _connecting) return;
    _connecting = true;
    try {
      await _api.connectMercury();
    } catch (_) {
      /* Retry on the next bounded tick, not a tight failure loop. */
    } finally {
      _connecting = false;
    }
  }

  void resume() {
    if (!_active) return;
    _foreground = true;
    _scheduleFavorites();
    _pending = true;
    _verifyAll = true;
    if (!_started) return;
    _connect();
    _schedule();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    pauseFavorites();
    unawaited(_intervalChanges?.cancel());
    _timer?.cancel();
    _periodic?.cancel();
    unawaited(_events?.cancel());
    unawaited(_states?.cancel());
    unawaited(_favorites?.cancel());
    unawaited(_sections?.cancel());
    _known.clear();
    _affected.clear();
    // Never disconnect the session-owned Mercury connection here.
  }
}
