import '../../custom/widgets/workspace_list.dart';
import 'dart:async';

import 'package:dio/dio.dart';
import '../../core/theme/material_compat.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team;

import '../../core/services/webex_rest_transport.dart';
import '../../core/services/app_logging.dart';
import '../../core/services/teams_cache.dart';
import '../../core/services/automatic_database_recovery.dart';
import '../../core/services/history_snapshot_pages.dart';
import '../../init.dart'
    show
        currentAccountGeneration,
        databaseRestoreInProgress,
        databaseRestoreNeedsRecovery;

class TeamsPage extends StatefulWidget {
  const TeamsPage({
    super.key,
    required this.reader,
    this.cache,
    this.beforeRequest = afterHistoryFrame,
    this.visible = true,
  });

  final WebexTeamsReader? reader;
  final TeamsCache? cache;
  final Future<void> Function() beforeRequest;
  final bool visible;

  @override
  State<TeamsPage> createState() => _TeamsPageState();
}

class _TeamsPageState extends State<TeamsPage> {
  final _search = TextEditingController();
  List<Team>? _teams;
  Future<void>? _pending;
  CancelToken? _cancel;
  bool _failed = false;
  bool _startupFinished = false;
  final _generation = currentAccountGeneration;

  void _startIfVisible() {
    if (!widget.visible || _startupFinished) return;
    if (widget.reader == null) {
      unawaited(widget.beforeRequest());
    } else {
      unawaited(_refresh(initial: true));
    }
  }

  @override
  void initState() {
    super.initState();
    _startIfVisible();
  }

  @override
  void didUpdateWidget(TeamsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && !oldWidget.visible) _startIfVisible();
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh({bool initial = false}) => _pending ??=
      Future.microtask(() => _load(widget.reader!, initial: initial));

  Future<void> _load(WebexTeamsReader reader, {required bool initial}) async {
    if (!mounted) return;
    final cancel = CancelToken();
    final cache = widget.cache;
    bool current() =>
        mounted &&
        !cancel.isCancelled &&
        _generation == currentAccountGeneration &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery &&
        databaseRecovery?.requested != true &&
        identical(widget.reader, reader) &&
        identical(widget.cache?.history, cache?.history);
    setState(() {
      _cancel = cancel;
      _failed = false;
    });
    try {
      if (!current()) return;
      var refresh = !initial;
      if (initial) {
        final head =
            await cache?.readFirstPage().catchError((Object _) => null);
        if (!current() || !widget.visible) return;
        setState(() => _teams = head?.teams ?? const []);
        await widget.beforeRequest();
        if (!current() || !widget.visible) return;
        _startupFinished = true;
        if (head != null) {
          refresh = true;
          logAppDebug(AppDebugEvent.teamsCache, AppDebugOutcome.hit);
          // The remaining rows support the existing full-list search after
          // the first cached page has painted.
          final saved = await cache?.read().catchError((Object _) => null);
          if (!current()) return;
          if (saved != null) {
            setState(() => _teams = saved.teams);
            if (cache!.isFresh(saved.fetchedAt, now: DateTime.now())) return;
          }
        }
        if (!widget.visible) {
          _startupFinished = false;
          return;
        }
      }
      logAppDebug(AppDebugEvent.teamsCache,
          refresh ? AppDebugOutcome.refresh : AppDebugOutcome.fetch);
      final teams = await reader.listTeams(cancelToken: cancel);
      if (!current()) return;
      setState(() => _teams = teams);
      try {
        await cache?.write(teams, isCurrent: current);
      } catch (_) {
        // A bounded cache can reject a write; the live result is still valid.
      }
    } catch (_) {
      if (current()) setState(() => _failed = true);
    } finally {
      if (current()) {
        setState(() {
          _pending = null;
          _cancel = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final teams = _teams;
    final busy = _pending != null;
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          WorkspaceListHeader(
            title: 'Teams',
            refreshLabel: 'Refresh teams',
            onRefresh: busy || widget.reader == null ? null : _refresh,
          ),
          if (teams != null && teams.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: SizedBox(
                height: 50,
                child: TextField(
                  controller: _search,
                  onChanged: (_) => setState(() {}),
                  textAlignVertical: TextAlignVertical.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                  decoration: InputDecoration(
                    hintText: 'Find a team',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    suffixIcon: _search.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            onPressed: () => setState(_search.clear),
                            icon: const Icon(Icons.clear, size: 18),
                          ),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 14,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide(color: scheme.outlineVariant),
                    ),
                  ),
                ),
              ),
            ),
          if (busy && teams != null)
            const LinearProgressIndicator(semanticsLabel: 'Refreshing teams'),
          if (_failed)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      liveRegion: true,
                      child: const Text('Could not load teams.'),
                    ),
                  ),
                  TextButton(onPressed: _refresh, child: const Text('Retry')),
                ],
              ),
            ),
          Expanded(child: _buildList(teams, busy: busy)),
        ],
      ),
    );
  }

  Widget _buildList(List<Team>? teams, {required bool busy}) {
    if (widget.reader == null) {
      return _empty('Teams are unavailable.');
    }
    if (teams == null && busy) {
      return const Center(
        child: SizedBox.square(
          dimension: 28,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            semanticsLabel: 'Loading teams',
          ),
        ),
      );
    }

    final query = _search.text.trim().toLowerCase();
    final visible = teams
            ?.where(
              (team) =>
                  _name(team).toLowerCase().contains(query) ||
                  (team.description?.toLowerCase().contains(query) ?? false),
            )
            .toList(growable: false) ??
        const <Team>[];
    return RefreshIndicator(
      onRefresh: _refresh,
      child: visible.isEmpty
          ? _empty(
              teams == null
                  ? null
                  : teams.isEmpty
                      ? (busy ? null : 'You are not a member of any teams.')
                      : 'No teams match your search.',
            )
          : ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
              itemCount: visible.length,
              itemBuilder: (context, index) =>
                  _teamRow(context, visible[index]),
            ),
    );
  }

  String _name(Team team) {
    final name = team.name?.trim() ?? '';
    return name.isEmpty ? 'Unnamed team' : name;
  }

  Widget _teamRow(BuildContext context, Team team) => WorkspaceListRow(
        icon: Icons.groups_outlined,
        title: _name(team),
        subtitle: team.description?.trim() ?? '',
      );

  Widget _empty(String? message) => CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: message == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.all(24),
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.groups_outlined,
                            size: 32,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(height: 14),
                          Text(
                            message,
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ],
                      ),
                    ),
                  ),
          ),
        ],
      );
}
