import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/navigation/navigate.dart';
import 'package:packer/widgets/wdigets.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/people/model.dart';
import 'package:webexapis/webexapis.dart';
import '../../core/constants/constants.dart';
import '../../core/services/mercury_events.dart';
import '../../core/services/local_unread.dart';
import '../../core/services/message_notifications.dart';
import '../../custom/widgets/overlay.dart';
import '../../init.dart';
import '../profile_page/profile_page.dart';
import 'bloc/messages_bloc.dart';
import 'bloc/messages_event.dart';
import 'bloc/messages_state.dart';
import 'widgets/message_composer.dart';
import 'widgets/message_attachments.dart';
import 'widgets/message_body.dart';
import 'thread_model.dart';

String _date(DateTime value) =>
    '${value.year}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';
String _time(DateTime value) =>
    '${value.hour.toString().padLeft(2, '0')}:${value.minute.toString().padLeft(2, '0')}';

class MessagesPage extends StatefulWidget {
  final String roomId;
  final String roomTitle;
  final String roomType;
  final bool embedded;
  final bool isActive;
  final VoidCallback? onBack;
  final MessageNotifications? notifications;
  const MessagesPage(
      {required this.roomId,
      required this.roomTitle,
      required this.roomType,
      this.embedded = false,
      this.isActive = true,
      this.onBack,
      this.notifications,
      super.key});
  @override
  State<MessagesPage> createState() => _MessagesPageState();
}

