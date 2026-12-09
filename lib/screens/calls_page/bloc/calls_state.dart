import 'package:webexapis/routes/calls/model.dart';
import 'package:equatable/equatable.dart';

abstract class CallsState extends Equatable {
  const CallsState();

  @override
  List<Object?> get props => [];
}

class CallsInitial extends CallsState {}

class CallsLoading extends CallsState {}

class CallsLoaded extends CallsState {
  final List<Call> calls;
  final bool hasMore;
  final bool isLoadingMore;
  final bool isRefreshing;
  final bool isStale;
  final String? refreshError;
  final String? paginationError;
  final String refreshRetryLabel;

  const CallsLoaded({
    required this.calls,
    this.hasMore = false,
    this.isLoadingMore = false,
    this.isRefreshing = false,
    this.isStale = false,
    this.refreshError,
    this.paginationError,
    this.refreshRetryLabel = 'Retry',
  });

  CallsLoaded copyWith({
    List<Call>? calls,
    bool? hasMore,
    bool? isLoadingMore,
    bool? isRefreshing,
    bool? isStale,
    String? refreshError,
    String? paginationError,
    String refreshRetryLabel = 'Retry',
  }) {
    return CallsLoaded(
      calls: calls ?? this.calls,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      isStale: isStale ?? this.isStale,
      refreshError: refreshError,
      paginationError: paginationError,
      refreshRetryLabel: refreshRetryLabel,
    );
  }

  @override
  List<Object?> get props => [
        calls,
        hasMore,
        isLoadingMore,
        isRefreshing,
        isStale,
        refreshError,
        paginationError,
        refreshRetryLabel
      ];
}

class CallsError extends CallsState {
  final String error;
  final String title;
  final String retryLabel;

  const CallsError(this.error,
      {this.title = 'Error Loading Calls', this.retryLabel = 'Retry'});

  @override
  List<Object?> get props => [error, title, retryLabel];
}
