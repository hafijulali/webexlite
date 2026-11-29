import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';

/// Shared by the conversation and legacy standalone send route.
class MessageComposer extends StatefulWidget {
  final String roomId;
  final String? roomTitle;
  final VoidCallback? onSent;
  const MessageComposer(
      {super.key, required this.roomId, this.roomTitle, this.onSent});
  @override
  State<MessageComposer> createState() => _MessageComposerState();
}

class _MessageComposerState extends State<MessageComposer> {
  final _controller = TextEditingController();
  bool _sending = false;
  bool _failed = false;
  int _roomGeneration = 0;

  @override
  void didUpdateWidget(covariant MessageComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId) {
      _roomGeneration++;
      _controller.clear();
      _sending = false;
      _failed = false;
    }
  }

  Future<void> _send() async {
    final draft = _controller.text;
    if (_sending || draft.trim().isEmpty || widget.roomId.isEmpty) return;
    final generation = _roomGeneration;
    final onSent = widget.onSent;
    setState(() {
      _sending = true;
      _failed = false;
    });
    try {
      final result = await context
          .read<WebexApis>()
          .postMessage({'roomId': widget.roomId, 'text': draft});
      // Never discard a draft until the server confirms a created message.
      if (result['id'] == null) throw StateError('Message was not confirmed');
      if (!mounted || generation != _roomGeneration) return;
      _controller.clear();
      setState(() => _sending = false);
      onSent?.call();
    } catch (_) {
      if (!mounted || generation != _roomGeneration) return;
      setState(() {
        _sending = false;
        _failed = true;
      });
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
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
    _controller.dispose();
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
                    child: Focus(
                        onKeyEvent: _onKey,
                        child: TextField(
                          key: const ValueKey('message-draft'),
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
                        ))),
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
