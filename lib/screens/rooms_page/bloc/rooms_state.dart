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
  final String? nextLink;

  const RoomsLoaded({
    required this.rooms,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.nextLink,
  });

  RoomsLoaded copyWith({
    List<Room>? rooms,
    bool? hasMore,
    bool? isLoadingMore,
    String? nextLink,
  }) {
    return RoomsLoaded(
      rooms: rooms ?? this.rooms,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      nextLink: nextLink ?? this.nextLink,
    );
  }

  @override
  List<Object?> get props => [rooms, hasMore, isLoadingMore, nextLink];
}

class RoomsError extends RoomsState {
  final String error;

  const RoomsError(this.error);

  @override
  List<Object?> get props => [error];
}
