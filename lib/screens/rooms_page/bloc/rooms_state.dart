import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/rooms/model.dart';

abstract class RoomsState extends Equatable {
  const RoomsState();

  @override
  List<Object?> get props => [];
}

class RoomsInitial extends RoomsState {}

class RoomsLoading extends RoomsState {}

class RoomsLoaded extends RoomsState {
  final List<Room> rooms;
  final bool hasMore;
  final bool isLoadingMore;
  final bool isRefreshing;
  final String? nextLink;
  final String? paginationError;
  final String? refreshError;

  const RoomsLoaded({
    required this.rooms,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.isRefreshing = false,
    this.nextLink,
    this.paginationError,
    this.refreshError,
  });

  RoomsLoaded copyWith({
    List<Room>? rooms,
    bool? hasMore,
    bool? isLoadingMore,
    bool? isRefreshing,
    String? nextLink,
    String? paginationError,
    String? refreshError,
  }) {
    return RoomsLoaded(
      rooms: rooms ?? this.rooms,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      nextLink: nextLink ?? this.nextLink,
      paginationError: paginationError,
      refreshError: refreshError,
    );
  }

  @override
  List<Object?> get props => [
        rooms,
        hasMore,
        isLoadingMore,
        isRefreshing,
        nextLink,
        paginationError,
        refreshError
      ];
}

class RoomsError extends RoomsState {
  final String error;

  const RoomsError(this.error);

  @override
  List<Object?> get props => [error];
}
