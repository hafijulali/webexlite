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

  const MeetingsLoaded({
    required this.meetings,
    this.hasMore = true,
    this.isLoadingMore = false,
  });

  MeetingsLoaded copyWith({
    List<Meeting>? meetings,
    bool? hasMore,
    bool? isLoadingMore,
  }) {
    return MeetingsLoaded(
      meetings: meetings ?? this.meetings,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
    );
  }

  @override
  List<Object?> get props => [meetings, hasMore, isLoadingMore];
}

class MeetingsError extends MeetingsState {
  final String error;

  const MeetingsError(this.error);

  @override
  List<Object?> get props => [error];
}