class _MessagesPageState extends State<MessagesPage>
    with WidgetsBindingObserver {
  final _searchController = TextEditingController();
  final _scrollController = ScrollController();
  final _people = <String, Future<String>>{};
  StreamSubscription<Map<String, dynamic>>? _mercurySubscription;
  Map<String, dynamic>? _account;
  int? _verifiedAccountGeneration;
  bool _accountRequested = false;
  bool _accountError = false;
  bool _renderMarkdown = true;
  int _renderingGeneration = currentAccountGeneration;
  bool _searching = false;
  String? _submittedQuery;
  late MessageThreads _threads;
  LocalUnread? _unread;
  final _renderedMessages = <String, Message>{};
  MessagesLoaded? _renderedState;
  bool _readScheduled = false;
  AppLifecycleState? _lifecycle;
  late final MessageNotifications _notifications;

  @override
  void initState() {
    super.initState();
    _lifecycle = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    _notifications = widget.notifications ?? messageNotifications;
    _notifications.trackVisibleRoom(
        this,
        () => mounted &&
                widget.isActive &&
                (_lifecycle == null ||
                    _lifecycle == AppLifecycleState.resumed) &&
                (ModalRoute.of(context)?.isCurrent ?? true)
            ? widget.roomId
            : null);
    _createThreads();
    _scrollController.addListener(_loadOlderIfNeeded);
    _mercurySubscription =
        context.read<WebexApis?>()?.mercuryMessages.listen((frame) {
      if (mounted && mercuryEventAffectsRoom(frame, widget.roomId)) {
        _refresh(refreshThreads: false);
      }
    });
    _loadRoom();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final unread = context.read<LocalUnread?>();
    if (!identical(_unread, unread)) {
      _unread?.removeListener(_scheduleRead);
      _unread = unread;
      _unread?.addListener(_scheduleRead);
    }
    _scheduleRead();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    if (state == AppLifecycleState.resumed) {
      // Resume may follow a missed socket interval. Do not replace a user's
      // active search or refresh an off-screen conversation.
      if (widget.isActive &&
          _submittedQuery == null &&
          (ModalRoute.of(context)?.isCurrent ?? true)) {
        _refresh();
      }
      _scheduleRead();
    }
  }

  void _scheduleRead() {
    if (!mounted || _readScheduled || _unread == null) return;
    _readScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readScheduled = false;
      if (!mounted ||
          !widget.isActive ||
          _submittedQuery != null ||
          (_lifecycle != null && _lifecycle != AppLifecycleState.resumed) ||
          !(ModalRoute.of(context)?.isCurrent ?? true) ||
          _renderedState == null ||
          !identical(context.read<MessagesBloc>().state, _renderedState)) {
        return;
      }
      _unread?.acknowledgeRendered(widget.roomId, _renderedMessages.values);
    });
    // Notifications can arrive between frames (identity/message verification).
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _createThreads() {
    _threads =
        MessageThreads(api: context.read<WebexApis>(), roomId: widget.roomId)
          ..addListener(_threadChanged);
  }

  void _threadChanged() {
    if (mounted) setState(() {});
  }

  void _loadOlderIfNeeded() {
    if (!mounted ||
        _submittedQuery != null ||
        !_scrollController.hasClients ||
        _scrollController.position.extentAfter > 240) {
      return;
    }
    final bloc = context.read<MessagesBloc>();
    final state = bloc.state;
    if (!bloc.isClosed &&
        state is MessagesLoaded &&
        state.hasMore &&
        !state.isLoadingMore &&
        state.paginationError == null) {
      bloc.add(const LoadMoreMessages());
    }
  }

  Future<void> _loadAccount() async {
    final generation = currentAccountGeneration;
    final api = context.read<WebexApis>();
    bool isCurrent() =>
        mounted &&
        generation == currentAccountGeneration &&
        identical(api, context.read<WebexApis>());
    // A legacy cached identity is not proof of the current authenticated user.
    try {
      final account = await api.getMe().timeout(const Duration(seconds: 15));
      if (!isCurrent()) return;
      final id = account['id'];
      if (id is! String || id.trim().isEmpty) {
        throw const FormatException('Missing account identity');
      }
      setState(() {
        _account = account;
        _verifiedAccountGeneration = generation;
        _accountError = false;
        _renderMarkdown = _readMarkdownPreference();
      });
    } catch (_) {
      if (isCurrent()) setState(() => _accountError = true);
    }
  }

  String? get _markdownPreferenceKey {
    if (_verifiedAccountGeneration != currentAccountGeneration) return null;
    final id = _account?['id'];
    if (id is! String || id.isEmpty) return null;
    // Encode components separately from the namespace to avoid ambiguous IDs.
    return 'message-rendering:${jsonEncode([id, widget.roomId])}';
  }

  bool _readMarkdownPreference() {
    final key = _markdownPreferenceKey;
    return key == null ||
        (accountPreferencesDatabase ?? settingsDatabase)?.get(key) != false;
  }

  void _toggleMarkdown() {
    final key = _markdownPreferenceKey;
    setState(() => _renderMarkdown = !_renderMarkdown);
    // Until getMe confirms the account, a toggle affects this view only.
    // Never bind an unverified legacy cached identity to persisted settings.
    if (key != null) {
      unawaited(_saveMarkdownPreference(key, _renderMarkdown));
    }
  }

  Future<void> _saveMarkdownPreference(String key, bool enabled) async {
    final box = accountPreferencesDatabase ?? settingsDatabase;
    final generation = currentAccountGeneration;
    try {
      if (!mounted || databaseRestoreInProgress.value ||
          generation != currentAccountGeneration) return;
      await box?.put(key, enabled);
    } catch (_) {
      // An unavailable settings store must not prevent reading this chat.
    }
  }

  bool _isOwn(Message message) {
    if (_verifiedAccountGeneration != currentAccountGeneration) return false;
    final id = _account?['id'];
    if (id is String && id.isNotEmpty && message.personId == id) return true;
    final email = message.personEmail?.trim().toLowerCase();
    if (email == null || email.isEmpty) return false;
    final emails = <String>[
      if (_account?['email'] is String) _account!['email'] as String,
      ...((_account?['emails'] as List?) ?? []).whereType<String>(),
    ];
    return emails.any((value) => value.trim().toLowerCase() == email);
  }

  Future<String> _getPersonDisplayName(String? email) {
    if (email == null || email.isEmpty) return Future.value('Unknown sender');
    return _people.putIfAbsent(email, () async {
      final generation = currentAccountGeneration;
      bool current() => mounted && generation == currentAccountGeneration;
      final cached = peopleDatabase?.get(email);
      if (cached is Map) {
        return Person.fromJson(Map<String, dynamic>.from(cached)).displayName ??
            email;
      }
      try {
        final response =
            await context.read<WebexApis>().getPeople(email: email);
        if (!current()) return email;
        if (response['items'] is List &&
            (response['items'] as List).isNotEmpty) {
          final person = Person.fromJson(response['items'][0]);
          if (!current()) return email;
          await peopleDatabase?.put(email, person.toJson());
          if (!current()) return email;
          return person.displayName ?? email;
        }
      } catch (_) {}
      return email;
    });
  }

  void _loadRoom() {
    if (widget.roomId.isEmpty) return;
    context.read<MessagesBloc>().add(LoadMessages(widget.roomId));
    currentRoomId = widget.roomId;
    currentRoomTitle = widget.roomTitle;
    currentRoomType = widget.roomType;
  }

  void _refresh({bool refreshThreads = true}) {
    if (widget.roomId.isNotEmpty) {
      if (refreshThreads) _threads.refresh();
      final query = _submittedQuery;
      context.read<MessagesBloc>().add(query == null
          ? LoadMessages(widget.roomId, forceRefresh: true)
          : SearchMessages(roomId: widget.roomId, query: query));
    }
  }

  @override
  void didUpdateWidget(covariant MessagesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId) {
      _renderMarkdown = _readMarkdownPreference();
      _renderedMessages.clear();
      _renderedState = null;
      _threads.dispose();
      _createThreads();
      _searchController.clear();
      _searching = false;
      _submittedQuery = null;
      _loadRoom();
    }
    _scheduleRead();
  }

  @override
  void dispose() {
    _notifications.untrackVisibleRoom(this);
    WidgetsBinding.instance.removeObserver(this);
    _unread?.removeListener(_scheduleRead);
    _mercurySubscription?.cancel();
    _threads.dispose();
    _searchController.dispose();
    _scrollController.dispose();
    // An old keyed room may dispose after the new room takes ownership.
    if (currentRoomId == widget.roomId) {
      currentRoomId = null;
      currentRoomTitle = null;
      currentRoomType = null;
    }
    super.dispose();
  }

  void _messageMenu(Message message, LongPressStartDetails details) {
    final colors = Theme.of(context).colorScheme;
    showContextMenu(context, details: details, items: [
      ContextMenuItem(
          icon: Icons.copy,
          label: 'Copy',
          onTap: () async {
            await Clipboard.setData(ClipboardData(
                text: MessageBody.plainText(
                    text: message.text,
                    markdown: message.markdown,
                    html: message.html)));
            if (mounted) showSnackbar('Copied to clipboard');
          }),
      ContextMenuItem(
          icon: _renderMarkdown ? Icons.code_off : Icons.code,
          label: _renderMarkdown ? 'Disable Markdown' : 'Enable Markdown',
          onTap: _toggleMarkdown),
      if (_isOwn(message))
        ContextMenuItem(
            icon: Icons.delete_outline,
            label: 'Delete',
            iconColor: colors.error,
            labelColor: colors.error,
            onTap: () => context
                .read<MessagesBloc>()
                .add(DeleteMessage(message.id, message: message))),
    ]);
  }

  AppBar _header() {
    final colors = Theme.of(context).colorScheme;
    return AppBar(
      automaticallyImplyLeading: false,
      leading: widget.embedded
          ? null
          : IconButton(
              tooltip: 'Back to messages',
              onPressed: widget.onBack ?? () => Navigator.maybePop(context),
              icon: const Icon(Icons.arrow_back_outlined)),
      titleSpacing: widget.embedded ? 20 : 0,
      title: Row(children: [
        Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(12)),
            child: Icon(
                widget.roomType == 'direct'
                    ? Icons.person_outline
                    : Icons.group_outlined,
                size: 20,
                color: colors.onPrimaryContainer)),
        const SizedBox(width: 10),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(widget.roomTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600)),
          Text('Conversation',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant)),
        ])),
      ]),
      actions: [
        IconButton(
            tooltip: 'Search conversation',
            icon: const Icon(Icons.search),
            onPressed: () => setState(() => _searching = !_searching)),
        PopupMenuButton<String>(
            tooltip: 'Conversation options',
            onSelected: (action) {
              if (action == 'refresh') _refresh();
              if (action == 'markdown') _toggleMarkdown();
              if (action == 'profile') {
                Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                        builder: (_) => ProfilePage(roomId: widget.roomId)));
              }
              if (action == 'favorites') {
                safePushNamed(context, Constants().favoritesPageRoute);
              }
              if (action == 'settings') {
                safePushNamed(context, Constants().settingsPageRoute);
              }
            },
            itemBuilder: (_) => [
                  const PopupMenuItem(
                      value: 'refresh',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.refresh, size: 20),
                        SizedBox(width: 12),
                        Flexible(child: Text('Refresh')),
                      ])),
                  PopupMenuItem(
                      value: 'markdown',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(_renderMarkdown ? Icons.code_off : Icons.code,
                            size: 20),
                        const SizedBox(width: 12),
                        Flexible(
                            child: Text(_renderMarkdown
                                ? 'Disable Markdown'
                                : 'Enable Markdown')),
                      ])),
                  const PopupMenuItem(
                      value: 'profile',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.info_outline, size: 20),
                        SizedBox(width: 12),
                        Flexible(child: Text('Room details')),
                      ])),
                  const PopupMenuItem(
                      value: 'favorites',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.star_border, size: 20),
                        SizedBox(width: 12),
                        Flexible(child: Text('Favorites')),
                      ])),
                  const PopupMenuItem(
                      value: 'settings',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.settings_outlined, size: 20),
                        SizedBox(width: 12),
                        Flexible(child: Text('Settings')),
                      ])),
                ]),
      ],
      bottom: PreferredSize(
          preferredSize: Size.fromHeight(_searching ? 65 : 1),
          child: Column(children: [
            if (_searching)
              Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: TextField(
                    controller: _searchController,
                    autofocus: true,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                        hintText: 'Search this conversation',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: IconButton(
                            tooltip: 'Clear search',
                            icon: const Icon(Icons.close),
                            onPressed: () {
                              _searchController.clear();
                              _submittedQuery = null;
                              setState(() => _searching = false);
                              _refresh();
                            })),
                    onSubmitted: (query) {
                      setState(() => _submittedQuery =
                          query.trim().isEmpty ? null : query.trim());
                      _refresh();
                    },
                  )),
            Divider(height: 1, color: colors.outlineVariant),
          ])),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_renderingGeneration != currentAccountGeneration) {
      _renderingGeneration = currentAccountGeneration;
      _renderMarkdown = true;
      _account = null;
      _verifiedAccountGeneration = null;
      _accountRequested = false;
      _accountError = false;
    }
    if (!_accountRequested) {
      _accountRequested = true;
      _loadAccount();
    }
    // Depend on route visibility, including a covering route being popped.
    ModalRoute.isCurrentOf(context);
    _renderedMessages.clear();
    _renderedState = null;
    Constants().currentPageRoute =
        '${Constants().messagesPageRoute} ${widget.roomTitle}';
    return Scaffold(
        appBar: _header(),
        body: Column(children: [
          Expanded(child: BlocBuilder<MessagesBloc, MessagesState>(
              builder: (context, state) {
            if (state is MessagesLoaded) {
              // Do not paint provisional incoming bubbles before ownership is
              // known, or acknowledge history that is not yet visible.
              if (_verifiedAccountGeneration != currentAccountGeneration) {
                return Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (_accountError) ...[
                    const Icon(Icons.error_outline),
                    const SizedBox(height: 12),
                    const Text('Unable to identify your account'),
                    TextButton.icon(
                        onPressed: () => setState(() {
                              _accountError = false;
                              _accountRequested = false;
                            }),
                        icon: const Icon(Icons.refresh),
                        label: const Text('Retry account')),
                  ] else ...[
                    const CircularProgressIndicator(),
                    const SizedBox(height: 16),
                    const Text('Preparing conversation…'),
                  ],
                ]));
              }
              _renderedState = state;
              _scheduleRead();
              WidgetsBinding.instance
                  .addPostFrameCallback((_) => _loadOlderIfNeeded());
              return Column(children: [
                if (state.deleteError != null)
                  MaterialBanner(
                    content: Text(state.deleteError!),
                    actions: [
                      TextButton(
                        onPressed: state.failedDeleteMessageId == null
                            ? null
                            : () => context.read<MessagesBloc>().add(
                                DeleteMessage(state.failedDeleteMessageId!)),
                        child: const Text('Retry delete'),
                      ),
                    ],
                  ),
                Expanded(child: _thread(state)),
              ]);
            }
            if (state is MessagesError) {
              return Center(
                  child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        const Icon(Icons.error_outline),
                        const SizedBox(height: 12),
                        const Text('Unable to load messages'),
                        const SizedBox(height: 8),
                        Text(state.error, textAlign: TextAlign.center),
                        TextButton.icon(
                            onPressed: _refresh,
                            icon: const Icon(Icons.refresh),
                            label: const Text('Retry')),
                      ])));
            }
            return Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text(state is MessagesSearching
                  ? 'Searching messages…'
                  : 'Loading messages…')
            ]));
          })),
          MessageComposer(
              key: ValueKey('composer-${widget.roomId}'),
              roomId: widget.roomId,
              roomTitle: widget.roomTitle,
              onSent: _refresh),
        ]));
  }

  Widget _thread(MessagesLoaded state) {
    _threads.updateMessages(state.messages,
        deletedIds: state.deletedMessageIds);
    final groups = _threads.groups;
    if (state.messages.isEmpty) {
      return Center(
          child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.chat_bubble_outline,
                    size: 34, color: Theme.of(context).colorScheme.primary),
                const SizedBox(height: 16),
                Text(_submittedQuery == null
                    ? 'Start the conversation'
                    : 'No matching messages'),
                const SizedBox(height: 8),
                Text(_submittedQuery == null
                    ? 'Send the first message to ${widget.roomTitle}.'
                    : 'Try a different search or clear the search.'),
              ])));
    }
    return ListView.builder(
        key: PageStorageKey('thread-${widget.roomId}'),
        controller: _scrollController,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        itemCount: groups.length + 1,
        itemBuilder: (context, index) {
          if (index == groups.length) {
            return state.hasMore
                ? Center(
                    child: state.isLoadingMore
                        ? const Padding(
                            padding: EdgeInsets.all(16),
                            child: CircularProgressIndicator())
                        : state.paginationError != null
                            ? TextButton.icon(
                                onPressed: () => context
                                    .read<MessagesBloc>()
                                    .add(const LoadMoreMessages()),
                                icon: const Icon(Icons.history),
                                label: const Text('Retry loading messages'))
                            : const SizedBox(height: 24))
                : const SizedBox.shrink();
          }
          final group = groups[index];
          final created =
              (group.original?.created ?? group.replies.lastOrNull?.created)
                  ?.toLocal();
          final older = index + 1 < groups.length
              ? (groups[index + 1].original?.created ??
                      groups[index + 1].replies.lastOrNull?.created)
                  ?.toLocal()
              : null;
          final showDate = created != null &&
              (older == null || _date(created) != _date(older));
          return Column(key: ValueKey('message-thread-${group.id}'), children: [
            if (showDate)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Row(children: [
                    const Expanded(child: Divider()),
                    Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Text(_date(created),
                            style: Theme.of(context).textTheme.labelSmall)),
                    const Expanded(child: Divider()),
                  ])),
            _threadGroup(group),
          ]);
        });
  }

  Widget _bubble(Message message) {
    _renderedMessages[message.id] = message;
    _scheduleRead();
    final own = _isOwn(message);
    return _MessageBubble(
        message: message,
        renderMarkdown: _renderMarkdown,
        isOwn: own,
        senderName: own && _account?['displayName'] is String
            ? Future.value(_account!['displayName'] as String)
            : _getPersonDisplayName(message.personEmail),
        onMenu: (details) => _messageMenu(message, details));
  }

  Widget _threadGroup(MessageThreadGroup group) {
    final thread = _threads.thread(group.id);
    if (group.original == null &&
        !thread.loadingParent &&
        thread.parentError == null) {
      final threads = _threads;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(threads, _threads)) {
          threads.loadParent(group.id);
        }
      });
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (group.original != null)
        _bubble(group.original!)
      else
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            const Icon(Icons.chat_bubble_outline, size: 18),
            const SizedBox(width: 8),
            const Expanded(child: Text('Original message unavailable')),
            if (thread.parentError != null)
              TextButton(
                  onPressed: () => _threads.loadParent(group.id),
                  child: const Text('Retry original')),
          ]),
        ),
      if (thread.expanded || _threads.hasThread(group.id))
        Align(
            alignment: group.original != null && _isOwn(group.original!)
                ? Alignment.centerRight
                : Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => _threads.open(group.id),
              icon: Icon(
                  thread.expanded ? Icons.expand_less : Icons.forum_outlined,
                  size: 18),
              label: Text(thread.expanded ? 'Hide replies' : 'View replies'),
            )),
      if (thread.expanded)
        Padding(
          padding: const EdgeInsets.only(left: 24, bottom: 12),
          child: DecoratedBox(
            decoration: BoxDecoration(
                border: Border(
                    left: BorderSide(
                        color: Theme.of(context).colorScheme.outlineVariant))),
            child: Padding(
                padding: const EdgeInsets.only(left: 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (thread.loading) const LinearProgressIndicator(),
                    if (thread.loaded &&
                        thread.nextLink == null &&
                        thread.error == null &&
                        !thread.loading &&
                        group.replies.isEmpty)
                      const Padding(
                          padding: EdgeInsets.symmetric(vertical: 8),
                          child: Text('No replies')),
                    if (thread.error != null) ...[
                      Text(thread.error!),
                      Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                              onPressed: thread.loading
                                  ? null
                                  : () => _threads.loadReplies(group.id,
                                      more: thread.retryMore),
                              child: const Text('Retry replies'))),
                    ] else if (thread.nextLink != null)
                      Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                              onPressed: thread.loading
                                  ? null
                                  : () => _threads.loadReplies(group.id,
                                      more: true),
                              child: const Text('Load older replies'))),
                    for (final reply in group.replies) _bubble(reply),
                  ],
                )),
          ),
        ),
    ]);
  }
}

