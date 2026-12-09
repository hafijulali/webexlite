import '../../core/services/history_snapshot_pages.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/widgets/card_list_view.dart';
import 'package:packer/utils/date_time_utils.dart';
import 'package:webexapis/routes/meetings/model.dart';

import '../../core/constants/constants.dart';
import 'bloc/meetings_bloc.dart';
import 'bloc/meetings_event.dart';
import 'bloc/meetings_state.dart';
import 'meeting_info_page/meeting_info_page.dart';

class MeetingsPage extends StatefulWidget {
  final VoidCallback onGoToFirstPage;
  final bool visible;
  const MeetingsPage({
    super.key,
    required this.onGoToFirstPage,
    this.visible = true,
  });

  @override
  State<MeetingsPage> createState() => _MeetingsPageState();
}

class _MeetingsPageState extends State<MeetingsPage> {
  static const _todayAutoPageLimit = 10;
  bool _showAllMeetings = false;
  int _todayPagesRequested = 0;
  int? _snapshotRevision;
  final _scrollController = ScrollController();

  late final MeetingsBloc _bloc;

  @override
  void initState() {
    super.initState();
    _bloc = context.read<MeetingsBloc>();
    _updateVisibility();
  }

  @override
  void didUpdateWidget(MeetingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible != oldWidget.visible) {
      _updateVisibility();
    }
  }

  void _updateVisibility() {
    _bloc.setVisible(widget.visible);
    if (widget.visible) {
      _bloc.add(const LoadMeetings(
          onlyWhileVisible: true, beforeRequest: afterHistoryFrame));
    }
  }

  @override
  void dispose() {
    _bloc.setVisible(false);
    _scrollController.dispose();
    super.dispose();
  }

  void _loadMore() {
    if (widget.visible) {
      _bloc.add(const LoadMoreMeetings(onlyWhileVisible: true));
    }
  }

  void _fillViewport() {
    if (!mounted || !widget.visible) {
      return;
    }
    final state = _bloc.state;
    if (state is MeetingsLoaded &&
        state.hasMore &&
        !state.isRefreshing &&
        (_bloc.hasSavedPage || (state.isCurrentQuery && !state.isStale)) &&
        !state.isLoadingMore &&
        state.paginationError == null) {
      if (!_showAllMeetings) {
        if (_todayPagesRequested >= _todayAutoPageLimit) {
          return;
        }
        _todayPagesRequested++;
        _loadMore();
      } else if (_scrollController.hasClients &&
          _scrollController.position.extentAfter < 200) {
        _loadMore();
      }
    }
  }

  Future<void> _refresh() {
    if (!widget.visible) return Future<void>.value();
    _todayPagesRequested = 0;
    return _bloc.refresh();
  }

  List<Meeting> _getTodayMeetings(List<Meeting> meetings) {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final todayEnd = DateTime(now.year, now.month, now.day + 1);

    return meetings.where((meeting) {
      if (meeting.start == null) return false;
      return !meeting.start!.isBefore(todayStart) &&
          meeting.start!.isBefore(todayEnd);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.visible) {
      Constants().currentPageRoute = Constants().meetingsPageRoute;
    }
    final content = BlocConsumer<MeetingsBloc, MeetingsState>(
      listener: (context, state) {
        if (state is MeetingsLoading) {
          _todayPagesRequested = 0;
        } else if (state is MeetingsLoaded &&
            state.snapshotRevision != _snapshotRevision) {
          _snapshotRevision = state.snapshotRevision;
          _todayPagesRequested = 0;
        }
      },
      builder: (context, state) {
        if (state is MeetingsLoading || state is MeetingsInitial) {
          return const Center(
            child: SizedBox(
              width: 30,
              height: 30,
              child: CircularProgressIndicator(),
            ),
          );
        } else if (state is MeetingsError) {
          return _scrollablePlaceholder(
              child: Center(
            child: Card(
              margin: const EdgeInsets.all(32),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.error_outline,
                        color: Colors.red,
                        size: 32,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Error Loading Meetings',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      state.error,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.7),
                          ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    ElevatedButton.icon(
                      onPressed: _refresh,
                      icon: const Icon(Icons.refresh),
                      label: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ),
          ));
        } else if (state is MeetingsLoaded) {
          return LayoutBuilder(
              builder: (context, constraints) => Column(children: [
                    if (state.isRefreshing) const LinearProgressIndicator(),
                    if (state.isStale || state.refreshError != null)
                      ConstrainedBox(
                          constraints: BoxConstraints(
                              maxHeight: constraints.maxHeight * .4),
                          child: SingleChildScrollView(
                              child: Column(children: [
                            if (state.isStale)
                              Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Text(state.isCurrentQuery
                                      ? 'Showing saved meetings. They may be out of date.'
                                      : "Showing saved meetings from an earlier day. Refresh to check today's meetings.")),
                            if (state.refreshError != null)
                              Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Column(children: [
                                    Text(state.refreshError!),
                                    TextButton(
                                        onPressed: _refresh,
                                        child: const Text('Retry')),
                                  ])),
                          ]))),
                    Expanded(child: Builder(builder: (context) {
                      if (widget.visible) {
                        WidgetsBinding.instance
                            .addPostFrameCallback((_) => _fillViewport());
                      }
                      final todayMeetings = _getTodayMeetings(state.meetings);
                      final displayedMeetings =
                          _showAllMeetings ? state.meetings : todayMeetings;

                      if (state.meetings.isEmpty &&
                          !state.hasMore &&
                          state.isCurrentQuery) {
                        return _scrollablePlaceholder(
                            child: Stack(children: [
                          Center(
                            child: Card(
                              margin: const EdgeInsets.all(32),
                              child: InkWell(
                                onTap: widget.onGoToFirstPage,
                                borderRadius: BorderRadius.circular(12),
                                child: Padding(
                                  padding: const EdgeInsets.all(32),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.all(12),
                                        decoration: BoxDecoration(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .primary
                                              .withValues(alpha: 0.1),
                                          borderRadius:
                                              BorderRadius.circular(12),
                                        ),
                                        child: Icon(
                                          Icons.event_busy,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .primary,
                                          size: 32,
                                        ),
                                      ),
                                      const SizedBox(height: 16),
                                      Text(
                                        'No Meetings',
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleMedium
                                            ?.copyWith(
                                              fontWeight: FontWeight.w600,
                                            ),
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        'No meetings found.\nClick here to open a room.',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodyMedium
                                            ?.copyWith(
                                              color: Theme.of(context)
                                                  .colorScheme
                                                  .onSurface
                                                  .withValues(alpha: 0.7),
                                            ),
                                        textAlign: TextAlign.center,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ]));
                      }

                      return Column(
                        children: [
                          if (!_showAllMeetings)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 8),
                              child: Wrap(
                                spacing: 16,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                alignment: WrapAlignment.spaceBetween,
                                children: [
                                  Text(
                                    'Today\'s Meetings (${todayMeetings.length})',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          fontWeight: FontWeight.w600,
                                          color: todayMeetings.isNotEmpty
                                              ? Theme.of(context)
                                                  .colorScheme
                                                  .primary
                                              : null,
                                        ),
                                  ),
                                  TextButton.icon(
                                    onPressed: () {
                                      setState(() {
                                        _showAllMeetings = true;
                                      });
                                    },
                                    icon:
                                        const Icon(Icons.expand_more, size: 18),
                                    label: Text(
                                        'Show All (${state.meetings.length})'),
                                  ),
                                ],
                              ),
                            ),
                          if (_showAllMeetings)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 8),
                              child: Wrap(
                                spacing: 16,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                alignment: WrapAlignment.spaceBetween,
                                children: [
                                  Text(
                                    'All Meetings',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                  ),
                                  TextButton.icon(
                                    onPressed: () {
                                      setState(() {
                                        _showAllMeetings = false;
                                      });
                                    },
                                    icon:
                                        const Icon(Icons.expand_less, size: 18),
                                    label: Text('Show Today Only'),
                                  ),
                                ],
                              ),
                            ),
                          if (!_showAllMeetings && state.hasMore)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 8),
                              child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Text(
                                        'Some meetings may still be missing.'),
                                    if (state.paginationError == null &&
                                        (context
                                                .read<MeetingsBloc>()
                                                .hasSavedPage ||
                                            (state.isCurrentQuery &&
                                                !state.isStale)) &&
                                        !state.isRefreshing)
                                      if (state.isLoadingMore ||
                                          _todayPagesRequested <
                                              _todayAutoPageLimit) ...[
                                        const SizedBox(height: 8),
                                        const LinearProgressIndicator(
                                            semanticsLabel:
                                                'Checking remaining meetings'),
                                        const Text(
                                            'Checking remaining meetings…'),
                                      ] else
                                        TextButton(
                                            onPressed: () => setState(
                                                () => _todayPagesRequested = 0),
                                            child: const Text(
                                                'Continue loading meetings')),
                                  ]),
                            ),
                          Expanded(
                            child: displayedMeetings.isEmpty
                                ? _scrollablePlaceholder(
                                    child: Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.event_available,
                                          size: 48,
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurface
                                              .withValues(alpha: 0.4),
                                        ),
                                        const SizedBox(height: 16),
                                        Text(
                                          !state.isCurrentQuery
                                              ? 'Meetings have not been refreshed for today'
                                              : state.hasMore
                                                  ? 'No meetings found so far'
                                                  : _showAllMeetings
                                                      ? 'No Meetings'
                                                      : 'No Meetings Today',
                                          style: Theme.of(context)
                                              .textTheme
                                              .titleMedium,
                                        ),
                                        const SizedBox(height: 8),
                                        Text(
                                          state.hasMore
                                              ? 'More pages are available.'
                                              : _showAllMeetings
                                                  ? 'Click to open a room'
                                                  : 'Tap "Show All" to see all meetings',
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodyMedium
                                              ?.copyWith(
                                                color: Theme.of(context)
                                                    .colorScheme
                                                    .onSurface
                                                    .withValues(alpha: 0.6),
                                              ),
                                        ),
                                      ],
                                    ),
                                  ))
                                : PackerCardList<Meeting>(
                                    physics:
                                        const AlwaysScrollableScrollPhysics(),
                                    controller: _scrollController,
                                    items: displayedMeetings,
                                    hasMore: _showAllMeetings &&
                                        state.hasMore &&
                                        state.paginationError == null,
                                    isLoadingMore: state.isLoadingMore,
                                    onLoadMore:
                                        widget.visible ? _loadMore : null,
                                    onTap: (meeting) {
                                      Navigator.push(
                                        context,
                                        MaterialPageRoute(
                                          builder: (context) => MeetingInfoPage(
                                              meetingId: meeting.id),
                                        ),
                                      );
                                    },
                                    onLongPress: (meeting) async {
                                      await Clipboard.setData(
                                          ClipboardData(text: meeting.title));
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          const SnackBar(
                                              content:
                                                  Text('Copied to clipboard')),
                                        );
                                      }
                                    },
                                    itemBuilder: (meeting) {
                                      final timeString = formatDateRange(
                                          meeting.start, meeting.end);
                                      final isToday =
                                          todayMeetings.contains(meeting);

                                      return Row(
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.all(10),
                                            decoration: BoxDecoration(
                                              color: isToday
                                                  ? Theme.of(context)
                                                      .colorScheme
                                                      .primary
                                                      .withValues(alpha: 0.1)
                                                  : Theme.of(context)
                                                      .colorScheme
                                                      .surfaceContainerHighest,
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                            ),
                                            child: Icon(
                                              Icons.video_call,
                                              color: isToday
                                                  ? Theme.of(context)
                                                      .colorScheme
                                                      .primary
                                                  : Theme.of(context)
                                                      .colorScheme
                                                      .onSurfaceVariant,
                                              size: 24,
                                            ),
                                          ),
                                          const SizedBox(width: 16),
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Text(
                                                  meeting.title,
                                                  style: Theme.of(context)
                                                      .textTheme
                                                      .titleMedium
                                                      ?.copyWith(
                                                        fontWeight:
                                                            FontWeight.w600,
                                                      ),
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                ),
                                                const SizedBox(height: 4),
                                                Text(
                                                  timeString,
                                                  style: Theme.of(context)
                                                      .textTheme
                                                      .bodySmall
                                                      ?.copyWith(
                                                        color: Theme.of(context)
                                                            .colorScheme
                                                            .onSurface
                                                            .withValues(
                                                                alpha: 0.6),
                                                      ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          Icon(
                                            Icons.chevron_right,
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurface
                                                .withValues(alpha: 0.4),
                                          ),
                                        ],
                                      );
                                    },
                                  ),
                          ),
                          if (state.paginationError != null)
                            Padding(
                              padding: const EdgeInsets.all(8),
                              child: TextButton.icon(
                                onPressed: () {
                                  _todayPagesRequested = 0;
                                  _loadMore();
                                },
                                icon: const Icon(Icons.refresh),
                                label: const Text('Retry loading meetings'),
                              ),
                            ),
                        ],
                      );
                    })),
                  ]));
        }
        return Container();
      },
    );
    return TickerMode(
      enabled: widget.visible,
      child: RefreshIndicator(onRefresh: _refresh, child: content),
    );
  }

  Widget _scrollablePlaceholder({required Widget child}) => LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: child,
          ),
        ),
      );
}
