import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart'
    show
        currentAccountGeneration,
        favoritesDatabase,
        accountPreferencesDatabase;
import '../../screens/rooms_page/bloc/rooms_bloc.dart';
import '../../screens/rooms_page/bloc/rooms_event.dart';
import '../../screens/rooms_page/bloc/rooms_state.dart';
import 'local_unread.dart';
import 'chat_sections.dart';
import 'mercury_events.dart';

/// Mounted once below the account-keyed providers, never below a tab.
class BackgroundSyncScope extends StatefulWidget {
  const BackgroundSyncScope({required this.child, super.key});
  final Widget child;
  @override
  State<BackgroundSyncScope> createState() => _BackgroundSyncScopeState();
}

class _BackgroundSyncScopeState extends State<BackgroundSyncScope>
    with WidgetsBindingObserver {
  late final BackgroundSync _sync;
  @override
  void initState() {
    super.initState();
    _sync = BackgroundSync(
        api: context.read<WebexApis>(),
        rooms: context.read<RoomsBloc>(),
        unread: context.read<LocalUnread>());
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _sync.resume();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sync.dispose();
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
      Duration debounce = const Duration(milliseconds: 200),
      Duration reconciliationPeriod = const Duration(minutes: 2)})
      : _api = api,
        _rooms = rooms,
        _unread = unread,
        _debounce = debounce,
        _generation = currentAccountGeneration {
    _events = api.mercuryMessages.listen(_onEvent, onError: (Object _) {});
    _states = rooms.stream.listen(_onState);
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
    _startup = !rooms.hasFreshRooms;
    if (_startup) _schedule();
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
  final int _generation;
  final _known = <String, Room>{};
  final _affected = <String>{};
  Set<String> _verifying = {};
  bool _verifyAll = false;
  bool _verifyingAll = false;
  bool _pending = false;
  bool _startup = false;
  bool _refreshing = false;
  bool _connecting = false;
  bool _disposed = false;
  Timer? _timer;
  Timer? _periodic;
  StreamSubscription<Map<String, dynamic>>? _events;
  StreamSubscription<RoomsState>? _states;
  StreamSubscription<BoxEvent>? _favorites;
  StreamSubscription<BoxEvent>? _sections;

  bool get _active =>
      !_disposed && _generation == currentAccountGeneration && !_rooms.isClosed;
  bool get _busy =>
      _rooms.state is RoomsLoading ||
      (_rooms.state is RoomsLoaded &&
          ((_rooms.state as RoomsLoaded).isLoadingMore ||
              (_rooms.state as RoomsLoaded).isRefreshing));

  void _remember() {
    for (final section in ChatSections.capture().sections) {
      for (final room in section.rooms) {
        _known[room.id] = room;
      }
    }
    for (final value in favoritesDatabase?.values ?? const <dynamic>[]) {
      if (value is! Map) continue;
      try {
        final room = Room.fromJson(Map<String, dynamic>.from(value));
        _known[room.id] = room;
      } catch (_) {/* A malformed favorite does not break synchronization. */}
    }
    final state = _rooms.state;
    if (state is RoomsLoaded) {
      for (final room in state.rooms) {
        _known[room.id] = room;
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
    if (ordinary.isNotEmpty) unawaited(_unread.observeRooms(ordinary));
    if (forced.isNotEmpty) {
      unawaited(_unread.observeRooms(forced, force: true));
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
    _connect();
    _pending = true;
    _verifyAll = true;
    _schedule();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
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
