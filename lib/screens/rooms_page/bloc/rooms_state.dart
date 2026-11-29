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

  const RoomsLoaded({
    required this.rooms,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.isRefreshing = false,
    this.nextLink,
    this.paginationError,
  });

  RoomsLoaded copyWith({
    List<Room>? rooms,
    bool? hasMore,
    bool? isLoadingMore,
    bool? isRefreshing,
    String? nextLink,
    String? paginationError,
  }) {
    return RoomsLoaded(
      rooms: rooms ?? this.rooms,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      nextLink: nextLink ?? this.nextLink,
      paginationError: paginationError,
    );
  }

  @override
  List<Object?> get props =>
      [rooms, hasMore, isLoadingMore, isRefreshing, nextLink, paginationError];
}

class RoomsError extends RoomsState {
  final String error;

  const RoomsError(this.error);

  @override
  List<Object?> get props => [error];
}
