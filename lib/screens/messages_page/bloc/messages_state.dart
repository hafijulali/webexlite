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
  final String? paginationError;
  final Set<String> deletingMessageIds;
  final String? deleteError;
  final String? failedDeleteMessageId;
  final Set<String> deletedMessageIds;
  final bool isRefreshing;
  final String? refreshError;

  const MessagesLoaded({
    required this.messages,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.paginationError,
    this.deletingMessageIds = const {},
    this.deleteError,
    this.failedDeleteMessageId,
    this.deletedMessageIds = const {},
    this.isRefreshing = false,
    this.refreshError,
  });

  MessagesLoaded copyWith({
    List<Message>? messages,
    bool? hasMore,
    bool? isLoadingMore,
    String? paginationError,
    bool clearPaginationError = false,
    Set<String>? deletingMessageIds,
    String? deleteError,
    String? failedDeleteMessageId,
    bool clearDeleteError = false,
    Set<String>? deletedMessageIds,
    bool? isRefreshing,
    String? refreshError,
    bool? isSearching,
  }) {
    if (this is MessagesSearchLoaded) {
      final search = this as MessagesSearchLoaded;
      return MessagesSearchLoaded(
        query: search.query,
        messages: messages ?? this.messages,
        hasMore: hasMore ?? this.hasMore,
        isLoadingMore: isLoadingMore ?? this.isLoadingMore,
        isSearching: isSearching ?? search.isSearching,
        paginationError: clearPaginationError
            ? null
            : paginationError ?? this.paginationError,
        deletingMessageIds: deletingMessageIds ?? this.deletingMessageIds,
        deleteError: clearDeleteError ? null : deleteError ?? this.deleteError,
        failedDeleteMessageId: clearDeleteError
            ? null
            : failedDeleteMessageId ?? this.failedDeleteMessageId,
        deletedMessageIds: deletedMessageIds ?? this.deletedMessageIds,
      );
    }
    return MessagesLoaded(
      messages: messages ?? this.messages,
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      paginationError:
          clearPaginationError ? null : paginationError ?? this.paginationError,
      deletingMessageIds: deletingMessageIds ?? this.deletingMessageIds,
      deleteError: clearDeleteError ? null : deleteError ?? this.deleteError,
      failedDeleteMessageId: clearDeleteError
          ? null
          : failedDeleteMessageId ?? this.failedDeleteMessageId,
      deletedMessageIds: deletedMessageIds ?? this.deletedMessageIds,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      refreshError: refreshError,
    );
  }

  @override
  List<Object?> get props => [
        messages,
        hasMore,
        isLoadingMore,
        paginationError,
        deletingMessageIds,
        deleteError,
        failedDeleteMessageId,
        deletedMessageIds,
        isRefreshing,
        refreshError,
      ];
}

class MessagesSearchLoaded extends MessagesLoaded {
  final String query;
  final bool isSearching;
  String? get error => paginationError;
  const MessagesSearchLoaded({
    required this.query,
    required super.messages,
    this.isSearching = false,
    super.hasMore,
    super.isLoadingMore,
    super.paginationError,
    super.deletingMessageIds,
    super.deleteError,
    super.failedDeleteMessageId,
    super.deletedMessageIds,
  });
  @override
  List<Object?> get props => [...super.props, query, isSearching];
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
