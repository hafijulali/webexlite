import 'package:built_collection/built_collection.dart';
import 'package:dio/dio.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show
        CreateAMessageRequest,
        ListMessage,
        ListMessageCollectionResponse,
        ListRoomsSortByParameter,
        MembershipCollectionResponse,
        Person,
        PersonCollectionResponse,
        PersonStatus,
        Room,
        RoomCollectionResponse,
        RoomType,
        Team,
        TeamCollectionResponse;
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'preferences_sync.dart';
import 'package:webexapis/realtime/mercury_client.dart';

import 'webex_rest_diagnostics.dart';
import 'app_login_secret.dart';
import 'webex_rest_transport_stub.dart'
    if (dart.library.io) 'webex_rest_transport_native.dart' as platform;

/// One REST pool per signed-in API, never shared with OAuth or attachments.
Dio createWebexRestDio(
    {HttpClientAdapter? adapter, bool logDiagnostics = true}) {
  final dio = Dio(BaseOptions(
    baseUrl: 'https://webexapis.com/v1',
    contentType: Headers.jsonContentType,
    responseType: ResponseType.json,
    followRedirects: true,
    preserveHeaderCase: true,
    connectTimeout: const Duration(seconds: 15),
    sendTimeout: const Duration(seconds: 30),
    receiveTimeout: const Duration(seconds: 30),
  ));
  dio.httpClientAdapter = adapter ?? platform.createWebexRestAdapter();
  if (logDiagnostics) attachWebexRestDiagnostics(dio);
  return dio;
}

WebexApis createWebexRestApi({
  required Token token,
  String? clientId,
  String? clientSecret,
  AppLoginSecret? appLoginSecret,
  Function(Token)? onTokenRefreshed,
  Dio? dio,
  MercuryClient Function(WebexApis)? mercuryClientFactory,
}) =>
    _OwnedRestApi(
      dio ?? createWebexRestDio(),
      token: token,
      clientId: clientId,
      clientSecret: clientSecret,
      appLoginSecret: appLoginSecret,
      onTokenRefreshed: onTokenRefreshed,
      mercuryClientFactory: mercuryClientFactory,
    );

abstract interface class WebexTeamsReader {
  Future<List<Team>> listTeams({CancelToken? cancelToken});
}

abstract interface class WebexRoomStatusReader {
  Future<bool?> readAnnouncementMode(String roomId, CancelToken cancelToken);

  Future<PersonStatus?> readDirectPresence(String roomId, String selfId,
      CancelToken cancelToken, bool Function() isCurrent);
}

abstract interface class WebexDirectProfileReader {
  Future<Person?> readDirectProfile(String roomId, String selfId,
      CancelToken cancelToken, bool Function() isCurrent);
}

typedef WebexSearchPage = ({List<Map<String, dynamic>> rows, Uri? next});

abstract interface class WebexSearchReader {
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken});
}

abstract interface class WebexMentionReader {
  Future<Map<String, dynamic>?> latestMention(
      String roomId, CancelToken cancelToken);
}

abstract interface class WebexNotificationLabelReader {
  Future<String?> notificationSender(String id, {CancelToken? cancelToken});
  Future<String?> notificationRoom(String id, {CancelToken? cancelToken});
}

abstract interface class WebexPreferenceSpaceValidator {
  Future<bool> validatePreferenceSpace(String roomId, String ownerId);
  Future<List<PreferenceSyncMessage>> readPreferenceSyncMessages(
      String roomId, String ownerId);
  Future<void> appendPreferenceSyncMessage(String roomId, String text);
}

