import 'dart:async';

import 'package:flutter/foundation.dart' show mapEquals;
import '../../../core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import '../../../core/services/app_logging.dart';
import '../../../core/services/focused_chats.dart';
import '../../../core/services/room_participants.dart';
import '../../../core/services/message_drafts.dart';
import '../../../init.dart'
    show
        currentAccountGeneration,
        accountPreferencesDatabase,
        accountCoordinator,
        databaseRestoreInProgress,
        databaseRestoreNeedsRecovery;
import '../mention_draft.dart';
import 'participant_picker.dart';

/// Shared by the conversation and legacy standalone send route.
class MessageComposer extends StatefulWidget {
  final String roomId;
  final String? roomTitle;
  final String? parentId;
  final VoidCallback? onSent;
  final VoidCallback? onCancelReply;
  const MessageComposer(
      {super.key,
      required this.roomId,
      this.roomTitle,
      this.parentId,
      this.onCancelReply,
      this.onSent});
  @override
  State<MessageComposer> createState() => _MessageComposerState();
}

class _MessageComposerState extends State<MessageComposer> {
  final _controller = MentionDraftController();
  late final _focus = FocusNode(onKeyEvent: _onKey);
  // The keyboard can report an edit before the next frame makes this read-only.
  late final _sendInputFormatter = TextInputFormatter.withFunction(
      (previous, next) => _sending ? previous : next);
  bool _sending = false;
  bool _failed = false;
  bool _traceDraftAfterClear = false;
  int _roomGeneration = 0;
  int _targetGeneration = 0;
  WebexApis? _api;
  DraftLease? _draftLease;
  String? _draftRevision;
  StreamSubscription<StoredMessageDraft?>? _draftChanges;
  DraftTarget get _draftTarget =>
      DraftTarget(widget.roomId, parentId: widget.parentId);
  int? _accountGeneration;
  List<RoomParticipant>? _participants;
  Timer? _participantsExpiry;
  bool _loadingParticipants = false;
  bool _participantsFailed = false;
  int _selectedParticipant = 0;
  String? _dismissedQuery;
  String? _lastQuery;
  bool _resetting = false;
  int _visibleParticipants = 50;
  bool _participantsStale = false;
  Timer? _demandRefreshCooldown;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_draftChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = context.watch<WebexApis>();
    if (!identical(_api, api) ||
        _accountGeneration != currentAccountGeneration) {
      final hadSession = _api != null;
      _api = api;
      _accountGeneration = currentAccountGeneration;
      if (hadSession) _resetDraft();
      _restoreTargetDraft();
    }
  }

  void _restoreTargetDraft() {
    _draftChanges?.cancel();
    _draftChanges = null;
    _draftLease = null;
    _draftRevision = null;
    final owner = accountCoordinator?.currentContext;
    final box = owner?.storage.boxes['drafts'];
    if (owner == null ||
        box == null ||
        !identical(owner.api, _api) ||
        databaseRestoreInProgress.value ||
        databaseRestoreNeedsRecovery) {
      return;
    }
    _draftLease = messageDrafts.leaseFor(owner.uid, box);
    final lease = _draftLease;
    if (lease == null) return;
    final generation = _roomGeneration;
    _draftChanges = lease.watch(_draftTarget).listen((stored) {
      if (!mounted ||
          !lease.isCurrent ||
          generation != _roomGeneration ||
          _accountGeneration != currentAccountGeneration ||
          stored?.revision == _draftRevision) {
        return;
      }
      setState(() => _applyStoredDraft(stored));
      _traceDraftReturn(AppDebugEvent.messageDraftWatchAfterClear);
    });
    _applyStoredDraft(lease.read(_draftTarget));
    if (_controller.text.isNotEmpty) {
      logAppDebug(AppDebugEvent.messageDraftHydrate, AppDebugOutcome.complete);
    }
  }

  void _traceDraftReturn(AppDebugEvent source) {
    if (!_traceDraftAfterClear || _controller.text.isEmpty) return;
    _traceDraftAfterClear = false;
    logAppDebug(source, AppDebugOutcome.complete);
  }

  void _applyStoredDraft(StoredMessageDraft? stored) {
    _resetting = true;
    if (stored == null) {
      _controller.clear();
    } else {
      _controller.restoreDraft(stored.snapshot);
    }
    _resetting = false;
    _draftRevision = stored?.revision;
  }

  void _resetDraft() {
    _roomGeneration++;
    _traceDraftAfterClear = false;
    _draftChanges?.cancel();
    _draftChanges = null;
    _draftLease = null;
    _draftRevision = null;
    _resetting = true;
    _controller.clear();
    _resetting = false;
    _sending = false;
    _failed = false;
    _participants = null;
    _participantsExpiry?.cancel();
    _loadingParticipants = false;
    _participantsFailed = false;
    _selectedParticipant = 0;
    _dismissedQuery = null;
    _lastQuery = null;
    _visibleParticipants = 50;
    _participantsStale = false;
    _demandRefreshCooldown?.cancel();
  }

  String? get _queryKey {
    final query = _controller.query;
    return query == null ? null : '${query.start}/${query.end}/${query.text}';
  }

  bool get _pickerOpen =>
      !_sending && _queryKey != null && _queryKey != _dismissedQuery;

  List<RoomParticipant> get _suggestions {
    final query = _controller.query?.text.trim().toLowerCase() ?? '';
    return (_participants ?? const <RoomParticipant>[])
        .where((person) =>
            person.name.toLowerCase().contains(query) ||
            person.email.toLowerCase().contains(query))
        .take(_visibleParticipants)
        .toList();
  }

  void _draftChanged() {
    if (_resetting || !mounted) return;
    if (_accountGeneration != currentAccountGeneration) {
      _accountGeneration = currentAccountGeneration;
      _resetDraft();
      setState(() {});
      return;
    }
    _draftRevision =
        _draftLease?.write(_draftTarget, _controller.draftSnapshot());
    if (_lastQuery != _queryKey) {
      _selectedParticipant = 0;
      _visibleParticipants = 50;
    }
    _lastQuery = _queryKey;
    if (_pickerOpen &&
        (_participants == null || _participantsStale) &&
        !_loadingParticipants) {
      if (_participantsFailed) {
        _refreshParticipantsOnDemand();
      } else {
        _loadParticipants();
      }
    } else if (_pickerOpen && _participants != null && _suggestions.isEmpty) {
      _refreshParticipantsOnDemand();
    }
    setState(() {});
  }

  void _refreshParticipantsOnDemand() {
    if (_loadingParticipants) return;
    if (_demandRefreshCooldown?.isActive == true) return;
    _demandRefreshCooldown = Timer(const Duration(seconds: 30), () {});
    _loadParticipants(refresh: true);
  }

  void _participantsScrolled() {
    final query = _controller.query?.text.trim().toLowerCase() ?? '';
    final count = (_participants ?? const <RoomParticipant>[])
        .where((person) =>
            person.name.toLowerCase().contains(query) ||
            person.email.toLowerCase().contains(query))
        .length;
    if (count > _visibleParticipants) {
      setState(() => _visibleParticipants += 50);
    } else {
      _refreshParticipantsOnDemand();
    }
  }

  Future<void> _loadParticipants({bool refresh = false}) async {
    final api = _api;
    if (api == null || _loadingParticipants) return;
    final generation = _roomGeneration;
    final account = currentAccountGeneration;
    final preferences = accountPreferencesDatabase;
    final room = widget.roomId;
    bool current() =>
        mounted &&
        generation == _roomGeneration &&
        account == currentAccountGeneration &&
        identical(preferences, accountPreferencesDatabase) &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery &&
        identical(api, _api);
    setState(() {
      _loadingParticipants = true;
      _participantsFailed = false;
    });
    try {
      final loader = RoomParticipants(api);
      var freshCache = false;
      final people = await loader
          .load(room, isCurrent: current, refresh: refresh, onCached: (people) {
        freshCache =
            DateTime.now().difference(loader.fetchedAt!) < RoomParticipants.ttl;
        if (current()) setState(() => _participants = people);
      });
      if (!current()) return;
      _participantsExpiry?.cancel();
      final remaining = loader.fetchedAt!
          .add(RoomParticipants.ttl)
          .difference(DateTime.now());
      _participantsExpiry =
          Timer(remaining.isNegative ? Duration.zero : remaining, () {
        if (!current()) return;
        setState(() {
          _participantsStale = true;
          _participantsFailed = false;
        });
        if (_pickerOpen) _loadParticipants(refresh: true);
      });
      setState(() {
        _participants = people;
        _participantsStale = false;
        _loadingParticipants = false;
      });
      if (!refresh && freshCache && _pickerOpen && _suggestions.isEmpty) {
        _refreshParticipantsOnDemand();
      }
    } catch (_) {
      if (!current()) return;
      setState(() {
        _participantsFailed = true;
        _participantsStale = true;
        _loadingParticipants = false;
      });
      if (_demandRefreshCooldown?.isActive != true) {
        _demandRefreshCooldown = Timer(const Duration(seconds: 30), () {});
      }
    }
  }

  void _pickParticipant(RoomParticipant person) {
    if (_accountGeneration != currentAccountGeneration) {
      _accountGeneration = currentAccountGeneration;
      setState(_resetDraft);
      return;
    }
    _controller.choose(person);
    _focus.requestFocus();
  }

  @override
  void didUpdateWidget(covariant MessageComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        _accountGeneration != currentAccountGeneration) {
      _accountGeneration = currentAccountGeneration;
      _resetDraft();
      _restoreTargetDraft();
    } else if (oldWidget.parentId != widget.parentId) {
      _targetGeneration++;
      _traceDraftAfterClear = false;
      if (_draftLease != null) {
        _resetDraft();
        _restoreTargetDraft();
      }
      _failed = false;
      _focus.requestFocus();
    }
  }

  Future<void> _send() async {
    final draft = _controller.text;
    if (_accountGeneration != currentAccountGeneration) {
      logAppDebug(AppDebugEvent.messageSendAccount, AppDebugOutcome.stale);
      _accountGeneration = currentAccountGeneration;
      setState(_resetDraft);
      return;
    }
    if (_sending || draft.trim().isEmpty || widget.roomId.isEmpty) return;
    final generation = _roomGeneration;
    final accountGeneration = _accountGeneration;
    final onSent = widget.onSent;
    final targetGeneration = _targetGeneration;
    final sentLease = _draftLease;
    final sentRevision = _draftRevision;
    final sentTarget = _draftTarget;
    setState(() {
      _sending = true;
      _failed = false;
    });
    _traceDraftAfterClear = false;
    final readOnlyFrame = WidgetsBinding.instance.endOfFrame;
    bool isSameSession() =>
        mounted &&
        generation == _roomGeneration &&
        _accountGeneration == currentAccountGeneration;
    final clock = appDebugLoggingEnabled ? (Stopwatch()..start()) : null;
    void trace(AppDebugEvent event, AppDebugOutcome outcome) {
      if (clock != null) logAppDebug(event, outcome);
    }

    trace(AppDebugEvent.messageSend, AppDebugOutcome.started);
    var outcome = AppDebugOutcome.failed;
    try {
      final sentMessage = _controller.message(
          roomId: sentTarget.roomId, parentId: sentTarget.parentId);
      final result = await _api!.postMessage(sentMessage);
      final confirmed = result['id'] != null;
      trace(AppDebugEvent.messageSendConfirmation,
          confirmed ? AppDebugOutcome.complete : AppDebugOutcome.unavailable);
      // Never discard a draft until the server confirms a created message.
      if (!confirmed) throw StateError('Message was not confirmed');
      clock?.stop();
      outcome = AppDebugOutcome.complete;
      final sameSession = isSameSession();
      if (sameSession) {
        unawaited(recordFocusedChat(sentTarget.roomId, sent: true)
            .catchError((Object _) {}));
      }
      final sameTarget = mounted &&
          generation == _roomGeneration &&
          _targetGeneration == targetGeneration;
      final comparePayload = sameSession && sameTarget;
      final clearDraft = comparePayload &&
          mapEquals(
              sentMessage,
              _controller.message(
                  roomId: sentTarget.roomId, parentId: sentTarget.parentId));
      trace(
          AppDebugEvent.messageSendAccount,
          accountGeneration == currentAccountGeneration
              ? AppDebugOutcome.matched
              : AppDebugOutcome.stale);
      trace(AppDebugEvent.messageSendTarget,
          sameTarget ? AppDebugOutcome.matched : AppDebugOutcome.stale);
      trace(
          AppDebugEvent.messageSendPayload,
          clearDraft
              ? AppDebugOutcome.matched
              : comparePayload
                  ? AppDebugOutcome.different
                  : AppDebugOutcome.skipped);
      // The editor can return to the submitted content after an IME update.
      // If the composer moved on, only its original revision can be cleared.
      final revision = clearDraft ? _draftRevision : sentRevision;
      final cleared = revision == null
          ? null
          : sentLease?.clearIfRevision(sentTarget, revision);
      trace(
          AppDebugEvent.messageSendStoredClear,
          cleared == null
              ? AppDebugOutcome.skipped
              : cleared
                  ? AppDebugOutcome.complete
                  : AppDebugOutcome.stale);
      if (!clearDraft) {
        trace(AppDebugEvent.messageSendFieldClear, AppDebugOutcome.skipped);
      }
      if (!sameSession) return;
      if (clearDraft) {
        trace(AppDebugEvent.messageSendFieldClear, AppDebugOutcome.started);
        _applyStoredDraft(null);
        final empty = _controller.text.isEmpty;
        trace(AppDebugEvent.messageSendFieldClear,
            empty ? AppDebugOutcome.complete : AppDebugOutcome.failed);
        _traceDraftAfterClear = clock != null && empty;
      }
      // A fast confirmation must still retire the old keyboard connection.
      await readOnlyFrame;
      if (!isSameSession()) return;
      setState(() => _sending = false);
      onSent?.call();
    } catch (_) {
      if (!isSameSession()) return;
      setState(() {
        _sending = false;
        _failed = _targetGeneration == targetGeneration;
      });
    } finally {
      logAppDebug(AppDebugEvent.messageSend, outcome, clock: clock);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (_accountGeneration != currentAccountGeneration) {
      _accountGeneration = currentAccountGeneration;
      setState(_resetDraft);
      return KeyEventResult.handled;
    }
    if (_controller.value.composing.isValid &&
        !_controller.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    if (_pickerOpen) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        if (event is KeyDownEvent) setState(() => _dismissedQuery = _queryKey);
        return KeyEventResult.handled;
      }
      final people = _suggestions;
      if (event.logicalKey == LogicalKeyboardKey.arrowDown ||
          event.logicalKey == LogicalKeyboardKey.arrowUp) {
        if (people.isNotEmpty &&
            (event is KeyDownEvent || event is KeyRepeatEvent)) {
          final direction =
              event.logicalKey == LogicalKeyboardKey.arrowDown ? 1 : -1;
          setState(() => _selectedParticipant =
              (_selectedParticipant + direction) % people.length);
        }
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.enter &&
          !HardwareKeyboard.instance.isShiftPressed) {
        if (event is KeyDownEvent && people.isNotEmpty) {
          _pickParticipant(people[_selectedParticipant % people.length]);
        }
        return KeyEventResult.handled;
      }
    }
    if (event.logicalKey != LogicalKeyboardKey.enter ||
        HardwareKeyboard.instance.isShiftPressed ||
        _controller.value.composing.isValid) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) _send();
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _draftChanges?.cancel();
    _demandRefreshCooldown?.cancel();
    _participantsExpiry?.cancel();
    _controller.removeListener(_draftChanged);
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
          color: colors.surface,
          border: Border(top: BorderSide(color: colors.outlineVariant))),
      child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (widget.parentId != null)
                Row(children: [
                  const Expanded(child: Text('Replying in thread')),
                  if (widget.onCancelReply != null)
                    IconButton(
                        tooltip: 'Cancel thread reply',
                        onPressed: widget.onCancelReply,
                        icon: const Icon(Icons.close, size: 18)),
                ]),
              if (_pickerOpen)
                ParticipantPicker(
                    people: _suggestions,
                    selected: _selectedParticipant,
                    loading: _loadingParticipants,
                    failed: _participantsFailed,
                    onPick: _pickParticipant,
                    onRetry: () => _loadParticipants(refresh: true),
                    onNearEnd: _participantsScrolled),
              if (_failed)
                Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(children: [
                      Expanded(
                          child: Text(
                              'Message not sent. Your draft is still here.',
                              style: TextStyle(color: colors.error))),
                      TextButton(onPressed: _send, child: const Text('Retry')),
                    ])),
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Expanded(
                    child: TextField(
                  key: const ValueKey('message-draft'),
                  focusNode: _focus,
                  controller: _controller,
                  inputFormatters: [_sendInputFormatter],
                  onChanged: (_) => _traceDraftReturn(
                      AppDebugEvent.messageDraftInputAfterClear),
                  readOnly: _sending,
                  minLines: 1,
                  maxLines: 6,
                  textCapitalization: TextCapitalization.sentences,
                  keyboardType: TextInputType.multiline,
                  decoration: InputDecoration(
                      hintText: widget.roomTitle == null
                          ? 'Write a message'
                          : 'Message ${widget.roomTitle}',
                      filled: true,
                      fillColor: colors.surfaceContainer,
                      contentPadding: const EdgeInsets.all(14),
                      border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none)),
                )),
                const SizedBox(width: 8),
                ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _controller,
                    builder: (context, value, _) => IconButton.filled(
                          tooltip: 'Send message',
                          constraints:
                              const BoxConstraints(minWidth: 48, minHeight: 48),
                          onPressed: _sending ||
                                  value.text.trim().isEmpty ||
                                  widget.roomId.isEmpty
                              ? null
                              : _send,
                          icon: _sending
                              ? SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                      strokeWidth: 2, color: colors.primary))
                              : const Icon(Icons.send_outlined, size: 21),
                        )),
              ]),
            ]),
          )),
    );
  }
}
