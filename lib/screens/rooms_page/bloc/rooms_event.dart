import 'package:equatable/equatable.dart';

abstract class RoomsEvent extends Equatable {
  const RoomsEvent();

  @override
  List<Object> get props => [];
}

class LoadRooms extends RoomsEvent {
  final bool forceRefresh;
  final bool background;

  const LoadRooms({this.forceRefresh = false, this.background = false});

  @override
  List<Object> get props => [forceRefresh, background];
}

class LoadMoreRooms extends RoomsEvent {
  const LoadMoreRooms();
}

class BlockRoom extends RoomsEvent {
  final String roomId;

  const BlockRoom(this.roomId);

  @override
  List<Object> get props => [roomId];
}
