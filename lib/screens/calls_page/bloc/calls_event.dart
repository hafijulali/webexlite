import 'dart:async';

import 'package:equatable/equatable.dart';

abstract class CallsEvent extends Equatable {
  const CallsEvent();

  @override
  List<Object?> get props => [];
}

class LoadCalls extends CallsEvent {
  final bool forceRefresh;
  final bool onlyWhileVisible;
  final Completer<void>? completion;
  final Future<void> Function()? beforeRequest;

  const LoadCalls(
      {this.forceRefresh = false,
      this.onlyWhileVisible = false,
      this.completion,
      this.beforeRequest});

  @override
  List<Object?> get props => [forceRefresh, onlyWhileVisible, completion];
}

class LoadMoreCalls extends CallsEvent {
  const LoadMoreCalls({this.onlyWhileVisible = false});

  final bool onlyWhileVisible;

  @override
  List<Object?> get props => [onlyWhileVisible];
}
