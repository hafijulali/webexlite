import 'dart:async';
import 'dart:convert';
import 'package:cryptography/dart.dart' show DartSha256;
import '../../core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:packer/navigation/navigate.dart';
import 'package:packer/widgets/wdigets.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import '../../core/constants/constants.dart';
import '../../core/services/mercury_events.dart';
import '../../core/services/local_unread.dart';
import '../../core/services/saved_messages.dart' show FollowUpReminder;
import '../../core/services/person_cache.dart';
import '../../core/services/message_notifications.dart';
import '../../custom/widgets/overlay.dart';
import '../../custom/widgets/anchored_context_menu.dart';
import '../../custom/widgets/room_favorite_menu_item.dart';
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

class _VerifiedSessionIdentity {
  const _VerifiedSessionIdentity(
      this.generation, this.box, this.credentialFingerprint, this.account);
  final int generation;
  final Object? box;
  final String? credentialFingerprint;
  final Map<String, dynamic> account;
}

// Successful /me responses belong to this exact runtime, never an imported
// legacy `me` row. Expando keys do not keep retired API sessions alive.
final _verifiedSessionIdentities = Expando<_VerifiedSessionIdentity>();

class MessagesPage extends StatefulWidget {
  final String roomId;
  final String roomTitle;
  final String roomType;
  final Room? room;
  final bool embedded;
  final bool isActive;
  final VoidCallback? onBack;
  final MessageNotifications? notifications;
  final Message? initialMessage;
  final Set<String>? savedMessageIds;
  const MessagesPage(
      {required this.roomId,
      required this.roomTitle,
      required this.roomType,
      this.room,
      this.embedded = false,
      this.isActive = true,
      this.onBack,
      this.notifications,
      this.initialMessage,
      this.savedMessageIds,
      super.key});
  @override
  State<MessagesPage> createState() => _MessagesPageState();
}

