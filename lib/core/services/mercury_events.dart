import 'dart:convert';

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
