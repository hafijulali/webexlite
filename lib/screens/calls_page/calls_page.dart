import '../../core/services/history_snapshot_pages.dart';
import '../../core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/widgets/card_list_view.dart';
import 'package:packer/utils/date_time_utils.dart';
import 'package:webexapis/routes/calls/model.dart';

import '../../core/constants/constants.dart';
import 'bloc/calls_bloc.dart';
import 'bloc/calls_event.dart';
import 'bloc/calls_state.dart';

class CallsPage extends StatefulWidget {
  final VoidCallback onGoToFirstPage;
  final bool visible;
  final Future<void> Function() beforeRequest;
  const CallsPage({
    super.key,
    required this.onGoToFirstPage,
    this.visible = true,
    this.beforeRequest = afterHistoryFrame,
  });

  @override
  State<CallsPage> createState() => _CallsPageState();
}

class _CallsPageState extends State<CallsPage> {
  late final CallsBloc _bloc;

  @override
  void initState() {
    super.initState();
    _bloc = context.read<CallsBloc>();
    _updateVisibility();
  }

  @override
  void didUpdateWidget(CallsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible != oldWidget.visible) {
      _updateVisibility();
    }
  }

  void _updateVisibility() {
    _bloc.setVisible(widget.visible);
    if (widget.visible) {
      _bloc.add(LoadCalls(
          onlyWhileVisible: true, beforeRequest: widget.beforeRequest));
    }
  }

  @override
  void dispose() {
    _bloc.setVisible(false);
    super.dispose();
  }

  void _loadMore() {
    if (widget.visible) _bloc.add(const LoadMoreCalls(onlyWhileVisible: true));
  }

  Future<void> _refresh() =>
      widget.visible ? _bloc.refresh() : Future<void>.value();

  @override
  Widget build(BuildContext context) {
    if (widget.visible) {
      Constants().currentPageRoute = Constants().callsPageRoute;
    }
    final content = BlocBuilder<CallsBloc, CallsState>(
      builder: (context, state) {
        if (state is CallsLoading || state is CallsInitial) {
          return const Center(
            child: SizedBox(
              width: 30,
              height: 30,
              child: CircularProgressIndicator(),
            ),
          );
        } else if (state is CallsError) {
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
                        state.title,
                        style:
                            Theme.of(context).textTheme.titleMedium?.copyWith(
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
                        label: Text(state.retryLabel),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        } else if (state is CallsLoaded) {
          return LayoutBuilder(
              builder: (context, constraints) => Column(children: [
                    if (state.isRefreshing) const LinearProgressIndicator(),
                    if (state.isStale ||
                        state.refreshError != null ||
                        state.paginationError != null)
                      ConstrainedBox(
                          constraints: BoxConstraints(
                              maxHeight: constraints.maxHeight * .4),
                          child: SingleChildScrollView(
                              child: Column(children: [
                            if (state.isStale)
                              const Padding(
                                  padding: EdgeInsets.all(8),
                                  child: Text(
                                      'Showing saved call history. It may be out of date.')),
                            if (state.paginationError != null)
                              TextButton(
                                onPressed: _loadMore,
                                child: const Text('Retry saved calls'),
                              ),
                            if (state.refreshError != null)
                              Padding(
                                  padding: const EdgeInsets.all(8),
                                  child: Column(children: [
                                    Text(state.refreshError!),
                                    TextButton(
                                        onPressed: _refresh,
                                        child: Text(state.refreshRetryLabel)),
                                  ])),
                          ]))),
                    Expanded(child: Builder(builder: (context) {
                      if (state.calls.isEmpty) {
                        return _scrollablePlaceholder(
                            child: Center(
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
                                        Icons.call,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary,
                                        size: 32,
                                      ),
                                    ),
                                    const SizedBox(height: 16),
                                    Text(
                                      'No recent calls',
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium
                                          ?.copyWith(
                                            fontWeight: FontWeight.w600,
                                          ),
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      'No recent Webex Calling history was returned.',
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
                        ));
                      }

                      return PackerCardList<Call>(
                        physics: const AlwaysScrollableScrollPhysics(),
                        items: state.calls,
                        hasMore: state.hasMore &&
                            state.paginationError == null &&
                            !state.isRefreshing,
                        isLoadingMore: state.isLoadingMore,
                        onLoadMore: widget.visible ? _loadMore : null,
                        itemBuilder: (call) {
                          final timeString = formatDateTime(call.created);
                          final party = call.privacyEnabled
                              ? 'Private caller'
                              : call.name?.trim().isNotEmpty == true
                                  ? call.name!
                                  : call.number?.trim().isNotEmpty == true
                                      ? call.number!
                                      : call.personEmail ?? 'Unknown caller';
                          final kind = switch (call.type) {
                            'placed' => 'Outgoing call',
                            'received' => 'Incoming call',
                            'missed' => 'Missed call',
                            _ => call.status ?? 'Call',
                          };

                          return Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(10),
                                decoration: BoxDecoration(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .primary
                                      .withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  call.type == 'missed'
                                      ? Icons.call_missed
                                      : call.direction == 'inbound'
                                          ? Icons.call_received
                                          : Icons.call_made,
                                  color: call.type == 'missed'
                                      ? Theme.of(context).colorScheme.error
                                      : Theme.of(context).colorScheme.primary,
                                  size: 24,
                                ),
                              ),
                              const SizedBox(width: 16),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      party,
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
                                    if (!call.privacyEnabled &&
                                        call.number?.isNotEmpty == true &&
                                        call.number != party)
                                      Text(call.number!,
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall),
                                    Text(
                                      kind,
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurface
                                                .withValues(alpha: 0.7),
                                          ),
                                    ),
                                    Text(timeString,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall),
                                  ],
                                ),
                              ),
                            ],
                          );
                        },
                      );
                    })),
                  ]));
        }

        return const SizedBox.shrink();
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
