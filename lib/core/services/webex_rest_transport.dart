import 'package:dio/dio.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/realtime/mercury_client.dart';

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

class _OwnedRestApi extends WebexApis {
  final Dio _rest;

  _OwnedRestApi(this._rest,
      {required super.token,
      super.clientId,
      super.clientSecret,
      super.onTokenRefreshed,
      super.mercuryClientFactory})
      : super(customApiClient: DioApiClient(dio: _rest));

  @override
  Future<void> signOut() async {
    try {
      await super.signOut();
    } finally {
      _rest.close(force: true);
    }
  }
}
