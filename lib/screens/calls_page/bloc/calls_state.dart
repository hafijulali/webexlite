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

  const CallsLoaded({
    required this.calls,
    this.hasMore = true,
    this.isLoadingMore = false,
  });

  CallsLoaded copyWith({
    List<Call>? calls,
    bool? hasMore,
    bool? isLoadingMore,
  }) {
    return CallsLoaded(
      calls: calls ?? this.calls,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
    );
  }

  @override
  List<Object?> get props => [calls, hasMore, isLoadingMore];
}

class CallsError extends CallsState {
  final String error;

  const CallsError(this.error);

  @override
  List<Object?> get props => [error];
}
