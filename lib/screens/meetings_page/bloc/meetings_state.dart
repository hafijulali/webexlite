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

  const MeetingsLoaded({
    required this.meetings,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.nextLink,
    this.paginationError,
  });

  MeetingsLoaded copyWith({
    List<Meeting>? meetings,
    bool? hasMore,
    bool? isLoadingMore,
    String? nextLink,
    String? paginationError,
  }) {
    return MeetingsLoaded(
      meetings: meetings ?? this.meetings,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      nextLink: nextLink ?? this.nextLink,
      paginationError: paginationError,
    );
  }

  @override
  List<Object?> get props =>
      [meetings, hasMore, isLoadingMore, nextLink, paginationError];
}

class MeetingsError extends MeetingsState {
  final String error;

  const MeetingsError(this.error);

  @override
  List<Object?> get props => [error];
}
