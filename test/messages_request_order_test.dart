import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';

Future<void> newest(MessagesBloc bloc) => bloc.stream
    .firstWhere((state) =>
        state is MessagesLoaded &&
        state.messages.singleOrNull?.text == 'Newest')
    .timeout(const Duration(seconds: 2));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  for (final pagination in [false, true]) {
    for (final oldFailure in [false, true]) {
      test(
          'Mercury refresh supersedes pending ${pagination ? 'pagination' : 'search'} ${oldFailure ? 'error' : 'success'}',
          () async {
        final directory =
            await Directory.systemTemp.createTemp('webex-message-order-');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
                const MethodChannel('plugins.flutter.io/path_provider'),
                // Packer's private logger may initialize after the Hive fixture ends.
                (call) async => call.method == 'getApplicationSupportDirectory'
                    ? Directory.systemTemp.path
                    : directory.path);
        Hive.init(directory.path);
        app.messagesDatabase = await Hive.openBox<dynamic>('messages');
        app.settingsDatabase = await Hive.openBox<dynamic>('settings');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final held = Completer<void>();
        final release = Completer<void>();
        final processed = Completer<void>();
        int? oldStatus;
        bool oldErrored = false;
        var sequence = 0;
        server.listen((request) async {
          final number = ++sequence;
          request.response.headers.contentType = ContentType.json;
          if (number == 2) {
            held.complete();
            await release.future;
            if (oldFailure) {
              final socket =
                  await request.response.detachSocket(writeHeaders: false);
              socket.destroy();
              return;
            }
          }
          request.response.write(jsonEncode({
            'sequence': number,
            'items': [
              for (var i = 0; i < (number == 1 ? 50 : 1); i++)
                {
                  'id': 'message-$number-$i',
                  'roomId': 'room',
                  'roomType': 'group',
                  'text': number == 3 ? 'Newest' : 'Old result',
                  'created': '2026-11-28T00:00:00Z',
                },
            ]
          }));
          await request.response.close();
        });
        final dio =
            Dio(BaseOptions(baseUrl: 'http://127.0.0.1:${server.port}'));
        dio.interceptors
            .add(InterceptorsWrapper(onResponse: (response, handler) {
          handler.next(response);
          if (response.data['sequence'] == 2 && !processed.isCompleted) {
            oldStatus = response.statusCode;
            processed.complete();
          }
        }, onError: (error, handler) {
          handler.next(error);
          if ((oldFailure || error.response?.data['sequence'] == 2) &&
              !processed.isCompleted) {
            oldStatus = error.response?.statusCode;
            oldErrored = true;
            processed.complete();
          }
        }));
        final api = WebexApis(customApiClient: DioApiClient(dio: dio));
        final bloc = MessagesBloc(webexApis: api);
        try {
          final initial =
              bloc.stream.firstWhere((state) => state is MessagesLoaded);
          bloc.add(const LoadMessages('room'));
          await initial;
          if (pagination) {
            bloc.add(const LoadMoreMessages());
          } else {
            bloc.add(const SearchMessages(roomId: 'room', query: 'Old'));
          }
          await held.future;
          final fresh = newest(bloc);
          bloc.add(const LoadMessages('room', forceRefresh: true));
          await fresh;
          release.complete();
          await processed.future.timeout(const Duration(seconds: 2));
          // Drain request decoding and the resumed Bloc handler after transport completion.
          for (var i = 0; i < 10; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(oldStatus, oldFailure ? isNull : 200);
          expect(oldErrored, oldFailure);
          expect(
              bloc.state,
              isA<MessagesLoaded>().having(
                  (state) =>
                      state.messages.map((message) => message.text).toList(),
                  'messages',
                  ['Newest']));
          expect(
              (await MessageHistoryPages(app.messagesHistory)
                      .readPage(MessageHistoryPages.headKey('room')))!
                  .rows
                  .single['text'],
              'Newest');
        } finally {
          if (!release.isCompleted) release.complete();
          await bloc.close();
          await api.signOut();
          await server.close(force: true);
          dio.close(force: true);
          await Hive.close();
          app.messagesDatabase = null;
          app.settingsDatabase = null;
          await directory.delete(recursive: true);
        }
      });
    }
  }
}
