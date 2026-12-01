import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/messages/model.dart';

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

class LoadMoreSearchMessages extends MessagesEvent {
  const LoadMoreSearchMessages();
}

class DeleteMessage extends MessagesEvent {
  final String messageId;
  // Expanded replies may not belong to the currently loaded room-history page.
  final Message? message;

  const DeleteMessage(this.messageId, {this.message});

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
