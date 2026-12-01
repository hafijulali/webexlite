import 'dart:convert';

/// Derive only an ID invalidation, never event plaintext. The known REST room
/// supplies the cluster; activity.id identifies created/edited messages.
String? mercuryMessageIdForRoom(Map<String, dynamic> frame, String roomId) {
  if (!mercuryEventAffectsRoom(frame, roomId)) return null;
  final data = frame['data'];
  if (data is! Map || data['eventType'] != 'conversation.activity') return null;
  final activity = data['activity'];
  if (activity is! Map ||
      !const ['post', 'share', 'update'].contains(activity['verb'])) {
    return null;
  }
  final id = activity['id'];
  if (id is! String || id.isEmpty) return null;
  try {
    final room =
        Uri.parse(utf8.decode(base64.decode(base64.normalize(roomId))));
    if (room.scheme != 'ciscospark' ||
        room.host.isEmpty ||
        room.pathSegments.length != 2 ||
        room.pathSegments.first != 'ROOM') {
      return null;
    }
    try {
      final message =
          Uri.parse(utf8.decode(base64.decode(base64.normalize(id))));
      if (message.scheme == 'ciscospark' &&
          message.host == room.host &&
          message.pathSegments.length == 2 &&
          message.pathSegments.first == 'MESSAGE' &&
          message.pathSegments.last.isNotEmpty) {
        return id;
      }
    } on FormatException {/* A raw UUID is also a valid Mercury ID. */}
    if (!RegExp(
            r'^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$')
        .hasMatch(id)) {
      return null;
    }
    return base64Encode(utf8.encode('ciscospark://${room.host}/MESSAGE/$id'));
  } on FormatException {
    return null;
  }
}

/// Use a Mercury event as an invalidation signal, not as plaintext content.
/// REST room IDs encode the conversation UUID used by Mercury.
bool mercuryEventAffectsRoom(Map<String, dynamic> frame, String roomId) {
  final data = frame['data'];
  if (data is! Map) return false;
  // Readiness is emitted again after reconnect. Reload authoritative REST data
  // because conversation events may have been lost while this socket was down.
  if (frame['type'] == null &&
      (data['eventType'] == 'mercury.buffer_state' ||
          data['eventType'] == 'mercury.registration_status')) {
    return true;
  }
  if (data['eventType'] != 'conversation.activity') return false;
  final activity = data['activity'];
  if (activity is! Map) return false;
  final target = activity['target'];
  if (target is! Map || target['id'] is! String) return false;
  if (target['id'] == roomId) return true;
  try {
    final decoded = utf8.decode(base64.decode(base64.normalize(roomId)));
    final uri = Uri.parse(decoded);
    return uri.scheme == 'ciscospark' &&
        uri.pathSegments.length == 2 &&
        uri.pathSegments.first == 'ROOM' &&
        uri.pathSegments.last == target['id'];
  } on FormatException {
    return false;
  }
}
