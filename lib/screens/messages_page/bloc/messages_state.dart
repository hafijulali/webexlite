import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/messages/model.dart';

abstract class MessagesState extends Equatable {
  const MessagesState();

  @override
  List<Object?> get props => [];
}

class MessagesInitial extends MessagesState {}

class MessagesLoading extends MessagesState {}

class MessagesLoaded extends MessagesState {
  final List<Message> messages;
  final bool hasMore;
  final bool isLoadingMore;

  const MessagesLoaded({
    required this.messages,
    this.hasMore = true,
    this.isLoadingMore = false,
  });

  MessagesLoaded copyWith({
    List<Message>? messages,
    bool? hasMore,
    bool? isLoadingMore,
  }) {
    return MessagesLoaded(
      messages: messages ?? this.messages,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
    );
  }

  @override
  List<Object?> get props => [messages, hasMore, isLoadingMore];
}

class MessagesError extends MessagesState {
  final String error;

  const MessagesError(this.error);

  @override
  List<Object?> get props => [error];
}

class MessagesSearching extends MessagesState {
  final String query;

  const MessagesSearching(this.query);

  @override
  List<Object?> get props => [query];
}
