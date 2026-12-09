import 'package:dio/dio.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team, TeamCollectionResponse;
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/realtime/mercury_client.dart';

import 'webex_message_response_log.dart';
import 'webex_rest_transport_stub.dart'
    if (dart.library.io) 'webex_rest_transport_native.dart' as platform;

/// One REST pool per signed-in API, never shared with OAuth or attachments.
Dio createWebexRestDio({HttpClientAdapter? adapter}) {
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
  attachWebexMessageResponseLog(dio);
  return dio;
}

WebexApis createWebexRestApi({
  required Token token,
  String? clientId,
  String? clientSecret,
  Function(Token)? onTokenRefreshed,
  Dio? dio,
  MercuryClient Function(WebexApis)? mercuryClientFactory,
}) =>
    _OwnedRestApi(
      dio ?? createWebexRestDio(),
      token: token,
      clientId: clientId,
      clientSecret: clientSecret,
      onTokenRefreshed: onTokenRefreshed,
      mercuryClientFactory: mercuryClientFactory,
    );

abstract interface class WebexTeamsReader {
  Future<List<Team>> listTeams({CancelToken? cancelToken});
}

class _OwnedRestApi extends WebexApis implements WebexTeamsReader {
  static const _generatedTeamsRequest = 'webexlite.generatedTeamsRequest';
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

  _OwnedRestApi(this._rest,
      {required super.token,
      super.clientId,
      super.clientSecret,
      super.onTokenRefreshed,
      super.mercuryClientFactory})
      : super(customApiClient: DioApiClient(dio: _rest)) {
    _rest.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
      if (request.extra[_generatedTeamsRequest] == true) {
        request.followRedirects = false;
      }
      handler.next(request);
    }));
  }

  @override
  Future<List<Team>> listTeams({CancelToken? cancelToken}) async {
    final messaging =
        WebexMessagingGenerated(dio: _rest, interceptors: const []);
    final first = await messaging.getTeamsApi().listTeams(
      max: 100,
      cancelToken: cancelToken,
      extra: const {_generatedTeamsRequest: true},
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

      final url = _nextTeamLink(headers);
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

  static String? _nextTeamLink(Headers headers) {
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
    try {
      await super.signOut();
    } finally {
      _rest.close(force: true);
    }
  }
}
