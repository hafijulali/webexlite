import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import '../../../core/services/room_participants.dart';
import '../../../init.dart' show currentAccountGeneration;
import '../mention_draft.dart';
import 'participant_picker.dart';

/// Shared by the conversation and legacy standalone send route.
class MessageComposer extends StatefulWidget {
  final String roomId;
  final String? roomTitle;
  final String? parentId;
  final VoidCallback? onSent;
  const MessageComposer(
      {super.key,
      required this.roomId,
      this.roomTitle,
      this.parentId,
      this.onSent});
  @override
  State<MessageComposer> createState() => _MessageComposerState();
}

class _MessageComposerState extends State<MessageComposer> {
  final _controller = MentionDraftController();
  late final _focus = FocusNode(onKeyEvent: _onKey);
  bool _sending = false;
  bool _failed = false;
  int _roomGeneration = 0;
  WebexApis? _api;
  int? _accountGeneration;
  List<RoomParticipant>? _participants;
  bool _loadingParticipants = false;
  bool _participantsFailed = false;
  int _selectedParticipant = 0;
  String? _dismissedQuery;
  String? _lastQuery;
  bool _resetting = false;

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
    }
  }

  void _resetDraft() {
    _roomGeneration++;
    _resetting = true;
    _controller.clear();
    _resetting = false;
    _sending = false;
    _failed = false;
    _participants = null;
    _loadingParticipants = false;
    _participantsFailed = false;
    _selectedParticipant = 0;
    _dismissedQuery = null;
    _lastQuery = null;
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
        .take(50)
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
    if (_lastQuery != _queryKey) _selectedParticipant = 0;
    _lastQuery = _queryKey;
    if (_pickerOpen &&
        _participants == null &&
        !_loadingParticipants &&
        !_participantsFailed) {
      _loadParticipants();
    }
    setState(() {});
  }

  Future<void> _loadParticipants() async {
    final api = _api;
    if (api == null || _loadingParticipants) return;
    final generation = _roomGeneration;
    final account = currentAccountGeneration;
    final room = widget.roomId;
    bool current() =>
        mounted &&
        generation == _roomGeneration &&
        account == currentAccountGeneration &&
        identical(api, _api);
    setState(() {
      _loadingParticipants = true;
      _participantsFailed = false;
    });
    try {
      final people = await RoomParticipants(api).load(room, isCurrent: current);
      if (!current()) return;
      setState(() {
        _participants = people;
        _loadingParticipants = false;
      });
    } catch (_) {
      if (!current()) return;
      setState(() {
        _participantsFailed = true;
        _loadingParticipants = false;
      });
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
        oldWidget.parentId != widget.parentId ||
        _accountGeneration != currentAccountGeneration) {
      _accountGeneration = currentAccountGeneration;
      _resetDraft();
    }
  }

  Future<void> _send() async {
    final draft = _controller.text;
    if (_accountGeneration != currentAccountGeneration) {
      _accountGeneration = currentAccountGeneration;
      setState(_resetDraft);
      return;
    }
    if (_sending || draft.trim().isEmpty || widget.roomId.isEmpty) return;
    final generation = _roomGeneration;
    final onSent = widget.onSent;
    setState(() {
      _sending = true;
      _failed = false;
    });
    try {
      final result = await _api!.postMessage(_controller.message(
          roomId: widget.roomId, parentId: widget.parentId));
      // Never discard a draft until the server confirms a created message.
      if (result['id'] == null) throw StateError('Message was not confirmed');
      if (!mounted ||
          generation != _roomGeneration ||
          _accountGeneration != currentAccountGeneration) {
        return;
      }
      _controller.clear();
      setState(() => _sending = false);
      onSent?.call();
    } catch (_) {
      if (!mounted ||
          generation != _roomGeneration ||
          _accountGeneration != currentAccountGeneration) {
        return;
      }
      setState(() {
        _sending = false;
        _failed = true;
      });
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
              if (_pickerOpen)
                ParticipantPicker(
                    people: _suggestions,
                    selected: _selectedParticipant,
                    loading: _loadingParticipants,
                    failed: _participantsFailed,
                    onPick: _pickParticipant,
                    onRetry: _loadParticipants),
              if (_failed)
                Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(children: [
                      Expanded(
                          child: Text('Message not sent. Your draft is saved.',
                              style: TextStyle(color: colors.error))),
                      TextButton(onPressed: _send, child: const Text('Retry')),
                    ])),
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Expanded(
                    child: TextField(
                  key: const ValueKey('message-draft'),
                  focusNode: _focus,
                  controller: _controller,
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
