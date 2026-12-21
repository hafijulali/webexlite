import 'dart:async';

import 'package:equatable/equatable.dart';

abstract class RoomsEvent extends Equatable {
  const RoomsEvent();

  @override
  List<Object> get props => [];
}

class LoadRooms extends RoomsEvent {
  final bool forceRefresh;
  final bool background;
  final Completer<void>? completion;

  const LoadRooms({
    this.forceRefresh = false,
    this.background = false,
    this.completion,
  });

  @override
  List<Object> get props => [
        forceRefresh,
        background,
        if (completion != null) completion!,
      ];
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
