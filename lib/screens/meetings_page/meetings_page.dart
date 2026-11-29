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
  const MeetingsPage({super.key, required this.onGoToFirstPage});

  @override
  State<MeetingsPage> createState() => _MeetingsPageState();
}

class _MeetingsPageState extends State<MeetingsPage> {
  bool _showAllMeetings = false;
  final _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    context.read<MeetingsBloc>().add(const LoadMeetings());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _fillViewport() {
    if (!mounted || !_showAllMeetings || !_scrollController.hasClients) return;
    final bloc = context.read<MeetingsBloc>();
    final state = bloc.state;
    if (state is MeetingsLoaded &&
        state.hasMore &&
        !state.isLoadingMore &&
        state.paginationError == null &&
        _scrollController.position.extentAfter < 200) {
      bloc.add(const LoadMoreMeetings());
    }
  }

  List<Meeting> _getTodayMeetings(List<Meeting> meetings) {
    final now = DateTime.now();
    final todayStart = DateTime(now.year, now.month, now.day);
    final todayEnd = todayStart.add(const Duration(days: 1));

    return meetings.where((meeting) {
      if (meeting.start == null) return false;
      return meeting.start!
              .isAfter(todayStart.subtract(const Duration(seconds: 1))) &&
          meeting.start!.isBefore(todayEnd);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    Constants().currentPageRoute = Constants().meetingsPageRoute;
    return BlocBuilder<MeetingsBloc, MeetingsState>(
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
          return Center(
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
                      onPressed: () {
                        context.read<MeetingsBloc>().add(
                              const LoadMeetings(forceRefresh: true),
                            );
                      },
                      icon: const Icon(Icons.refresh),
                      label: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ),
          );
        } else if (state is MeetingsLoaded) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _fillViewport());
          final todayMeetings = _getTodayMeetings(state.meetings);
          final displayedMeetings =
              _showAllMeetings ? state.meetings : todayMeetings;

          if (state.meetings.isEmpty) {
            return Center(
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
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            Icons.event_busy,
                            color: Theme.of(context).colorScheme.primary,
                            size: 32,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          'No Meetings',
                          style:
                              Theme.of(context).textTheme.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'No meetings found.\nClick here to open a room.',
                          style:
                              Theme.of(context).textTheme.bodyMedium?.copyWith(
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
            );
          }

          return Column(
            children: [
              if (!_showAllMeetings)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Wrap(
                    spacing: 16,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Text(
                        'Today\'s Meetings (${todayMeetings.length})',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                              color: todayMeetings.isNotEmpty
                                  ? Theme.of(context).colorScheme.primary
                                  : null,
                            ),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          setState(() {
                            _showAllMeetings = true;
                          });
                        },
                        icon: const Icon(Icons.expand_more, size: 18),
                        label: Text('Show All (${state.meetings.length})'),
                      ),
                    ],
                  ),
                ),
              if (_showAllMeetings)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Wrap(
                    spacing: 16,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                      Text(
                        'All Meetings',
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                      TextButton.icon(
                        onPressed: () {
                          setState(() {
                            _showAllMeetings = false;
                          });
                        },
                        icon: const Icon(Icons.expand_less, size: 18),
                        label: Text('Show Today Only'),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: displayedMeetings.isEmpty
                    ? Center(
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
                              _showAllMeetings
                                  ? 'No Meetings'
                                  : 'No Meetings Today',
                              style: Theme.of(context).textTheme.titleMedium,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _showAllMeetings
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
                      )
                    : PackerCardList<Meeting>(
                        controller: _scrollController,
                        items: displayedMeetings,
                        hasMore: _showAllMeetings &&
                            state.hasMore &&
                            state.paginationError == null,
                        isLoadingMore: state.isLoadingMore,
                        onLoadMore: () {
                          context
                              .read<MeetingsBloc>()
                              .add(const LoadMoreMeetings());
                        },
                        onTap: (meeting) {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  MeetingInfoPage(meetingId: meeting.id),
                            ),
                          );
                        },
                        onLongPress: (meeting) async {
                          await Clipboard.setData(
                              ClipboardData(text: meeting.title));
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                  content: Text('Copied to clipboard')),
                            );
                          }
                        },
                        itemBuilder: (meeting) {
                          final timeString =
                              formatDateRange(meeting.start, meeting.end);
                          final isToday = todayMeetings.contains(meeting);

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
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  Icons.video_call,
                                  color: isToday
                                      ? Theme.of(context).colorScheme.primary
                                      : Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                  size: 24,
                                ),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      meeting.title,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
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
                                                .withValues(alpha: 0.6),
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
              if (_showAllMeetings && state.paginationError != null)
                Padding(
                  padding: const EdgeInsets.all(8),
                  child: TextButton.icon(
                    onPressed: () => context
                        .read<MeetingsBloc>()
                        .add(const LoadMoreMeetings()),
                    icon: const Icon(Icons.refresh),
                    label: const Text('Retry loading meetings'),
                  ),
                ),
            ],
          );
        }
        return Container();
      },
    );
  }
}
