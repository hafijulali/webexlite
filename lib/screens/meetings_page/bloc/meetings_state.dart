import 'package:webexapis/routes/meetings/model.dart';
import 'package:equatable/equatable.dart';

abstract class MeetingsState extends Equatable {
  const MeetingsState();

  @override
  List<Object?> get props => [];
}

class MeetingsInitial extends MeetingsState {}

class MeetingsLoading extends MeetingsState {}

class MeetingsLoaded extends MeetingsState {
  final List<Meeting> meetings;
  final bool hasMore;
  final bool isLoadingMore;
  final String? nextLink;
  final String? paginationError;
  final bool isRefreshing;
  final bool isStale;
  final bool isCurrentQuery;
  final String? refreshError;
  final int snapshotRevision;

  const MeetingsLoaded({
    required this.meetings,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.nextLink,
    this.paginationError,
    this.isRefreshing = false,
    this.isStale = false,
    this.isCurrentQuery = true,
    this.refreshError,
    this.snapshotRevision = 0,
  });

  MeetingsLoaded copyWith({
    List<Meeting>? meetings,
    bool? hasMore,
    bool? isLoadingMore,
    String? nextLink,
    String? paginationError,
    bool? isRefreshing,
    bool? isStale,
    bool? isCurrentQuery,
    String? refreshError,
    bool clearNextLink = false,
  }) {
    return MeetingsLoaded(
      meetings: meetings ?? this.meetings,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      nextLink: clearNextLink ? null : nextLink ?? this.nextLink,
      paginationError: paginationError,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      isStale: isStale ?? this.isStale,
      isCurrentQuery: isCurrentQuery ?? this.isCurrentQuery,
      refreshError: refreshError,
      snapshotRevision: snapshotRevision,
    );
  }

  @override
  List<Object?> get props => [
        meetings,
        hasMore,
        isLoadingMore,
        nextLink,
        paginationError,
        isRefreshing,
        isStale,
        isCurrentQuery,
        refreshError,
        snapshotRevision
      ];
}

class MeetingsError extends MeetingsState {
  final String error;

  const MeetingsError(this.error);

  @override
  List<Object?> get props => [error];
}
