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
    final teams = _teams;
    final busy = _pending != null;
    return Column(
      children: [
        AppBar(
          title: const Text('Teams'),
          automaticallyImplyLeading: false,
          actions: [
            IconButton(
              tooltip: 'Refresh teams',
              onPressed: busy || widget.reader == null ? null : _refresh,
              icon: const Icon(Icons.refresh),
            ),
          ],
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
    );
  }

  Widget _buildList(List<Team>? teams, {required bool busy}) {
    if (widget.reader == null) {
      return const Center(child: Text('Teams are unavailable.'));
    }
    if (teams == null && busy) {
      return const Center(
        child: CircularProgressIndicator(semanticsLabel: 'Loading teams'),
      );
    }
    return RefreshIndicator(
      onRefresh: _refresh,
      child: teams == null || teams.isEmpty
          ? ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              children: [
                if (teams != null)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('You are not a member of any teams.',
                        textAlign: TextAlign.center),
                  ),
              ],
            )
          : ListView.builder(
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: teams.length,
              itemBuilder: (context, index) {
                final team = teams[index];
                final name = team.name?.trim() ?? '';
                final description = team.description?.trim() ?? '';
                return ListTile(
                  title: Text(name.isEmpty ? 'Unnamed team' : name),
                  subtitle: description.isEmpty ? null : Text(description),
                );
              },
            ),
    );
  }
}