void showImages(BuildContext context, List<String> urls,
        {int initialIndex = 0}) =>
    openOverlay(context, urls, initialIndex: initialIndex);

class _MessageBubble extends StatelessWidget {
  final Message message;
  final bool isOwn;
  final bool renderMarkdown;
  final Future<String> senderName;
  final ValueChanged<LongPressStartDetails> onMenu;
  const _MessageBubble(
      {required this.message,
      required this.isOwn,
      required this.renderMarkdown,
      required this.senderName,
      required this.onMenu});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final body = MessageBody.plainText(
        text: message.text, markdown: message.markdown, html: message.html);
    final files = message.files ?? const <String>[];
    return Align(
      key: ValueKey('${isOwn ? 'own' : 'incoming'}-message-${message.id}'),
      alignment: isOwn ? Alignment.centerRight : Alignment.centerLeft,
      child: FractionallySizedBox(
        widthFactor: .9,
        alignment: isOwn ? Alignment.centerRight : Alignment.centerLeft,
        child: Align(
          alignment: isOwn ? Alignment.centerRight : Alignment.centerLeft,
          child: Padding(
              padding: const EdgeInsets.only(bottom: 20),
              child: GestureDetector(
                onLongPressStart: onMenu,
                onSecondaryTapDown: (details) => onMenu(LongPressStartDetails(
                    globalPosition: details.globalPosition,
                    localPosition: details.localPosition)),
                child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: isOwn
                        ? CrossAxisAlignment.end
                        : CrossAxisAlignment.start,
                    children: [
                      FutureBuilder<String>(
                          future: senderName,
                          builder: (context, snapshot) => Padding(
                              padding:
                                  const EdgeInsets.only(left: 2, bottom: 6),
                              child: Text(
                                  snapshot.data ??
                                      message.personEmail ??
                                      'Unknown sender',
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelMedium
                                      ?.copyWith(
                                          fontWeight: FontWeight.w600,
                                          color: colors.onSurfaceVariant)))),
                      Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                              color: isOwn
                                  ? colors.primaryContainer
                                  : colors.surfaceContainerHigh,
                              borderRadius: BorderRadius.only(
                                  topLeft: Radius.circular(isOwn ? 14 : 4),
                                  topRight: Radius.circular(isOwn ? 4 : 14),
                                  bottomLeft: const Radius.circular(14),
                                  bottomRight: const Radius.circular(14))),
                          child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (body.isNotEmpty)
                                  MessageBody(
                                      text: message.text,
                                      markdown: message.markdown,
                                      html: message.html,
                                      enabled: renderMarkdown,
                                      style: (Theme.of(context)
                                                  .textTheme
                                                  .bodyMedium ??
                                              const TextStyle())
                                          .copyWith(
                                              height: 1.55,
                                              color: isOwn
                                                  ? colors.onPrimaryContainer
                                                  : colors.onSurface)),
                                if (files.isNotEmpty)
                                  Padding(
                                      padding: EdgeInsets.only(
                                          top: body.isEmpty ? 0 : 10),
                                      child: MessageAttachments(files: files)),
                              ])),
                      if (message.created != null)
                        Padding(
                            padding: const EdgeInsets.only(
                                top: 6, left: 2, right: 2),
                            child: Text(_time(message.created!.toLocal()),
                                style: Theme.of(context)
                                    .textTheme
                                    .labelSmall
                                    ?.copyWith(
                                        color: colors.onSurfaceVariant))),
                    ]),
              )),
        ),
      ),
    );
  }
}
