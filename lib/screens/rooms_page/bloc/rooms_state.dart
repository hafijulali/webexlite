import 'package:equatable/equatable.dart';
import 'package:webexapis/routes/rooms/model.dart';

import '../../../core/services/room_inbox_cache.dart';

abstract class RoomsState extends Equatable {
  const RoomsState();

  @override
  List<Object?> get props => [];
}

class RoomsInitial extends RoomsState {}

class RoomsLoading extends RoomsState {}

/// Order and activity metadata can be used without materializing a cached room.
class InboxRoomRow {
  InboxRoomRow.live(Room room)
      : id = room.id,
        lastActivity = room.lastActivity,
        _cached = null,
        _isCurrent = null,
        _reference = InboxRoomReference.fresh(room),
        _loadSummary = null,
        _loadFull = null,
        _room = room;

  InboxRoomRow.cached(this.id, this.lastActivity, this._cached, this._isCurrent)
      : _reference = null,
        _loadSummary = null,
        _loadFull = null;

  InboxRoomRow.stored(InboxRoomReference reference, this._loadSummary,
      this._loadFull, this._isCurrent)
      : id = reference.id,
        lastActivity = reference.lastActivity,
        _reference = reference,
        _cached = null;

  final InboxRoomReference? _reference;
  final Future<Room?> Function()? _loadSummary;
  final Future<Room?> Function()? _loadFull;
  Future<Room?>? _summary;

  InboxRoomReference get reference =>
      _reference ?? InboxRoomReference(id, lastActivity, indexed: false);

  bool get needsSummary => _loadSummary != null;

  Future<Room?> loadSummary() => _summary ??= _loadSummary == null
      ? Future.value(room)
      : _loadSummary!().then(
          (result) => _isCurrent?.call() == false ? null : result,
          onError: (_) => null);

  Future<Room?> openRoom() async {
    if (_isCurrent?.call() == false) return null;
    final full = _loadFull == null ? room : await _loadFull!();
    return _isCurrent?.call() == false ? null : full;
  }

  final String id;
  final String? lastActivity;
  final Map<dynamic, dynamic>? _cached;
  final bool Function()? _isCurrent;
  Room? _room;
  bool _invalid = false;

  Room? get room {
    if (_invalid || _isCurrent?.call() == false) return null;
    if (_room != null) return _room;
    final raw = _cached;
    if (raw == null) return null;
    try {
      return _room = Room.fromJson(
          raw is Map<String, dynamic> ? raw : raw.cast<String, dynamic>());
    } catch (_) {
      _invalid = true;
      return null;
    }
  }

  Map<dynamic, dynamic>? get cacheValue =>
      _invalid ? null : _cached ?? _room?.toJson();
}

class RoomsLoaded extends RoomsState {
  final List<Room>? _rooms;
  final List<InboxRoomRow>? _roomRows;

  List<InboxRoomRow> get roomRows =>
      _roomRows ?? _rooms!.map(InboxRoomRow.live).toList(growable: false);
  List<Room> get rooms =>
      _rooms ?? _roomRows!.map((row) => row.room).whereType<Room>().toList();

  final bool hasMore;
  final bool isLoadingMore;
  final bool isRefreshing;
  final String? nextLink;
  final String? paginationError;
  final String? refreshError;

  const RoomsLoaded({
    required List<Room> rooms,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.isRefreshing = false,
    this.nextLink,
    this.paginationError,
    this.refreshError,
  })  : _rooms = rooms,
        _roomRows = null;

  const RoomsLoaded.fromRows({
    required List<InboxRoomRow> rows,
    this.hasMore = true,
    this.isLoadingMore = false,
    this.isRefreshing = false,
    this.nextLink,
    this.paginationError,
    this.refreshError,
  })  : _rooms = null,
        _roomRows = rows;

  RoomsLoaded copyWith({
    List<Room>? rooms,
    bool? hasMore,
    bool? isLoadingMore,
    bool? isRefreshing,
    String? nextLink,
    String? paginationError,
    String? refreshError,
  }) {
    return RoomsLoaded.fromRows(
      rows: rooms == null
          ? roomRows
          : rooms.map(InboxRoomRow.live).toList(growable: false),
      hasMore: hasMore ?? this.hasMore,
      isLoadingMore: isLoadingMore ?? this.isLoadingMore,
      isRefreshing: isRefreshing ?? this.isRefreshing,
      nextLink: nextLink ?? this.nextLink,
      paginationError: paginationError,
      refreshError: refreshError,
    );
  }

  @override
  List<Object?> get props => [
        _roomRows ?? _rooms,
        hasMore,
        isLoadingMore,
        isRefreshing,
        nextLink,
        paginationError,
        refreshError
      ];
}

class RoomsError extends RoomsState {
  final String error;

  const RoomsError(this.error);

  @override
  List<Object?> get props => [error];
}
