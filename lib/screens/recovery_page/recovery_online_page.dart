import '../../core/theme/material_compat.dart';

import '../../core/services/recovery_online_reader.dart';

/// No local storage, retained session, background sync, or message actions.
class RecoveryOnlinePage extends StatefulWidget {
  const RecoveryOnlinePage({super.key, this.signIn});

  final Future<RecoveryOnlineReader?> Function()? signIn;

  @override
  State<RecoveryOnlinePage> createState() => _RecoveryOnlinePageState();
}

class _RecoveryOnlinePageState extends State<RecoveryOnlinePage> {
  RecoveryOnlineReader? _reader;
  RecoveryOnlineRow? _room;
  RecoveryOnlineResult? _page;
  var _busy = false;
  String? _status;

  Future<void> _load({Uri? next, RecoveryOnlineRow? room}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final reader = _reader ?? await widget.signIn?.call();
      if (!mounted) {
        if (reader != _reader) reader?.close();
        return;
      }
      if (reader == null) {
        setState(() => _status = 'Webex sign-in was canceled.');
        return;
      }
      _reader = reader;
      final page = room == null
          ? await reader.spaces(next)
          : await reader.messages(room.id, next);
      if (mounted) {
        setState(() {
          _room = room;
          _page = page;
        });
      }
    } on RecoveryOnlineFailure catch (error) {
      if (!mounted) return;
      if (error.authenticationRequired) {
        _reader?.close();
        _reader = null;
      }
      setState(() => _status = error.authenticationRequired
          ? 'Webex sign-in expired. Start a new read-only session.'
          : 'Webex could not load this page. Try again.');
    } catch (_) {
      if (mounted) {
        setState(() => _status = 'Webex could not load this page. Try again.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _reader?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final page = _page;
    final room = _room;
    return Scaffold(
      appBar: AppBar(title: const Text('Read-only online')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          if (widget.signIn == null)
            const Text('Webex sign-in for recovery needs a separately '
                'configured read-only integration and secure token exchange.'),
          if (widget.signIn != null && _reader == null)
            FilledButton(
                onPressed: _busy ? null : () => _load(),
                child: const Text('Sign in to Webex')),
          if (_busy) const LinearProgressIndicator(),
          if (_status != null) Text(_status!),
          if (room != null) ...[
            TextButton(
                onPressed: _busy ? null : () => _load(),
                child: const Text('Back to spaces')),
            Text(room.text),
          ],
          if (page != null && _reader != null) ...[
            if (page.rows.isEmpty)
              Text(room == null ? 'No spaces found.' : 'No messages found.'),
            for (final row in page.rows)
              if (room == null)
                ListTile(
                    title: Text(row.text),
                    onTap: _busy ? null : () => _load(room: row))
              else
                ListTile(title: Text(row.text)),
            if (page.next != null)
              OutlinedButton(
                  onPressed:
                      _busy ? null : () => _load(next: page.next, room: room),
                  child: const Text('Next page')),
          ],
        ],
      ),
    );
  }
}
