import 'dart:convert';
import 'dart:js_interop';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_state.dart';
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_state.dart';
import 'package:webexlite/screens/messages_page/widgets/message_composer.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';
import 'package:webexlite/screens/search_page/bloc/search_state.dart';

import 'fixture_surface.dart';

@JS('recordLiveSearchState')
external void recordLiveSearchState(JSString snapshot);

@JS('recordLiveReadState')
external void recordLiveReadState(JSString snapshot);

void recordRead(String flow,
    {required bool loading, required bool failed, int? count}) {
  recordLiveReadState(jsonEncode({
    'flow': flow,
    'loading': loading,
    'failed': failed,
    'resultCount': count,
  }).toJS);
}

@JS('liveMutationRoom')
external JSString? get mutationRoom;

@JS('liveFixture')
external JSString? get fixture;

@JS('liveMutationParent')
external JSString? get mutationParent;

@JS('liveMutationMessage')
external JSString? get mutationMessage;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SemanticsBinding.instance.ensureSemantics();

  final api = createWebexRestApi(
    // The local proxy supplies the real token. This value stays synthetic.
    token: Token(
      accessToken: 'playwright-local-placeholder',
      refreshToken: '',
      expiresIn: DateTime.now().add(const Duration(hours: 1)),
    ),
    dio: createWebexRestDio(logDiagnostics: false),
  );
  app.activeWebexApi.value = api;
  // Match startup defaults without opening the real account settings store.
  app.maxItems = 20;
  app.fontSize = 10;
  if (fixture?.toDart case final target?) {
    runApp(Provider<WebexApis>.value(
      value: api,
      child: MaterialApp(
        theme: AppTheme.light,
        home: liveFixtureSurface(api, target),
      ),
    ));
    return;
  }
  if (mutationRoom?.toDart case final roomId?) {
    runApp(Provider<WebexApis>.value(
      value: api,
      child: MaterialApp(
        theme: AppTheme.light,
        home: _DisposableComposer(
          api: api,
          roomId: roomId,
          parentId: mutationParent?.toDart,
        ),
      ),
    ));
    return;
  }

  final search = SearchBloc(webexApis: api);
  search.stream.listen((state) {
    if (state is SearchLoaded) {
      recordLiveSearchState(jsonEncode({
        'exactQuery': state.query == 'Webex space for',
        'loading': state.isRefreshing || state.isLoadingMore,
        'incomplete': state.incomplete,
        'hasMore': state.hasMore,
        'resultCount': state.results.length,
      }).toJS);
    }
  });

  final rooms = RoomsBloc(webexApis: api);
  final meetings = MeetingsBloc(webexApis: api);
  final calls = CallsBloc(webexApis: api);
  rooms.stream.listen((state) {
    if (state is RoomsLoaded) {
      recordRead('rooms',
          loading: state.isRefreshing || state.isLoadingMore,
          failed: state.refreshError != null || state.paginationError != null,
          count: state.roomRows.length);
    } else if (state is RoomsError) {
      recordRead('rooms', loading: false, failed: true);
    }
  });
  meetings.stream.listen((state) {
    if (state is MeetingsLoaded) {
      recordRead('meetings',
          loading: state.isRefreshing || state.isLoadingMore,
          failed: state.refreshError != null || state.paginationError != null,
          count: state.meetings.length);
    } else if (state is MeetingsError) {
      recordRead('meetings', loading: false, failed: true);
    }
  });
  calls.stream.listen((state) {
    if (state is CallsLoaded) {
      recordRead('calls',
          loading: state.isRefreshing || state.isLoadingMore,
          failed: state.refreshError != null || state.paginationError != null,
          count: state.calls.length);
    } else if (state is CallsError) {
      recordRead('calls', loading: false, failed: true);
    }
  });

  runApp(Provider<WebexApis?>.value(
    value: api,
    child: MultiBlocProvider(
      providers: [
        // No inbox refresh or account startup runs in this integration test.
        BlocProvider<RoomsBloc>.value(value: rooms),
        BlocProvider<MeetingsBloc>.value(value: meetings),
        BlocProvider<CallsBloc>.value(value: calls),
        BlocProvider<SearchBloc>.value(value: search),
      ],
      child: MaterialApp(theme: AppTheme.light, home: const HomePage()),
    ),
  ));
}

class _DisposableComposer extends StatefulWidget {
  const _DisposableComposer({
    required this.api,
    required this.roomId,
    this.parentId,
  });

  final WebexApis api;
  final String roomId;
  final String? parentId;

  @override
  State<_DisposableComposer> createState() => _DisposableComposerState();
}

class _DisposableComposerState extends State<_DisposableComposer> {
  bool _sent = false;
  String? _deleteStatus;

  Future<void> _delete() async {
    final id = mutationMessage?.toDart;
    if (id == null) return;
    try {
      await widget.api.deleteMessage(id);
      if (mounted) setState(() => _deleteStatus = 'Test message deleted');
    } catch (_) {
      if (mounted) {
        setState(() => _deleteStatus = 'Test message deletion failed');
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        body: Column(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            if (_sent) ...[
              const Text('Test message accepted'),
              TextButton(
                onPressed: _deleteStatus == null ? _delete : null,
                child: const Text('Delete test message'),
              ),
            ],
            if (_deleteStatus case final status?) Text(status),
            MessageComposer(
              roomId: widget.roomId,
              parentId: widget.parentId,
              onSent: () => setState(() => _sent = true),
            ),
          ],
        ),
      );
}