class _OwnedRestApi extends WebexApis
    implements
        WebexTeamsReader,
        WebexSearchReader,
        WebexMentionReader,
        WebexRoomStatusReader,
        WebexDirectProfileReader,
        WebexPreferenceSpaceValidator,
        WebexNotificationLabelReader {
  late final _labels = _WebexCollectionReader(_rest);

  @override
  Future<String?> notificationSender(String id, {CancelToken? cancelToken}) =>
      _labels.notificationSender(id, cancelToken: cancelToken);

  @override
  Future<String?> notificationRoom(String id, {CancelToken? cancelToken}) =>
      _labels.notificationRoom(id, cancelToken: cancelToken);

  static const _noRedirectRequest = 'webexlite.noRedirectRequest';
  static const _messageSearchRequest = 'webexlite.messageSearchRequest';
  static final _linkTarget = RegExp(r'[ \t,]*<([^>]*)>');
  static final _linkParameter = RegExp(
    r'[ \t]*;[ \t]*([^\s=;,"]+)'
    r'(?:[ \t]*=[ \t]*(?:"((?:\\.|[^"\\])*)"|([^\s;,"]+)))?',
  );
  static final _linkEnd = RegExp(r'[ \t]*(?:,|$)');
  static final _quotedPair = RegExp(r'\\(.)');
  static final _nextRelation =
      RegExp(r'(?:^|[ \t])next(?:[ \t]|$)', caseSensitive: false);
  // Match the raw URL before Uri parsing can normalize the path or user info.
  static final _teamsPageUrl =
      RegExp(r'^https://webexapis\.com(?::443)?/v1/teams(?:\?[^\s#]*)?$');

  final Dio _rest;
  final AppLoginSecret? _appLoginSecret;

  _OwnedRestApi(this._rest,
      {required super.token,
      super.clientId,
      super.clientSecret,
      AppLoginSecret? appLoginSecret,
      super.onTokenRefreshed,
      super.mercuryClientFactory})
      : _appLoginSecret = appLoginSecret,
        super(customApiClient: DioApiClient(dio: _rest)) {
    _rest.interceptors.add(InterceptorsWrapper(
      onRequest: (request, handler) {
        if (request.extra[_noRedirectRequest] == true) {
          request.followRedirects = false;
        }
        handler.next(request);
      },
      onResponse: (response, handler) {
        final data = response.data;
        if (response.statusCode == 200 &&
            response.requestOptions.extra[_messageSearchRequest] == true &&
            data is Map &&
            data['items'] is List) {
          response.data = {
            ...data,
            'items': (data['items'] as List).map(_withoutSearchCards).toList(),
          };
        }
        handler.next(response);
      },
      onError: (error, handler) => handler.next(_redactRefreshError(error)),
    ));
  }

  static Object? _withoutSearchCards(Object? row) {
    if (row is! Map || row['attachments'] is! List) return row;

    // Global search uses text fields. The generated attachment model expects a
    // File in content, so an Adaptive Card can otherwise reject the whole page.
    final attachments = row['attachments'] as List;
    final remaining = attachments.where((attachment) {
      if (attachment is! Map ||
          attachment['contentType'] !=
              'application/vnd.microsoft.card.adaptive') {
        return true;
      }
      final content = attachment['content'];
      return content is! Map || content['type'] != 'AdaptiveCard';
    }).toList();
    return remaining.length == attachments.length
        ? row
        : {...row, 'attachments': remaining};
  }

  @override
  String? get clientSecret {
    final secret = _appLoginSecret;
    return secret == null ? super.clientSecret : secret.value;
  }

  @override
  Future<String?> getValidAccessToken({bool forceRefresh = false}) async {
    try {
      return await super.getValidAccessToken(forceRefresh: forceRefresh);
    } on DioException catch (error) {
      throw _redactRefreshError(error);
    }
  }

  DioException _redactRefreshError(DioException error) {
    final secret = _appLoginSecret;
    if (secret == null ||
        error.requestOptions.uri.pathSegments.lastOrNull != 'access_token') {
      return error;
    }
    final status = error.response?.statusCode;
    if (status == 400 || status == 401 || status == 403) {
      secret.clear();
    }
    final request = RequestOptions(path: '/access_token', method: 'POST');
    return DioException(
      requestOptions: request,
      response: status == null
          ? null
          : Response(requestOptions: request, statusCode: status),
      type: error.type,
      message: 'App Login token refresh failed',
    );
  }

  late final _roomStatusMessaging =
      WebexMessagingGenerated(dio: _rest, interceptors: const []);

  @override
  Future<bool?> readAnnouncementMode(
      String roomId, CancelToken cancelToken) async {
    final result = await _roomStatusMessaging.getRoomsApi().getRoomDetails(
      roomId: roomId,
      cancelToken: cancelToken,
      extra: const {_noRedirectRequest: true},
    );
    final room = result.data;
    return !result.isRedirect &&
            room?.id == roomId &&
            room?.type == RoomType.group
        ? room?.isAnnouncementOnly
        : null;
  }

  @override
  Future<bool> validatePreferenceSpace(String roomId, String ownerId) async {
    final response = await _roomStatusMessaging
        .getMembershipsApi()
        .listMemberships(
            roomId: roomId, extra: const {_noRedirectRequest: true});
    final members = response.data?.items;
    return response.statusCode == 200 &&
        !response.isRedirect &&
        response.redirects.isEmpty &&
        _nextLink(response.headers) == null &&
        members != null &&
        members.length == 1 &&
        members.single.roomId == roomId &&
        members.single.personId == ownerId;
  }

  @override
  Future<Map<String, dynamic>?> latestMention(
      String roomId, CancelToken cancelToken) async {
    final response = await _roomStatusMessaging.getMessagesApi().listMessages(
      roomId: roomId,
      mentionedPeople: BuiltList<String>(['me']),
      max: 1,
      cancelToken: cancelToken,
      extra: const {_noRedirectRequest: true, _messageSearchRequest: true},
    );
    if (response.isRedirect || response.data?.items == null) {
      throw const FormatException('Invalid mentions response');
    }
    final message = response.data!.items!.firstOrNull;
    if (message == null) return null;
    if (message.roomId != roomId || message.id == null) {
      throw const FormatException('Invalid mention target');
    }
    final decoded = _roomStatusMessaging.serializers
        .serializeWith(ListMessage.serializer, message);
    if (decoded is! Map) throw const FormatException('Invalid mention');
    return Map<String, dynamic>.from(decoded);
  }

  @override
  Future<List<PreferenceSyncMessage>> readPreferenceSyncMessages(
      String roomId, String ownerId) async {
    final response = await _roomStatusMessaging.getMessagesApi().listMessages(
      roomId: roomId,
      max: 100,
      extra: const {_noRedirectRequest: true},
    );
    if (response.statusCode != 200 ||
        response.isRedirect ||
        response.redirects.isNotEmpty ||
        response.data?.items == null) {
      throw StateError('Preference sync read failed.');
    }
    return [
      for (final message in response.data!.items!)
        if (message.id != null &&
            message.roomId == roomId &&
            message.personId == ownerId &&
            message.text != null)
          PreferenceSyncMessage(
            id: message.id!,
            authorId: ownerId,
            text: message.text!,
          ),
    ];
  }

  @override
  Future<void> appendPreferenceSyncMessage(String roomId, String text) async {
    final response = await _roomStatusMessaging.getMessagesApi().createAMessage(
      createAMessageRequest: CreateAMessageRequest((builder) => builder
        ..roomId = roomId
        ..text = text),
      extra: const {_noRedirectRequest: true},
    );
    final message = response.data;
    if ((response.statusCode ?? 0) < 200 ||
        (response.statusCode ?? 0) >= 300 ||
        message?.roomId != roomId ||
        message?.text != text) {
      throw StateError('Preference sync write failed.');
    }
  }

  @override
  Future<PersonStatus?> readDirectPresence(String roomId, String selfId,
          CancelToken cancelToken, bool Function() isCurrent) async =>
      (await readDirectProfile(roomId, selfId, cancelToken, isCurrent))?.status;

  @override
  Future<Person?> readDirectProfile(String roomId, String selfId,
      CancelToken cancelToken, bool Function() isCurrent) async {
    if (selfId.isEmpty || !isCurrent()) return null;
    final result =
        await _roomStatusMessaging.getMembershipsApi().listMemberships(
      roomId: roomId,
      cancelToken: cancelToken,
      extra: const {_noRedirectRequest: true},
    );
    if (result.isRedirect) return null;
    var roster = result.data;
    var headers = result.headers;
    final endpoint = result.requestOptions.uri;
    final visited = {endpoint};
    final ids = <String>{};
    while (isCurrent() && !cancelToken.isCancelled) {
      final members = roster?.items;
      if (members == null) return null;
      for (final member in members) {
        final id = member.personId;
        if (member.roomId != roomId || id == null || id.trim().isEmpty) {
          return null;
        }
        ids.add(id);
      }
      if (ids.length > 2) return null;
      final link = _nextLink(headers);
      if (link == null) {
        if (ids.length != 2 || !ids.contains(selfId)) return null;
        final peerId = ids.singleWhere((id) => id != selfId);
        final response =
            await _roomStatusMessaging.getPeopleApi().getPersonDetails(
          personId: peerId,
          callingData: null,
          cancelToken: cancelToken,
          extra: const {_noRedirectRequest: true},
        );
        return isCurrent() &&
                !cancelToken.isCancelled &&
                !response.isRedirect &&
                response.data?.id == peerId
            ? response.data
            : null;
      }
      // The generated membership method has no cursor parameter.
      final next = endpoint.resolve(link);
      if (next.origin != endpoint.origin ||
          next.path != endpoint.path ||
          next.userInfo.isNotEmpty ||
          next.hasFragment ||
          next.queryParametersAll['roomId']?.length != 1 ||
          next.queryParameters['roomId'] != roomId ||
          next.queryParametersAll.values.any((values) => values.length != 1) ||
          visited.length >= 100 ||
          !visited.add(next)) {
        return null;
      }
      final page = await _rest.getUri<Object>(
        next,
        options: Options(followRedirects: false),
        cancelToken: cancelToken,
      );
      if (page.isRedirect) return null;
      roster = _roomStatusMessaging.serializers
          .deserializeWith(MembershipCollectionResponse.serializer, page.data);
      headers = page.headers;
    }
    return null;
  }

  @override
  Future<List<Team>> listTeams({CancelToken? cancelToken}) async {
    final messaging =
        WebexMessagingGenerated(dio: _rest, interceptors: const []);
    final first = await messaging.getTeamsApi().listTeams(
      max: 100,
      cancelToken: cancelToken,
      extra: const {_noRedirectRequest: true},
    );
    if (first.isRedirect) throw const FormatException('Redirected Teams page.');

    final teams = <Team>[];
    final visited = {first.requestOptions.uri};
    var data = first.data;
    var headers = first.headers;
    while (true) {
      final items = data?.items;
      if (items == null) throw const FormatException('Invalid Teams response.');
      teams.addAll(items);

      final url = _nextLink(headers);
      if (url == null) return List.unmodifiable(teams);
      final next = _teamsPageUrl.hasMatch(url) ? Uri.tryParse(url) : null;
      if (next == null || !visited.add(next)) {
        throw const FormatException('Invalid Teams pagination link.');
      }

      // The generated list method has no cursor parameter. Follow Webex's
      // opaque next URL with the same auth, refresh, and connection pool.
      final page = await _rest.getUri<Object>(
        next,
        options: Options(followRedirects: false),
        cancelToken: cancelToken,
      );
      if (page.isRedirect) {
        throw const FormatException('Redirected Teams page.');
      }
      data = messaging.serializers
          .deserializeWith(TeamCollectionResponse.serializer, page.data);
      headers = page.headers;
    }
  }

  late final _search = _WebexCollectionReader(_rest);

  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
          {String? roomId,
          Uri? next,
          DateTime? before,
          required CancelToken cancelToken}) =>
      _search.searchPage(resource, query,
          roomId: roomId, next: next, before: before, cancelToken: cancelToken);

  static String? _nextLink(Headers headers) {
    for (final field in headers['link'] ?? const <String>[]) {
      var offset = 0;
      while (offset < field.length) {
        final target = _linkTarget.matchAsPrefix(field, offset);
        if (target == null) break;
        offset = target.end;

        String? relations;
        var hasAnchor = false;
        while (true) {
          // Consume quoted values as a unit so their commas and semicolons
          // never start a new link or parameter.
          final parameter = _linkParameter.matchAsPrefix(field, offset);
          if (parameter == null) break;
          offset = parameter.end;
          final name = parameter.group(1)!.toLowerCase();
          if (name == 'anchor') hasAnchor = true;
          // RFC 8288 specifies that only the first rel parameter applies.
          if (relations == null && name == 'rel') {
            final quoted = parameter.group(2);
            relations = quoted == null
                ? parameter.group(3) ?? ''
                : quoted.replaceAllMapped(
                    _quotedPair, (match) => match.group(1)!);
          }
        }

        final end = _linkEnd.matchAsPrefix(field, offset);
        if (end == null) break;
        // Anchored links describe another context and do not paginate this
        // Teams collection.
        if (!hasAnchor &&
            relations != null &&
            _nextRelation.hasMatch(relations)) {
          return target.group(1);
        }
        offset = end.end;
      }
    }
    return null;
  }

  @override
  Future<void> signOut() async {
    _appLoginSecret?.clear();
    try {
      await super.signOut();
    } finally {
      _rest.close(force: true);
    }
  }
}

