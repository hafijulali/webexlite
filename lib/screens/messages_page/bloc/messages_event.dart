import 'package:equatable/equatable.dart';

abstract class MessagesEvent extends Equatable {
  const MessagesEvent();

  @override
  List<Object?> get props => [];
}

class LoadMessages extends MessagesEvent {
  final String roomId;
  final bool forceRefresh;

  const LoadMessages(this.roomId, {this.forceRefresh = false});

  @override
  List<Object?> get props => [roomId];
}

class LoadMoreMessages extends MessagesEvent {
  const LoadMoreMessages();
}

class DeleteMessage extends MessagesEvent {
  final String messageId;

  const DeleteMessage(this.messageId);

  @override
  List<Object?> get props => [messageId];
}

class SearchMessages extends MessagesEvent {
  final String roomId;
  final String query;

  const SearchMessages({required this.roomId, required this.query});

  @override
  List<Object?> get props => [roomId, query];
}
