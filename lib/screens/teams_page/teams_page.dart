import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team;

import '../../core/services/webex_rest_transport.dart';

class TeamsPage extends StatefulWidget {
  const TeamsPage({super.key, required this.reader});

  final WebexTeamsReader? reader;

  @override
  State<TeamsPage> createState() => _TeamsPageState();
}

class _TeamsPageState extends State<TeamsPage> {
  final _search = TextEditingController();
  List<Team>? _teams;
  Future<void>? _pending;
  CancelToken? _cancel;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.reader != null) unawaited(_refresh());
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh() => _pending ??= _load(widget.reader!);

  Future<void> _load(WebexTeamsReader reader) async {
    final cancel = CancelToken();
    setState(() {
      _cancel = cancel;
      _failed = false;
    });
    List<Team>? teams;
    try {
      teams = await Future.sync(() => reader.listTeams(cancelToken: cancel));
    } catch (_) {
      // Retain the last complete list and let the user retry the request.
    }
    if (!mounted) return;
    setState(() {
      if (teams != null) _teams = teams;
      _failed = teams == null;
      _pending = null;
      _cancel = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final teams = _teams;
    final busy = _pending != null;
    return ColoredBox(
      color: scheme.surfaceContainerLow,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 8, 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'Teams',
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      letterSpacing: -.6,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Refresh teams',
                  onPressed: busy || widget.reader == null ? null : _refresh,
                  icon: const Icon(Icons.refresh_rounded, size: 20),
                ),
              ],
            ),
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
                  style: theme.textTheme.bodyMedium,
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
                      ? 'You are not a member of any teams.'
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

  Widget _teamRow(BuildContext context, Team team) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final name = _name(team);
    final description = team.description?.trim() ?? '';
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: scheme.primaryContainer,
              borderRadius: BorderRadius.circular(14),
            ),
            alignment: Alignment.center,
            child: Icon(Icons.groups_outlined, color: scheme.primary, size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Tooltip(
              message: description.isEmpty ? name : '$name\n$description',
              excludeFromSemantics: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (description.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      description,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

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