/// A generated read-only client for the worker's already authorized access
/// token. It has no OAuth refresh, Mercury, file logger, or redirects.
WebexSearchReader createWebexBackgroundPageReader(Dio dio, String token) {
  dio.options.followRedirects = false;
  dio.options.headers['Authorization'] = 'Bearer $token';
  dio.interceptors.add(InterceptorsWrapper(onResponse: (response, handler) {
    final data = response.data;
    if (response.requestOptions.uri.path == '/v1/messages' &&
        data is Map &&
        data['items'] is List) {
      // The generated list model expects enterprise file objects in
      // attachments. Preserve only type hints for worker previews so cards
      // can neither fail deserialization nor lose their contentType.
      final attachments = <String, List<Map<String, String?>>>{};
      final rows = <Object?>[];
      for (final row in data['items'] as List) {
        if (row is Map && row['id'] is String && row['attachments'] is List) {
          attachments[row['id'] as String] = [
            for (final item in (row['attachments'] as List).whereType<Map>())
              if (item.isNotEmpty)
                {
                  'contentType': item['contentType'] is String
                      ? item['contentType'] as String
                      : null,
                },
          ];
          rows.add({...row}..remove('attachments'));
        } else {
          rows.add(row);
        }
      }
      response.data = {...data, 'items': rows};
      response.extra[_previewAttachments] = attachments;
    }
    handler.next(response);
  }));
  return _WebexCollectionReader(dio);
}

