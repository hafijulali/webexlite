import 'package:file_picker/file_picker.dart';
import '../../../core/theme/material_compat.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';

import '../../../core/services/message_attachments.dart';
import '../../../init.dart' as app;

typedef AttachmentDownloader = Future<void> Function(AttachmentFile file);

class MessageAttachments extends StatelessWidget {
  const MessageAttachments(
      {super.key, required this.files, this.store, this.downloader});
  final List<String> files;
  final WebexAttachmentStore? store;
  final AttachmentDownloader? downloader;

  @override
  Widget build(BuildContext context) {
    if (files.isEmpty) return const SizedBox.shrink();
    return OutlinedButton(
      style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          minimumSize: const Size(0, 36),
          visualDensity: VisualDensity.compact),
      onPressed: () {
        final loader = store ??
            WebexAttachmentStore.forApi(
                context.read<WebexApis>(),
                app.currentAccountGeneration,
                () => app.currentAccountGeneration);
        showDialog<void>(
            context: context,
            builder: (context) => Dialog(
                insetPadding: const EdgeInsets.all(16),
                child: ConstrainedBox(
                    constraints:
                        const BoxConstraints(maxWidth: 600, maxHeight: 650),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Padding(
                          padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
                          child: Row(children: [
                            Expanded(
                                child: Text('Attachments (${files.length})',
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleLarge)),
                            IconButton(
                                tooltip: 'Close',
                                onPressed: () => Navigator.pop(context),
                                icon: const Icon(Icons.close))
                          ])),
                      Flexible(
                          child: ListView.separated(
                              shrinkWrap: true,
                              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                              itemCount: files.length,
                              separatorBuilder: (_, __) =>
                                  const Divider(height: 24),
                              itemBuilder: (_, index) => _AttachmentTile(
                                  url: files[index],
                                  index: index,
                                  store: loader,
                                  downloader: downloader ?? _saveFile))),
                    ]))));
      },
      child: Semantics(
          label: '${files.length} attachments',
          button: true,
          child: ExcludeSemantics(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.attach_file, size: 18),
            const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8), child: Text('|')),
            Text('${files.length}'),
          ]))),
    );
  }

  static Future<void> _saveFile(AttachmentFile file) async {
    await FilePicker.platform.saveFile(
        dialogTitle: 'Download attachment',
        fileName: file.downloadName,
        bytes: file.bytes);
  }
}

class _AttachmentTile extends StatefulWidget {
  const _AttachmentTile(
      {required this.url,
      required this.index,
      required this.store,
      required this.downloader});
  final String url;
  final int index;
  final WebexAttachmentStore store;
  final AttachmentDownloader downloader;
  @override
  State<_AttachmentTile> createState() => _AttachmentTileState();
}

class _AttachmentTileState extends State<_AttachmentTile> {
  AttachmentMetadata? _info;
  AttachmentFile? _preview;
  String? _error;
  bool _loading = true;
  bool _downloading = false;
  bool _retryDownload = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _retryDownload = false;
    });
    try {
      final info = await widget.store.metadata(widget.url, widget.index);
      if (!mounted) return;
      setState(() => _info = info);
      // HEAD only until the server confirms a small raster image. Never fetch
      // arbitrary documents, movies, or unknown-sized bodies for previews.
      if (info.isImage &&
          info.size != null &&
          info.size! <= WebexAttachmentStore.previewLimit) {
        final file =
            await widget.store.load(widget.url, widget.index, preview: true);
        if (!mounted) return;
        if (file.isImage) setState(() => _preview = file);
      }
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _download() async {
    setState(() {
      _downloading = true;
      _error = null;
      _retryDownload = true;
    });
    try {
      final file = await widget.store.load(widget.url, widget.index);
      if (!mounted) return;
      if (!widget.store.isCurrent) {
        throw const AttachmentException(
            'Your account changed. Reopen this attachment.');
      }
      await widget.downloader(file);
      if (mounted) setState(() => _info = file);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  String _message(Object error) => error is AttachmentException
      ? error.message
      : 'Could not save attachment. Please try again.';

  @override
  Widget build(BuildContext context) {
    if (!widget.store.isCurrent) {
      return const Text('Your account changed. Reopen this attachment.');
    }
    final colors = Theme.of(context).colorScheme;
    final info = _info;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Icon(_icon(info), color: colors.onSurfaceVariant),
        const SizedBox(width: 12),
        Expanded(
            child: Text(info?.name ?? 'Attachment ${widget.index + 1}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.titleSmall)),
        if (_downloading)
          const Padding(
              padding: EdgeInsets.all(12),
              child: SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2)))
        else
          IconButton(
              tooltip: 'Download',
              onPressed: _download,
              icon: const Icon(Icons.download_outlined)),
      ]),
      if (_loading)
        const Padding(
            padding: EdgeInsets.only(top: 8), child: LinearProgressIndicator()),
      if (_preview != null)
        Padding(
            padding: const EdgeInsets.only(top: 8),
            child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox(
                    width: double.infinity,
                    height: 200,
                    child: InteractiveViewer(
                        child: Image.memory(_preview!.bytes,
                            fit: BoxFit.contain,
                            semanticLabel: info?.name,
                            cacheWidth: 1200,
                            cacheHeight: 1200,
                            errorBuilder: (_, __, ___) => const Center(
                                child: Text(
                                    'Image preview unavailable. Download to view.'))))))),
      if (!_loading && _preview == null && _error == null)
        Padding(
            padding: const EdgeInsets.only(left: 36, top: 4),
            child: Text('Preview unavailable. Download to view.',
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.onSurfaceVariant))),
      if (_error != null) ...[
        Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(_error!,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.error))),
        TextButton(
            onPressed: _retryDownload ? _download : _load,
            child: const Text('Retry')),
      ],
    ]);
  }

  IconData _icon(AttachmentMetadata? info) {
    final mime = info?.mime ?? '';
    if (info?.isImage ?? false) return Icons.image_outlined;
    if (mime == 'application/pdf') return Icons.picture_as_pdf_outlined;
    if (mime.startsWith('audio/')) return Icons.audio_file_outlined;
    if (mime.startsWith('video/')) return Icons.video_file_outlined;
    if (mime.startsWith('text/')) return Icons.description_outlined;
    if (mime.contains('zip') || mime.contains('compressed')) {
      return Icons.folder_zip_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }
}
