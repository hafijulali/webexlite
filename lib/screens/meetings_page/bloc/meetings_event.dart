import 'dart:async';

import 'package:equatable/equatable.dart';

abstract class MeetingsEvent extends Equatable {
  const MeetingsEvent();

  @override
  List<Object?> get props => [];
}

class LoadMeetings extends MeetingsEvent {
  final bool forceRefresh;
  final Completer<void>? completion;

  const LoadMeetings({this.forceRefresh = false, this.completion});

  @override
  List<Object?> get props => [forceRefresh, completion];
}

class LoadMoreMeetings extends MeetingsEvent {
  const LoadMoreMeetings();
}
