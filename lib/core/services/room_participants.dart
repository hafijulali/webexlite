import 'package:webexapis/webexapis.dart';

class RoomParticipant {
  final String personId;
  final String name;
  final String email;
  const RoomParticipant(
      {required this.personId, required this.name, required this.email});
}

/// A room roster, never a directory search. The composer owns its short-lived
/// cache and supplies a session guard so stale pagination stops at each await.
class RoomParticipants {
  final WebexApis api;
  const RoomParticipants(this.api);

  Future<List<RoomParticipant>> load(String roomId,
      {required bool Function() isCurrent}) async {
    if (roomId.isEmpty || !isCurrent()) {
      throw StateError('Participants unavailable');
    }
    final endpoint = Uri.parse(
        '${api.apiClient.options.baseUrl.replaceFirst(RegExp(r'/+$'), '')}/memberships');
    var query = <String, dynamic>{'roomId': roomId, 'max': 100};
    final visited = <String>{};
    final people = <String, RoomParticipant>{};
    for (var page = 0; page < 100; page++) {
      if (!isCurrent()) throw StateError('Participants unavailable');
      final response = await api.apiClient
          .get('/memberships', queryParams: query)
          .timeout(const Duration(seconds: 8));
      if (!isCurrent()) throw StateError('Participants unavailable');
      final status = response.statusCode ?? 0;
      final body = response.data;
      if (status < 200 ||
          status >= 300 ||
          body is! Map ||
          body['items'] is! List) {
        throw StateError('Participants unavailable');
      }
      for (final item in body['items'] as List) {
        if (item is! Map || item['roomId'] != roomId) continue;
        final id = item['personId'];
        final name = item['personDisplayName'];
        final email = item['personEmail'];
        if (id is! String ||
            id.isEmpty ||
            id.length > 512 ||
            RegExp(r'[\s<>|]').hasMatch(id)) {
          continue;
        }
        final address = email is String ? email.trim() : '';
        final label =
            name is String && name.trim().isNotEmpty ? name.trim() : address;
        if (label.isEmpty) continue;
        people.putIfAbsent(
            id,
            () => RoomParticipant(
                personId: id,
                name: label.replaceAll(RegExp(r'[\r\n\t]'), ' '),
                email: address));
      }
      final header = response.headers.value('link');
      final link = header == null
          ? null
          : RegExp(r'<([^>]+)>;\s*rel="next"', caseSensitive: false)
              .firstMatch(header)
              ?.group(1);
      if (link == null) {
        return people.values.toList()
          ..sort((a, b) {
            final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
            return byName == 0 ? a.email.compareTo(b.email) : byName;
          });
      }
      final next = endpoint.resolve(link);
      if (next.origin != endpoint.origin ||
          next.path != endpoint.path ||
          next.userInfo.isNotEmpty ||
          next.hasFragment ||
          next.queryParametersAll['roomId']?.length != 1 ||
          next.queryParameters['roomId'] != roomId ||
          next.queryParametersAll.values.any((values) => values.length != 1) ||
          !visited.add(next.toString())) {
        throw StateError('Participants unavailable');
      }
      query = next.queryParameters;
    }
    // An explicit error is safer than silently claiming a partial roster is all.
    throw StateError('Participants unavailable');
  }
}
