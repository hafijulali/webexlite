import 'package:dio/dio.dart';

// Keep the browser's own connection/protocol management unchanged.
HttpClientAdapter createWebexRestAdapter() => HttpClientAdapter();