class _MessagesPageState extends State<MessagesPage>
    with WidgetsBindingObserver {
  bool _savedMessagesLoading = false;
  final _searchController = TextEditingController();
  final _scrollController = ScrollController();
  final _contextScrollController = ScrollController();
  final _searchScrollController = ScrollController();
  final _people = <String, Future<String>>{};
  final _peopleRetryAt = <String, DateTime>{};
  (WebexApis, int, Object?)? _peopleOwner;
  StreamSubscription<Map<String, dynamic>>? _mercurySubscription;
  Map<String, dynamic>? _account;
  // Classification may use the canonical account's saved identity. This is
  // deliberately not a claim that /people/me has been freshly verified.
  int? _identityAccountGeneration;
  bool _accountRequested = false;
  bool _accountError = false;
  bool _renderMarkdown = true;
  int _renderingGeneration = currentAccountGeneration;
  bool _searching = false;
  String? _submittedQuery;
  String? _replyThreadId;
  late MessageThreads _threads;
  LocalUnread? _unread;
  final _renderedMessages = <String, Message>{};
  final _messageAnchors = <String, GlobalKey>{};
  final _viewportKey = GlobalKey();
  bool _unreadPickerOpen = false;
  Route<dynamic>? _unreadRoute;
  PopupRoute<dynamic>? _conversationMenuRoute;
  final _favoriteComposerKey = GlobalKey();
  int _favoriteConfirmationRevision = 0;
  WebexApis? _boundApi;
  int _jumpRevision = 0;
  bool _jumpLoading = false;
  String? _highlightedMessage;
  MessageThreads? _contextThreads;
  List<Message>? _contextMessages;
  bool _restoreHistoryOnContextExit = false;
  MessageThreads get _displayThreads => _contextThreads ?? _threads;
  MessagesState? _renderedState;
  bool _readScheduled = false;
  AppLifecycleState? _lifecycle;
  late final MessageNotifications _notifications;

  @override
  void initState() {
    super.initState();
    _lifecycle = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    _notifications = widget.notifications ?? messageNotifications;
    _boundApi = context.read<WebexApis>();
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
    _searchScrollController.addListener(_loadMoreSearchIfNeeded);
    _contextScrollController.addListener(_scheduleRead);
    _mercurySubscription =
        context.read<WebexApis?>()?.mercuryMessages.listen((frame) {
      if (mounted && mercuryEventAffectsRoom(frame, widget.roomId)) {
        _refresh(refreshThreads: false);
      }
    });
    _loadRoom();
    if (widget.savedMessageIds != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_showSavedMessages());
      });
    }
    final initial = widget.initialMessage;
    if (initial != null && initial.roomId == widget.roomId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _jumpToMessage(initial);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = context.read<WebexApis>();
    if (!identical(api, _boundApi)) {
      _dismissConversationMenu();
      _boundApi = api;
      _clearTargetContext();
      _renderedMessages.clear();
      _messageAnchors.clear();
      _account = null;
      _identityAccountGeneration = null;
      _accountRequested = false;
      _accountError = false;
      _threads.dispose();
      _createThreads();
      _loadRoom();
    }
    final unread = context.read<LocalUnread?>();
    if (!identical(_unread, unread)) {
      _unread?.removeListener(_unreadChanged);
      _unread = unread;
      _unread?.addListener(_unreadChanged);
    }
    _requestAccount();
    _scheduleRead();
  }

  void _unreadChanged() {
    if (mounted) setState(() {});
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
    if (!mounted || !_identityKnown || _readScheduled || _unread == null) {
      return;
    }
    _readScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readScheduled = false;
      if (!mounted ||
          isRoomBlocked(widget.roomId) ||
          !_identityKnown ||
          !widget.isActive ||
          _unreadPickerOpen ||
          _jumpLoading ||
          _submittedQuery != null ||
          (_lifecycle != null && _lifecycle != AppLifecycleState.resumed) ||
          !(ModalRoute.of(context)?.isCurrent ?? true) ||
          _renderedState == null ||
          !identical(context.read<MessagesBloc>().state, _renderedState)) {
        return;
      }
      final viewport = _viewportKey.currentContext?.findRenderObject();
      if (viewport is! RenderBox || !viewport.attached || !viewport.hasSize) {
        return;
      }
      final viewportRect = viewport.localToGlobal(Offset.zero) & viewport.size;
      final visible = _renderedMessages.values.where((message) {
        if (_isOwn(message)) return false;
        final box =
            _messageAnchors[message.id]?.currentContext?.findRenderObject();
        return box is RenderBox &&
            box.attached &&
            box.hasSize &&
            (box.localToGlobal(Offset.zero) & box.size).overlaps(viewportRect);
      }).toList();
      _unread?.acknowledgeRendered(widget.roomId, visible);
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
    _scheduleRead();
    if (!mounted ||
        _contextMessages != null ||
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

  void _requestAccount() {
    if (_accountRequested) return;
    _accountRequested = true;
    unawaited(_loadAccount());
  }

  String? _credentialFingerprint(WebexApis api) {
    try {
      final accessToken = api.token?.accessToken;
      return accessToken == null
          ? null
          : base64UrlEncode(
              const DartSha256().hashSync(utf8.encode(accessToken)).bytes);
    } on NoSuchMethodError {
      return null;
    } on UnimplementedError {
      return null;
    } on UnsupportedError {
      return null;
    }
  }

  Future<void> _loadAccount() async {
    final generation = currentAccountGeneration;
    final api = context.read<WebexApis>();
    final identityBox = currentUserDatabase;
    final credentialFingerprint = _credentialFingerprint(api);
    var remembered = _verifiedSessionIdentities[api];
    if (remembered != null &&
        (remembered.generation != generation ||
            remembered.credentialFingerprint != credentialFingerprint ||
            !identical(remembered.box, identityBox) ||
            (identityBox != null && !identityBox.isOpen) ||
            databaseRestoreInProgress.value ||
            databaseRestoreNeedsRecovery)) {
      _verifiedSessionIdentities[api] = null;
      remembered = null;
    }
    final coordinator = accountCoordinator;
    final canonical = coordinator?.currentContext;
    final localOwner = canonical != null &&
            coordinator?.activeUid == canonical.uid &&
            canonical.uid == canonical.account.uid &&
            identical(canonical.api, api) &&
            canonical.account.userId.trim().isNotEmpty
        ? canonical
        : null;
    if (localOwner != null) {
      // Seed ownership synchronously before the first timeline frame.
      // Optional metadata refresh does not gate the saved account.
      _account = {
        'id': localOwner.account.userId,
        if (localOwner.account.userEmail != null)
          'emails': [localOwner.account.userEmail!],
        if (localOwner.account.displayName != null)
          'displayName': localOwner.account.displayName,
      };
      _identityAccountGeneration = generation;
      _renderMarkdown = _readMarkdownPreference();
    } else if (remembered != null) {
      _account = Map<String, dynamic>.of(remembered.account);
      _identityAccountGeneration = generation;
      _renderMarkdown = _readMarkdownPreference();
    }
    final expectedId = localOwner?.account.userId ?? remembered?.account['id'];
    bool isCurrent() =>
        mounted &&
        generation == currentAccountGeneration &&
        identical(api, context.read<WebexApis>()) &&
        identical(identityBox, currentUserDatabase) &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery &&
        (localOwner == null ||
            (accountCoordinator?.activeUid == localOwner.uid &&
                accountCoordinator?.currentContext?.uid == localOwner.uid &&
                identical(accountCoordinator?.currentContext?.api, api)));
    // Unknown identity needs /me only for ownership classification, not for
    // displaying messages or sending with the already-authenticated API.
    try {
      final account = await (localOwner == null
              ? api.getMe()
              : PersonCache(api).load(self: true, isCurrent: isCurrent))
          .timeout(const Duration(seconds: 15));
      if (!isCurrent()) return;
      if (localOwner == null &&
          _credentialFingerprint(api) != credentialFingerprint) {
        if (!_identityKnown) setState(() => _accountError = true);
        return;
      }
      final id = account['id'];
      if (id is! String || id.trim().isEmpty) {
        throw const FormatException('Missing account identity');
      }
      // Another mounted conversation can establish this session's identity
      // while our /me is in flight. The first verified owner remains binding.
      final verifiedNow = _verifiedSessionIdentities[api];
      final currentProof = verifiedNow != null &&
          verifiedNow.generation == generation &&
          verifiedNow.credentialFingerprint == credentialFingerprint &&
          identical(verifiedNow.box, identityBox);
      final resolvedId = _identityKnown ? _account!['id'] : expectedId;
      if ((resolvedId != null && id != resolvedId) ||
          (currentProof && id != verifiedNow.account['id'])) {
        throw const FormatException(
            'Account identity does not match its owner');
      }
      setState(() {
        final emails = {
          ..._identityEmails(_account),
          ..._identityEmails(account),
        };
        final displayName = account['displayName'];
        _account = {
          'id': id,
          'emails': emails.toList(),
          if (displayName is String && displayName.trim().isNotEmpty)
            'displayName': displayName
          else if (_account?['displayName'] is String)
            'displayName': _account!['displayName'],
        };
        _identityAccountGeneration = generation;
        _accountError = false;
        _renderMarkdown = _readMarkdownPreference();
        if (localOwner == null) {
          _verifiedSessionIdentities[api] = _VerifiedSessionIdentity(
              generation,
              identityBox,
              credentialFingerprint,
              Map<String, dynamic>.unmodifiable({
                'id': id,
                'emails': List<String>.unmodifiable(emails),
                if (_account?['displayName'] is String)
                  'displayName': _account!['displayName'],
              }));
        }
      });
    } catch (_) {
      if (isCurrent() && !_identityKnown) {
        setState(() => _accountError = true);
      }
    }
  }

  String? get _markdownPreferenceKey {
    if (_identityAccountGeneration != currentAccountGeneration) return null;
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
    // Without a canonical or /me identity, a toggle affects this view only.
    // Never bind an arbitrary legacy cached identity to persisted settings.
    if (key != null) {
      unawaited(_saveMarkdownPreference(key, _renderMarkdown));
    }
  }

  Future<void> _saveMarkdownPreference(String key, bool enabled) async {
    final box = accountPreferencesDatabase ?? settingsDatabase;
    final generation = currentAccountGeneration;
    try {
      if (!mounted ||
          databaseRestoreInProgress.value ||
          generation != currentAccountGeneration) {
        return;
      }
      await box?.put(key, enabled);
    } catch (_) {
      // An unavailable settings store must not prevent reading this chat.
    }
  }

  bool get _identityKnown =>
      _identityAccountGeneration == currentAccountGeneration &&
      _account?['id'] is String &&
      (_account!['id'] as String).trim().isNotEmpty &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;

  bool _isOwn(Message message) {
    if (!_identityKnown) return false;
    final id = _account?['id'];
    if (id is String && id.isNotEmpty && message.personId == id) return true;
    final email = message.personEmail?.trim().toLowerCase();
    if (email == null || email.isEmpty) return false;
    return _identityEmails(_account).contains(email);
  }

  Iterable<String> _identityEmails(Map<String, dynamic>? account) {
    final multiple = account?['emails'];
    return <String>[
      if (account?['email'] is String) account!['email'] as String,
      if (multiple is List) ...multiple.whereType<String>(),
    ]
        .map((value) => value.trim().toLowerCase())
        .where((value) => value.isNotEmpty);
  }

  Future<String> _getPersonDisplayName(String? email) {
    if (email == null || email.isEmpty) return Future.value('Unknown sender');
    final key = email.trim().toLowerCase();
    final api = context.read<WebexApis>();
    final owner =
        (api, currentAccountGeneration, peopleDatabase ?? deferredPeopleCache);
    if (_peopleOwner != owner) {
      _peopleOwner = owner;
      _people.clear();
      _peopleRetryAt.clear();
    }
    final cache = PersonCache(api);
    final retryAt = _peopleRetryAt[key];
    if (retryAt != null && !DateTime.now().isBefore(retryAt)) {
      _people.remove(key);
    }
    return _people.putIfAbsent(key, () async {
      bool current() => _ownsPeopleCache(owner);
      final cached = cache.hasDeferredStore
          ? await cache.readDisplayName(key)
          : cache.read(email: key);
      if (!current()) return email;
      if (cached != null) {
        _peopleRetryAt.remove(key);
        return _personDisplayName(cached.data, email);
      }
      try {
        final row = await cache.load(email: key, isCurrent: current);
        if (current()) _peopleRetryAt.remove(key);
        return _personDisplayName(row, email);
      } catch (_) {
        if (current()) {
          _peopleRetryAt[key] = DateTime.now().add(const Duration(seconds: 30));
        }
        return email;
      }
    });
  }

  bool _ownsPeopleCache((WebexApis, int, Object?) owner) =>
      mounted &&
      owner == _peopleOwner &&
      owner.$2 == currentAccountGeneration &&
      identical(owner.$1, context.read<WebexApis>()) &&
      identical(owner.$3, peopleDatabase ?? deferredPeopleCache) &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;

  String _personDisplayName(Map<String, dynamic> row, String email) {
    final name = row['displayName'];
    return name is String && name.isNotEmpty ? name : email;
  }

  void _refreshPeople() {
    final owner = _peopleOwner;
    if (owner == null || !_ownsPeopleCache(owner)) return;
    final cache = PersonCache(owner.$1);
    for (final email in _people.keys.toList()) {
      unawaited(cache
          .load(
              email: email,
              force: true,
              isCurrent: () => _ownsPeopleCache(owner))
          .then<void>((row) {
        if (!_ownsPeopleCache(owner)) return;
        setState(() {
          _peopleRetryAt.remove(email);
          _people[email] = Future.value(_personDisplayName(row, email));
        });
      }, onError: (Object _) {}));
    }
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
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.isActive != widget.isActive) {
      _favoriteConfirmationRevision++;
    }
    if (oldWidget.isActive && !widget.isActive) {
      _dismissConversationMenu();
      _clearTargetContext();
    }
    if (oldWidget.roomId != widget.roomId) {
      _dismissConversationMenu();
      _clearTargetContext();
      _replyThreadId = null;
      _renderMarkdown = _readMarkdownPreference();
      _renderedMessages.clear();
      _messageAnchors.clear();
      _renderedState = null;
      _threads.dispose();
      _createThreads();
      _searchController.clear();
      _searching = false;
      _submittedQuery = null;
      _loadRoom();
    }
    if (widget.initialMessage != null &&
        widget.initialMessage?.id != oldWidget.initialMessage?.id &&
        widget.initialMessage!.roomId == widget.roomId) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _jumpToMessage(widget.initialMessage!);
      });
    }
    _scheduleRead();
  }

  @override
  void dispose() {
    _clearTargetContext();
    _notifications.untrackVisibleRoom(this);
    WidgetsBinding.instance.removeObserver(this);
    _unread?.removeListener(_unreadChanged);
    _mercurySubscription?.cancel();
    _threads.dispose();
    _searchController.dispose();
    _scrollController.dispose();
    _contextScrollController.dispose();
    _searchScrollController.dispose();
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
    final store = savedMessages;
    final isSaved = store?.savedForRoom(widget.roomId)
            .any((item) => item.messageId == message.id) ==
        true;
    showAnchoredContextMenu(context, details: details, items: [
      if (store != null)
        ContextMenuItem(
            icon: isSaved ? Icons.bookmark_remove_outlined : Icons.bookmark_add_outlined,
            label: isSaved ? 'Remove from Saved' : 'Save message',
            onTap: () => _toggleSavedMessage(message, isSaved)),
      if (store != null)
        ContextMenuItem(
            icon: Icons.notifications_active_outlined,
            label: 'Remind Me',
            onTap: () => _createReminder(message)),
      for (final reminder in (store?.activeRemindersForRoom(widget.roomId) ??
              const <FollowUpReminder>[])
          .where((item) => item.messageId == message.id))
        ContextMenuItem(
            icon: Icons.check_circle_outline,
            label: 'Complete reminder',
            onTap: () => _completeReminder(reminder.id)),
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

  Future<void> _toggleSavedMessage(Message message, bool isSaved) async {
    final store = savedMessages;
    if (store == null) return;
    try {
      if (isSaved) {
        await store.removeSavedMessage(widget.roomId, message.id);
      } else {
        await store.saveMessage(widget.roomId, message.id);
      }
      if (mounted) {
        setState(() {});
        showSnackbar(isSaved ? 'Removed from Saved' : 'Saved message');
      }
    } catch (_) {
      if (mounted) showSnackbar('Could not save this message.');
    }
  }

  Future<void> _createReminder(Message message) async {
    final store = savedMessages;
    if (store == null) return;
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: now.add(const Duration(days: 1)),
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(now.add(const Duration(days: 1))),
    );
    if (time == null || !mounted) return;
    final dueAt = DateTime(date.year, date.month, date.day, time.hour, time.minute);
    if (!dueAt.isAfter(DateTime.now())) {
      showSnackbar('Choose a future reminder time.');
      return;
    }
    try {
      await store.setReminder(
          roomId: widget.roomId, messageId: message.id, dueAt: dueAt);
      if (mounted) {
        setState(() {});
        showSnackbar('Reminder added');
      }
    } catch (_) {
      if (mounted) showSnackbar('Could not set reminder.');
    }
  }

  Future<void> _completeReminder(String id) async {
    final store = savedMessages;
    if (store == null) return;
    try {
      await store.completeReminder(id);
      if (mounted) {
        setState(() {});
        showSnackbar('Reminder completed');
      }
    } catch (_) {
      if (mounted) showSnackbar('Could not complete reminder.');
    }
  }

  void _clearTargetContext() {
    final route = _unreadRoute;
    _unreadRoute = null;
    _unreadPickerOpen = false;
    if (route != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive) route.navigator?.removeRoute(route);
      });
    }
    _jumpRevision++;
    _jumpLoading = false;
    _highlightedMessage = null;
    _contextMessages = null;
    _restoreHistoryOnContextExit = false;
    _contextThreads?.dispose();
    _contextThreads = null;
  }

  Future<void> _showUnread() async {
    final room = widget.roomId;
    final unread = _unread;
    if (unread == null) return;
    final generation = currentAccountGeneration;
    final api = context.read<WebexApis>();
    bool isCurrentConversation() =>
        mounted &&
        room == widget.roomId &&
        generation == currentAccountGeneration &&
        identical(unread, _unread) &&
        identical(api, context.read<WebexApis>());

    await unread.prepareUnreadMessages(room);
    if (!mounted ||
        !isCurrentConversation() ||
        _unreadPickerOpen ||
        unread.unreadPreviews(room).isEmpty) {
      return;
    }
    _unreadPickerOpen = true;
    final selected = await showModalBottomSheet<Message>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (sheetContext) {
          _unreadRoute = ModalRoute.of(sheetContext);
          bool canMarkRead() =>
              sheetContext.mounted &&
              isCurrentConversation() &&
              widget.isActive;

          return SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(sheetContext).height * .65,
              child: Column(children: [
                Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text('Unread messages',
                        style: Theme.of(sheetContext).textTheme.titleLarge)),
                Expanded(
                  child: ListenableBuilder(
                    listenable: unread,
                    builder: (context, _) {
                      final messages = unread.unreadPreviews(room);
                      if (messages.isEmpty) {
                        return const Center(child: Text('No unread messages'));
                      }
                      Widget buildList(double bottomPadding) =>
                          ListView.builder(
                            padding: EdgeInsets.only(bottom: bottomPadding),
                            itemCount: messages.length,
                            itemBuilder: (_, index) {
                              final message = messages.elementAt(index);
                              if (message == null) {
                                return const SizedBox.shrink();
                              }
                              final preview = MessageBody.plainText(
                                  text: message.text,
                                  markdown: message.markdown,
                                  html: message.html);
                              return ListTile(
                                key: ValueKey(message.id),
                                leading:
                                    const Icon(Icons.mark_chat_unread_outlined),
                                title: Text(
                                    preview.isEmpty ? 'Attachment' : preview,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis),
                                subtitle: Text([
                                  message.personEmail ?? 'Message',
                                  if (message.parentId?.isNotEmpty == true)
                                    'Reply',
                                  if (message.updated != null) 'Edited',
                                  if (message.created != null)
                                    '${_date(message.created!.toLocal())} ${_time(message.created!.toLocal())}',
                                ].join(' · ')),
                                trailing: IconButton(
                                  tooltip: 'Mark as read',
                                  icon:
                                      const Icon(Icons.mark_chat_read_outlined),
                                  onPressed: () {
                                    if (!canMarkRead()) return;
                                    unread.acknowledgeRendered(room, [message]);
                                  },
                                ),
                                onTap: () =>
                                    Navigator.pop(sheetContext, message),
                              );
                            },
                          );

                      const bottomGap = 16.0;
                      const rowClearance = 12.0;
                      const sideGap = 16.0;
                      const horizontalPadding = 16.0;
                      const verticalPadding = 12.0;
                      const iconSize = 18.0;
                      const iconGap = 8.0;
                      const readLabel = 'Mark as read';
                      final labelStyle = Theme.of(context).textTheme.labelLarge;
                      return LayoutBuilder(builder: (context, constraints) {
                        // Leave room for the button even when its label wraps.
                        final label = TextPainter(
                          text: TextSpan(text: readLabel, style: labelStyle),
                          textDirection: Directionality.of(context),
                          textScaler: MediaQuery.textScalerOf(context),
                        )..layout(
                            maxWidth: (constraints.maxWidth -
                                    2 * (sideGap + horizontalPadding) -
                                    iconSize -
                                    iconGap)
                                .clamp(0.0, double.infinity));
                        final buttonHeight =
                            (label.height + 2 * verticalPadding)
                                .clamp(48.0, double.infinity);
                        label.dispose();
                        return Stack(
                          fit: StackFit.expand,
                          children: [
                            buildList(bottomGap + buttonHeight + rowClearance),
                            Positioned(
                              bottom: bottomGap,
                              left: sideGap,
                              right: sideGap,
                              child: Align(
                                alignment: Alignment.bottomCenter,
                                child: Semantics(
                                  hint: 'Marks the unread messages listed in '
                                      'this conversation as read',
                                  child: FilledButton(
                                    style: FilledButton.styleFrom(
                                      fixedSize: Size.fromHeight(buttonHeight),
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: horizontalPadding,
                                          vertical: verticalPadding),
                                      tapTargetSize:
                                          MaterialTapTargetSize.shrinkWrap,
                                      elevation: 3,
                                    ),
                                    onPressed: () {
                                      if (!canMarkRead()) return;
                                      // Use the sheet's listed versions, including
                                      // offscreen rows, even if a newer observation
                                      // has arrived and the sheet has yet to rebuild.
                                      final snapshot = messages
                                          .whereType<Message>()
                                          .toList();
                                      unread.acknowledgeRendered(
                                          room, snapshot);
                                    },
                                    child: const Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(Icons.mark_chat_read_outlined,
                                            size: iconSize),
                                        SizedBox(width: iconGap),
                                        Flexible(child: Text(readLabel)),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        );
                      });
                    },
                  ),
                ),
              ]),
            ),
          );
        });
    _unreadPickerOpen = false;
    _unreadRoute = null;
    if (!isCurrentConversation()) return;
    if (selected != null) {
      await _jumpToMessage(selected);
    } else {
      _scheduleRead();
    }
  }

  Future<void> _jumpToMessage(Message selected) async {
    final revision = ++_jumpRevision;
    final room = widget.roomId;
    final generation = currentAccountGeneration;
    final api = context.read<WebexApis>();
    bool current() =>
        mounted &&
        revision == _jumpRevision &&
        room == widget.roomId &&
        widget.isActive &&
        generation == currentAccountGeneration &&
        identical(api, context.read<WebexApis>());
    setState(() => _jumpLoading = true);
    try {
      // Revalidate the selected version: a stale local preview is not proof
      // that a message still exists or still belongs to this conversation.
      final target = Message.fromJson(await api
          .getMessage(selected.id, roomId: room)
          .timeout(const Duration(seconds: 15)));
      if (!current()) return;
      if (target.id != selected.id || target.roomId != room) {
        throw StateError('Message unavailable');
      }
      final parentId = target.parentId;
      Message? parent;
      if (parentId != null && parentId.isNotEmpty) {
        for (final group in _threads.groups) {
          if (group.id == parentId) parent = group.original;
        }
        if (parent == null) {
          try {
            final candidate = Message.fromJson(await api
                .getMessage(parentId, roomId: room)
                .timeout(const Duration(seconds: 15)));
            if (candidate.id == parentId &&
                candidate.roomId == room &&
                candidate.parentId?.isNotEmpty != true) {
              parent = candidate;
            }
          } catch (_) {
            // The reply itself was verified. A deleted or temporarily
            // inaccessible parent must not make that unread reply unreachable.
          }
        }
        if (!current()) return;
      }
      if (!mounted || !current()) return;
      final anchor = _messageAnchors[target.id]?.currentContext ??
          (parentId == null ? null : _messageAnchors[parentId]?.currentContext);
      final state = context.read<MessagesBloc>().state;
      final sameVersion = state is MessagesLoaded &&
          state.messages.any((m) =>
              m.id == target.id &&
              jsonEncode(m.toJson()) == jsonEncode(target.toJson()));
      if (anchor == null ||
          !sameVersion ||
          _submittedQuery != null ||
          _contextMessages != null) {
        // Bounded context injection materializes this exact parent + reply,
        // without consuming normal room/reply pagination or guessing offsets
        // for unbuilt lazy-list children. Returning restores the normal list.
        _contextThreads?.dispose();
        _contextThreads = MessageThreads(api: api, roomId: room)
          ..addListener(_threadChanged);
        _contextMessages = [if (parent != null) parent, target];
        _contextThreads!.updateMessages(_contextMessages!);
        if (parentId != null && parentId.isNotEmpty) {
          _contextThreads!.thread(parentId).expanded = true;
        }
      } else if (parent != null) {
        _threads.thread(parent.id).expanded = true;
      }
      setState(() {
        _highlightedMessage = target.id;
        _jumpLoading = false;
        if (_submittedQuery != null) {
          _restoreHistoryOnContextExit = true;
          _submittedQuery = null;
          _searchController.clear();
          _searching = false;
        }
      });
      if (!current()) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!current()) return;
      final targetContext = _messageAnchors[target.id]?.currentContext;
      if (targetContext == null || !targetContext.mounted) {
        throw StateError('Message could not be displayed');
      }
      await Scrollable.ensureVisible(targetContext,
          alignment: .5, duration: const Duration(milliseconds: 250));
      if (current()) _scheduleRead();
    } catch (_) {
      if (!mounted || !current()) return;
      setState(() => _jumpLoading = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: const Text('Message unavailable. Please try again.'),
          action: SnackBarAction(
              label: 'Retry', onPressed: () => _jumpToMessage(selected))));
    }
  }

  Future<void> _showSavedMessages() async {
    final ids = widget.savedMessageIds;
    if (ids == null || ids.isEmpty) return;
    if (_savedMessagesLoading) return;
    _savedMessagesLoading = true;
    final api = context.read<WebexApis>();
    final room = widget.roomId;
    final generation = currentAccountGeneration;
    try {
      final loaded = await Future.wait(ids.map((id) async {
        try {
          final row = Message.fromJson(await api
              .getMessage(id, roomId: room)
              .timeout(const Duration(seconds: 15)));
          return row.id == id && row.roomId == room ? row : null;
        } catch (_) {
          return null;
        }
      }));
      if (!mounted ||
          generation != currentAccountGeneration ||
          !identical(api, context.read<WebexApis>()) ||
          room != widget.roomId) {
        return;
      }
      final messages = loaded.whereType<Message>().toList()
        ..sort((a, b) => (b.created ?? DateTime(0))
            .compareTo(a.created ?? DateTime(0)));
      if (messages.isEmpty) {
        showSnackbar('Saved messages are unavailable.');
        return;
      }
      setState(() {
        _contextThreads?.dispose();
        _contextThreads = MessageThreads(api: api, roomId: room)
          ..addListener(_threadChanged);
        _contextMessages = messages;
        _submittedQuery = null;
        _restoreHistoryOnContextExit = false;
        _searchController.clear();
        _searching = false;
      });
      if (mounted) _scheduleRead();
    } catch (_) {
      if (mounted) showSnackbar('Could not load saved messages.');
    } finally {
      _savedMessagesLoading = false;
    }
  }

  void _openSavedMessage(Message message) => _jumpToMessage(message);

  void _dismissConversationMenu() {
    final route = _conversationMenuRoute;
    _conversationMenuRoute = null;
    if (route == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
  }

  PopupMenuItem<String> _favoriteMenuItem() {
    final roomId = widget.roomId;
    final room = widget.room;
    final revision = _favoriteConfirmationRevision;
    return roomFavoriteMenuItem<String>(
      context,
      room?.id == roomId
          ? room!
          : Room(
              id: roomId,
              title: widget.roomTitle,
              type: widget.roomType,
              creatorId: '',
              created: ''),
      displayTitle: widget.roomTitle,
      isCurrent: () => widget.isActive && widget.roomId == roomId,
      canConfirm: () => _favoriteConfirmationRevision == revision,
      confirmationBottomInset: () {
        final composer = _favoriteComposerKey.currentContext;
        final height = composer?.size?.height ?? 0;
        return (height - MediaQuery.paddingOf(context).bottom)
            .clamp(0.0, height)
            .toDouble();
      },
      onMenuRoute: (route) => _conversationMenuRoute = route,
    );
  }

  AppBar _header() {
    final colors = Theme.of(context).colorScheme;
    final compact = MediaQuery.sizeOf(context).width < 600;
    final showBack = !widget.embedded || widget.onBack != null;
    final unread = _unread;
    final roomId = widget.roomId;
    final hasUnread = unread?.hasUnread(roomId) ?? false;
    final unreadWarning = unread?.persistenceWarning(roomId);
    return AppBar(
      automaticallyImplyLeading: false,
      leading: showBack
          ? IconButton(
              tooltip: 'Back to messages',
              onPressed: widget.onBack ?? () => Navigator.maybePop(context),
              icon: const BackButtonIcon())
          : null,
      titleSpacing: showBack ? 0 : 20,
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
        if (unreadWarning != null && unread != null)
          IconButton(
            tooltip: unreadWarning,
            icon: const Icon(Icons.warning_amber_rounded),
            onPressed: () =>
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(unreadWarning),
              action: SnackBarAction(
                label: 'Retry',
                onPressed: () => unawaited(unread.retryPersistence(roomId)),
              ),
            )),
          ),
        if (!compact)
          IconButton(
              tooltip: 'Unread messages',
              icon: const Icon(Icons.mark_chat_unread_outlined),
              onPressed: hasUnread ? _showUnread : null),
        IconButton(
            tooltip: 'Search conversation',
            icon: const Icon(Icons.search),
            onPressed: () => setState(() => _searching = !_searching)),
        PopupMenuButton<String>(
            tooltip: 'Conversation options',
            onSelected: (action) {
              if (action == 'unread') _showUnread();
              if (action == 'refresh') {
                _refreshPeople();
                _refresh();
              }
              if (action == 'markdown') _toggleMarkdown();
              if (action == 'profile') {
                Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                        builder: (_) => ProfilePage(roomId: widget.roomId)));
              }
              if (action == 'settings') {
                safePushNamed(context, Constants().settingsPageRoute);
              }
            },
            itemBuilder: (_) => [
                  if (compact)
                    PopupMenuItem(
                        value: 'unread',
                        enabled: hasUnread,
                        child: const Row(children: [
                          Icon(Icons.mark_chat_unread_outlined, size: 20),
                          SizedBox(width: 12),
                          Text('Unread messages'),
                        ])),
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
                  if (widget.roomId.isNotEmpty) _favoriteMenuItem(),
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
                              _clearTargetContext();
                              _searchController.clear();
                              _submittedQuery = null;
                              setState(() => _searching = false);
                              _refresh();
                            })),
                    onSubmitted: (query) {
                      _clearTargetContext();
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
    final blocks = blockDatabase;
    if (blocks == null || !blocks.isOpen) return _buildConversation(context);
    return ValueListenableBuilder(
      valueListenable: blocks.listenable(keys: [widget.roomId]),
      builder: (context, _, __) {
        if (isRoomBlocked(widget.roomId)) {
          _renderedState = null;
          return Scaffold(appBar: widget.embedded ? null : AppBar());
        }
        return _buildConversation(context);
      },
    );
  }

  Widget _buildConversation(BuildContext context) {
    if (_renderingGeneration != currentAccountGeneration) {
      _dismissConversationMenu();
      _clearTargetContext();
      _renderedMessages.clear();
      _messageAnchors.clear();
      _renderingGeneration = currentAccountGeneration;
      _replyThreadId = null;
      _renderMarkdown = true;
      _account = null;
      _identityAccountGeneration = null;
      _accountRequested = false;
      _accountError = false;
    }
    _requestAccount();
    // Depend on route visibility, including a covering route being popped.
    ModalRoute.isCurrentOf(context);
    _renderedState = null;
    Constants().currentPageRoute =
        '${Constants().messagesPageRoute} ${widget.roomTitle}';
    return Scaffold(
        appBar: _header(),
        body: Column(children: [
          if (_jumpLoading)
            Row(children: [
              const Expanded(child: LinearProgressIndicator()),
              TextButton(
                  onPressed: () => setState(() {
                        _jumpRevision++;
                        _jumpLoading = false;
                      }),
                  child: const Text('Cancel jump')),
            ]),
          if (_contextMessages != null)
            Row(children: [
              const SizedBox(width: 16),
              const Expanded(child: Text('Message context')),
              TextButton(
                  onPressed: () {
                    final restore = _restoreHistoryOnContextExit;
                    setState(_clearTargetContext);
                    if (restore) {
                      context
                          .read<MessagesBloc>()
                          .add(LoadMessages(widget.roomId));
                    }
                  },
                  child: const Text('Back to conversation')),
            ]),
      if (widget.savedMessageIds != null && _contextMessages == null)
        const Padding(
          padding: EdgeInsets.only(left: 16, top: 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text('Saved messages'),
          ),
        ),
          Expanded(child: BlocBuilder<MessagesBloc, MessagesState>(
              builder: (context, networkState) {
            // A verified target can be displayed even if history is slow or
            // unavailable. It must not depend on the unrelated history GET.
            final state = _contextMessages != null &&
                    networkState is! MessagesLoaded
                ? MessagesLoaded(messages: _contextMessages!, hasMore: false)
                : networkState;
            if (state is MessagesSearchLoaded && _submittedQuery != null) {
              return _searchResults(state);
            }
            if (state is MessagesLoaded) {
              if (databaseRestoreInProgress.value ||
                  databaseRestoreNeedsRecovery) {
                return const Center(
                    child: Text('Conversation unavailable during restore.'));
              }
              // A direct jump needs its target anchor immediately. The ordinary
              // timeline can wait for ownership when no verified ID is local.
              if (!_identityKnown &&
                  !_accountError &&
                  !_jumpLoading &&
                  _contextMessages == null &&
                  _highlightedMessage == null &&
                  state.messages.isNotEmpty) {
                return const Center(child: Text('Preparing conversation…'));
              }
              _renderedState = networkState;
              _scheduleRead();
              WidgetsBinding.instance
                  .addPostFrameCallback((_) => _loadOlderIfNeeded());
              return Column(children: [
                if (!_identityKnown && _accountError)
                  MaterialBanner(
                      forceActionsBelow: true,
                      content: const Text(
                          'Account details unavailable. Message ownership is not yet verified.'),
                      actions: [
                        TextButton(
                            onPressed: () => setState(() {
                                  _accountError = false;
                                  _accountRequested = false;
                                }),
                            child: const Text('Retry account')),
                      ]),
                if (state.isRefreshing) const LinearProgressIndicator(),
                if (state.refreshError != null)
                  MaterialBanner(content: Text(state.refreshError!), actions: [
                    TextButton(onPressed: _refresh, child: const Text('Retry')),
                  ]),
                if (_identityKnown && state.deleteError != null)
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
                Expanded(
                    child: SizedBox(key: _viewportKey, child: _thread(state))),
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
          KeyedSubtree(
            key: _favoriteComposerKey,
            child: MessageComposer(
                key: ValueKey('composer-${widget.roomId}'),
                roomId: widget.roomId,
                roomTitle: widget.roomTitle,
                parentId: _replyThreadId,
                onCancelReply: () => setState(() => _replyThreadId = null),
                onSent: _refresh),
          ),
        ]));
  }

  void _loadMoreSearchIfNeeded() {
    if (!_searchScrollController.hasClients ||
        _searchScrollController.position.extentAfter > 240 ||
        _submittedQuery == null) {
      return;
    }
    final state = context.read<MessagesBloc>().state;
    if (state is MessagesSearchLoaded &&
        state.hasMore &&
        !state.isLoadingMore &&
        !state.isSearching &&
        state.paginationError == null) {
      context.read<MessagesBloc>().add(const LoadMoreSearchMessages());
    }
  }

  Widget _searchResults(MessagesSearchLoaded state) {
    return Column(children: [
      if (state.isSearching) const LinearProgressIndicator(),
      Expanded(
          child: ListView.builder(
        key: ValueKey('message-search-${widget.roomId}-${state.query}'),
        controller: _searchScrollController,
        itemCount: state.messages.length + 1,
        itemBuilder: (context, index) {
          if (index == state.messages.length) {
            return Padding(
                padding: const EdgeInsets.all(16),
                child: Column(children: [
                  if (state.messages.isEmpty && !state.isSearching)
                    const Text('No matching messages'),
                  if (state.paginationError != null)
                    Text(state.paginationError!),
                  if (state.isLoadingMore)
                    const CircularProgressIndicator()
                  else if (state.hasMore && !state.isSearching)
                    TextButton.icon(
                        onPressed: () => context
                            .read<MessagesBloc>()
                            .add(const LoadMoreSearchMessages()),
                        icon: const Icon(Icons.search),
                        label: Text(state.paginationError == null
                            ? 'Search older messages'
                            : 'Retry search')),
                ]));
          }
          final message = state.messages[index];
          final created = message.created?.toLocal();
          final preview = MessageBody.plainText(
              text: message.text,
              markdown: message.markdown,
              html: message.html);
          return ListTile(
            key: ValueKey('message-search-result-${message.id}'),
            leading: const Icon(Icons.chat_bubble_outline),
            title: Text(preview.isNotEmpty ? preview : 'Attachment',
                maxLines: 3, overflow: TextOverflow.ellipsis),
            subtitle: Text([
              if (message.personEmail != null) message.personEmail!,
              if (created != null) '${_date(created)} ${_time(created)}'
            ].join(' · ')),
            onTap: () => _jumpToMessage(message),
          );
        },
      )),
    ]);
  }

  Widget _thread(MessagesLoaded state) {
    final preferences = accountPreferencesDatabase ?? settingsDatabase;
    if (preferences == null || !preferences.isOpen) {
      return _threadContents(state, expandThreads: false);
    }
    final key = Constants().expandMessageThreadsSettingsKey;
    return StreamBuilder(
      stream: preferences.watch(key: key),
      builder: (context, _) => _threadContents(state,
          expandThreads: preferences.isOpen && preferences.get(key) == true),
    );
  }

  Widget _threadContents(MessagesLoaded state, {required bool expandThreads}) {
    final threads = _displayThreads;
    final visibleMessages = widget.savedMessageIds == null ||
            _contextMessages != null
        ? (_contextMessages ?? state.messages)
        : state.messages
            .where((message) => widget.savedMessageIds!.contains(message.id))
            .toList();
    threads.updateMessages(visibleMessages,
        deletedIds: state.deletedMessageIds, expandThreads: expandThreads);
    final groups = threads.groups;
    if (groups.isEmpty) {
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
        key: PageStorageKey(
            'thread-${widget.roomId}-${_contextMessages != null ? 'context' : 'history'}'),
        controller: _contextMessages != null
            ? _contextScrollController
            : _scrollController,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
        itemCount: groups.length + 1,
        itemBuilder: (context, index) {
          if (index == groups.length) {
            return _contextMessages == null && state.hasMore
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

  Widget _bubble(Message message, {Widget? metadataAction}) {
    _renderedMessages[message.id] = message;
    _scheduleRead();
    final own = _isOwn(message);
    final bubble = AnimatedContainer(
        key: _messageAnchors.putIfAbsent(message.id, () => GlobalKey()),
        duration: const Duration(milliseconds: 200),
        decoration: BoxDecoration(
            color: _highlightedMessage == message.id
                ? Theme.of(context)
                    .colorScheme
                    .primaryContainer
                    .withValues(alpha: .55)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(12)),
        child: KeyedSubtree(
            key: _highlightedMessage == message.id
                ? ValueKey('unread-target-${message.id}')
                : null,
            child: _MessageBubble(
                message: message,
                renderMarkdown: _renderMarkdown,
                isOwn: own,
                ownershipKnown: _identityKnown,
                metadataAction: metadataAction,
                senderName: own && _account?['displayName'] is String
                    ? Future.value(_account!['displayName'] as String)
                    : _getPersonDisplayName(message.personEmail),
                onMenu: (details) => _messageMenu(message, details))));
    if (widget.savedMessageIds == null) return bubble;
    return GestureDetector(
      key: ValueKey('open-saved-message-${message.id}'),
      onTap: () => _openSavedMessage(message),
      child: bubble,
    );
  }

  ButtonStyle get _metadataActionStyle => TextButton.styleFrom(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      minimumSize: const Size(48, 48),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      textStyle: Theme.of(context).textTheme.labelSmall);

  Widget _replyButton(String threadId) => TextButton(
      key: ValueKey('reply-to-$threadId'),
      style: _metadataActionStyle,
      onPressed: () => setState(() => _replyThreadId = threadId),
      child: const Text('Reply'));

  Widget _threadToggle(MessageThreadGroup group) {
    final thread = _displayThreads.thread(group.id);
    return TextButton(
        style: _metadataActionStyle,
        onPressed: () {
          if (thread.expanded && _replyThreadId == group.id) {
            setState(() => _replyThreadId = null);
          }
          _displayThreads.open(group.id);
        },
        child: Text(thread.expanded ? 'Hide replies' : 'View replies'));
  }

  Widget _threadGroup(MessageThreadGroup group) {
    final threads = _displayThreads;
    final thread = threads.thread(group.id);
    if (group.original == null &&
        !thread.loadingParent &&
        thread.parentError == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(threads, _displayThreads)) {
          threads.loadParent(group.id);
        }
      });
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (group.original != null)
        _bubble(group.original!,
            metadataAction: thread.expanded || threads.hasThread(group.id)
                ? _threadToggle(group)
                : _replyButton(group.id))
      else
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            const Icon(Icons.chat_bubble_outline, size: 18),
            const SizedBox(width: 8),
            const Expanded(child: Text('Original message unavailable')),
            if (thread.parentError != null)
              TextButton(
                  onPressed: () => threads.loadParent(group.id),
                  child: const Text('Retry original')),
          ]),
        ),
      if (group.original == null)
        Align(alignment: Alignment.centerLeft, child: _threadToggle(group)),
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
                                  : () => threads.loadReplies(group.id,
                                      more: thread.retryMore),
                              child: const Text('Retry replies'))),
                    ] else if (thread.nextLink != null)
                      Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton(
                              onPressed: thread.loading
                                  ? null
                                  : () =>
                                      threads.loadReplies(group.id, more: true),
                              child: const Text('Load older replies'))),
                    for (final reply in group.replies)
                      _bubble(reply,
                          metadataAction: reply.id == group.replies.last.id
                              ? _replyButton(group.id)
                              : null),
                  ],
                )),
          ),
        ),
      if (thread.expanded && group.replies.isEmpty)
        Align(
            alignment: group.original != null && _isOwn(group.original!)
                ? Alignment.centerRight
                : Alignment.centerLeft,
            child: _replyButton(group.id)),
    ]);
  }
}

