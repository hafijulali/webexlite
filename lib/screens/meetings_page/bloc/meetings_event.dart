import 'dart:async';

import 'package:equatable/equatable.dart';

abstract class MeetingsEvent extends Equatable {
  const MeetingsEvent();

  @override
  List<Object?> get props => [];
}

class LoadMeetings extends MeetingsEvent {
  final bool forceRefresh;
  final bool onlyWhileVisible;
  final Completer<void>? completion;
  final Future<void> Function()? beforeRequest;

  const LoadMeetings(
      {this.forceRefresh = false,
      this.onlyWhileVisible = false,
      this.completion,
      this.beforeRequest});

  @override
  List<Object?> get props => [forceRefresh, onlyWhileVisible, completion];
}

class LoadMoreMeetings extends MeetingsEvent {
  const LoadMoreMeetings({this.onlyWhileVisible = false});

  final bool onlyWhileVisible;

  @override
  List<Object?> get props => [onlyWhileVisible];
}
