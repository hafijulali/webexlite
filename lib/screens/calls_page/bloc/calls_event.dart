import 'dart:async';

import 'package:equatable/equatable.dart';

abstract class CallsEvent extends Equatable {
  const CallsEvent();

  @override
  List<Object?> get props => [];
}

class LoadCalls extends CallsEvent {
  final bool forceRefresh;
  final Completer<void>? completion;

  const LoadCalls({this.forceRefresh = false, this.completion});

  @override
  List<Object?> get props => [forceRefresh, completion];
}

class LoadMoreCalls extends CallsEvent {
  const LoadMoreCalls();
}
