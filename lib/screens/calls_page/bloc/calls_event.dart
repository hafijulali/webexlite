import 'package:equatable/equatable.dart';

abstract class CallsEvent extends Equatable {
  const CallsEvent();

  @override
  List<Object?> get props => [];
}

class LoadCalls extends CallsEvent {
  final bool forceRefresh;

  const LoadCalls({this.forceRefresh = false});

  @override
  List<Object?> get props => [forceRefresh];
}

class LoadMoreCalls extends CallsEvent {
  const LoadMoreCalls();
}