const _previewAttachments = 'webexlite.workerPreviewAttachments';

class _WebexCollectionReader
    implements WebexSearchReader, WebexNotificationLabelReader {
  _WebexCollectionReader(this._rest);
  final Dio _rest;
  late final _messaging =
      WebexMessagingGenerated(dio: _rest, interceptors: const []);

  @override
  Future<String?> notificationSender(String id,
      {CancelToken? cancelToken}) async {
    final response = await _messaging.getPeopleApi().getPersonDetails(
      personId: id,
      cancelToken: cancelToken,
      extra: const {_OwnedRestApi._noRedirectRequest: true},
    );
    return !response.isRedirect && response.data?.id == id
        ? response.data?.displayName
        : null;
  }

  @override
  Future<String?> notificationRoom(String id,
      {CancelToken? cancelToken}) async {
    final response = await _messaging.getRoomsApi().getRoomDetails(
      roomId: id,
      cancelToken: cancelToken,
      extra: const {_OwnedRestApi._noRedirectRequest: true},
    );
    return !response.isRedirect && response.data?.id == id
        ? response.data?.title
        : null;
  }

  @override
  Future<WebexSearchPage> searchPage(String resource, String query,
      {String? roomId,
      Uri? next,
      DateTime? before,
      required CancelToken cancelToken}) async {
    final messaging =
        WebexMessagingGenerated(dio: _rest, interceptors: const []);
    final directoryFilter = query.contains('@') ? 'email' : 'displayName';
    final expected = Uri.parse('https://webexapis.com/v1/$resource');
    bool valid(Uri uri) =>
        uri.origin == expected.origin &&
        uri.path == expected.path &&
        uri.userInfo.isEmpty &&
        !uri.hasFragment &&
        (resource != 'people' ||
            uri.queryParametersAll[directoryFilter]?.singleOrNull == query) &&
        (resource != 'messages' ||
            uri.queryParametersAll['roomId']?.singleOrNull == roomId);
    final extra = {
      _OwnedRestApi._noRedirectRequest: true,
      if (resource == 'messages') _OwnedRestApi._messageSearchRequest: true,
    };
    final response = next != null
        ? await (() {
            if (!valid(next)) throw const FormatException('Invalid next page');
            return _rest.getUri<Object>(next,
                options: Options(followRedirects: false, extra: extra),
                cancelToken: cancelToken);
          })()
        : await (switch (resource) {
            'rooms' => messaging.getRoomsApi().listRooms(
                sortBy: ListRoomsSortByParameter.id,
                max: 50,
                cancelToken: cancelToken,
                extra: extra),
            'people' => messaging.getPeopleApi().listPeople(
                email: directoryFilter == 'email' ? query : null,
                displayName: directoryFilter == 'displayName' ? query : null,
                max: 50,
                cancelToken: cancelToken,
                extra: extra),
            'messages' => messaging.getMessagesApi().listMessages(
                roomId: roomId!,
                before: before?.toIso8601String(),
                max: 50,
                cancelToken: cancelToken,
                extra: extra),
            _ => throw ArgumentError.value(resource),
          });
    if (response.isRedirect) throw const FormatException('Redirected search');
    final serializers = messaging.serializers;
    final data = response.data;
    final rows = switch (resource) {
      'rooms' => (data is RoomCollectionResponse
              ? data
              : serializers.deserializeWith(
                  RoomCollectionResponse.serializer, data))
          ?.items
          ?.map((Room row) => serializers.serializeWith(Room.serializer, row)),
      'people' => (data is PersonCollectionResponse
              ? data
              : serializers.deserializeWith(
                  PersonCollectionResponse.serializer, data))
          ?.items
          ?.map((Person row) =>
              serializers.serializeWith(Person.serializer, row)),
      'messages' => (data is ListMessageCollectionResponse
              ? data
              : serializers.deserializeWith(
                  ListMessageCollectionResponse.serializer, data))
          ?.items
          ?.map((ListMessage row) =>
              serializers.serializeWith(ListMessage.serializer, row)),
      _ => null,
    };
    if (rows == null) throw const FormatException('Invalid search page');
    final link = _OwnedRestApi._nextLink(response.headers);
    final continuation =
        link == null ? null : response.requestOptions.uri.resolve(link);
    if (continuation != null && !valid(continuation)) {
      throw const FormatException('Invalid next page');
    }
    final attachments = response.extra[_previewAttachments] as Map?;
    return (
      rows: rows.map((row) {
        final item = Map<String, dynamic>.from(row as Map);
        final hints = attachments?[item['id']];
        if (hints != null) item['attachments'] = hints;
        return item;
      }).toList(),
      next: continuation,
    );
  }
}