void showImages(BuildContext context, List<String> urls,
        {int initialIndex = 0}) =>
    openOverlay(context, urls, initialIndex: initialIndex);

class _MessageBubble extends StatelessWidget {
  final Message message;
  final bool isOwn;
  final bool ownershipKnown;
  final bool renderMarkdown;
  final Future<String> senderName;
  final ValueChanged<LongPressStartDetails> onMenu;
  final Widget? metadataAction;
  const _MessageBubble(
      {required this.message,
      required this.isOwn,
      required this.ownershipKnown,
      required this.renderMarkdown,
      required this.senderName,
      this.metadataAction,
      required this.onMenu});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final body = MessageBody.plainText(
        text: message.text, markdown: message.markdown, html: message.html);
    final files = message.files ?? const <String>[];
    final alignment = isOwn ? Alignment.centerRight : Alignment.centerLeft;
    return Semantics(
        label: ownershipKnown ? null : 'Message ownership unverified',
        child: Align(
          key: ValueKey(
              '${!ownershipKnown ? 'neutral' : isOwn ? 'own' : 'incoming'}-message-${message.id}'),
          alignment: alignment,
          child: FractionallySizedBox(
            widthFactor: .9,
            alignment: alignment,
            child: Align(
              alignment: alignment,
              child: Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: GestureDetector(
                    onLongPressStart: onMenu,
                    onSecondaryTapDown: (details) => onMenu(
                        LongPressStartDetails(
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
                                              color:
                                                  colors.onSurfaceVariant)))),
                          Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                  color: !ownershipKnown
                                      ? colors.surfaceContainer
                                      : isOwn
                                          ? colors.primaryContainer
                                          : colors.surfaceContainerHigh,
                                  borderRadius: BorderRadius.only(
                                      topLeft: Radius.circular(
                                          !ownershipKnown || isOwn ? 14 : 4),
                                      topRight: Radius.circular(
                                          !ownershipKnown || !isOwn ? 14 : 4),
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
                                                      ? colors
                                                          .onPrimaryContainer
                                                      : colors.onSurface)),
                                    if (files.isNotEmpty)
                                      Padding(
                                          padding: EdgeInsets.only(
                                              top: body.isEmpty ? 0 : 10),
                                          child:
                                              MessageAttachments(files: files)),
                                  ])),
                          if (message.created != null || metadataAction != null)
                            Padding(
                                padding: const EdgeInsets.only(
                                    top: 6, left: 2, right: 2),
                                child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (message.created != null)
                                        Text(_time(message.created!.toLocal()),
                                            style: Theme.of(context)
                                                .textTheme
                                                .labelSmall
                                                ?.copyWith(
                                                    color: colors
                                                        .onSurfaceVariant)),
                                      if (metadataAction != null) ...[
                                        if (message.created != null)
                                          const SizedBox(width: 4),
                                        metadataAction!,
                                      ],
                                    ])),
                        ]),
                  )),
            ),
          ),
        ));
  }
}
