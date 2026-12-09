import 'package:flutter/material.dart';
import 'package:webexlite/init.dart';
import 'package:dio/dio.dart';
import 'dart:typed_data';
import 'package:image/image.dart' as img; // Import the image package

OverlayEntry? _overlayEntry;

void _closeOverlay(BuildContext context) {
  logger?.log('closing overlay', source: 'OverlayWidget');
  _overlayEntry?.remove();
  _overlayEntry = null;
}

void openOverlay(BuildContext context, List<String> urls,
    {int initialIndex = 0}) async {
  if (_overlayEntry != null) return;

  _overlayEntry = OverlayEntry(builder: (context) {
    return ImageOverlayContent(
      urls: urls,
      initialIndex: initialIndex,
      accessToken: accessToken!, // Assuming accessToken is always available
      onClose: () => _closeOverlay(context),
    );
  });

  Overlay.of(context).insert(_overlayEntry!);
  WidgetsBinding.instance.addPostFrameCallback((_) {});
}

class ImageOverlayContent extends StatefulWidget {
  final List<String> urls;
  final int initialIndex;
  final String accessToken;
  final VoidCallback onClose;

  const ImageOverlayContent({
    super.key,
    required this.urls,
    this.initialIndex = 0,
    required this.accessToken,
    required this.onClose,
  });

  @override
  State<ImageOverlayContent> createState() => _ImageOverlayContentState();
}

class _ImageOverlayContentState extends State<ImageOverlayContent> {
  late PageController _pageController;
  final _imageCache = attachmentHistory;
  final _accountGeneration = currentAccountGeneration;

  @override
  void initState() {
    super.initState();
    _pageController = PageController(initialPage: widget.initialIndex);
  }

  Future<Uint8List?> _getImageData(String url) async {
    bool current() => mounted && _accountGeneration == currentAccountGeneration;
    if (!current()) return null;
    logger?.debug('Attempting to fetch image from: $url',
        source: 'OverlayWidget');
    Uint8List?
        rawImageData; // This will hold either cached or newly fetched raw data

    // 1. Try to get from cache first
    try {
      rawImageData = await _imageCache?.read(url) as Uint8List?;
    } catch (_) {
      // A deferred attachment cache can be unavailable. Use the normal fetch.
    }
    if (!current()) return null;

    // Stored payloads were resized before persistence. Let the visible image
    // widget decode the bytes, without decoding/re-encoding or rewriting here.
    if (rawImageData != null) return rawImageData;

    // Fetch one requested image on a cache miss.
    {
      try {
        final dio = Dio();
        final response = await dio.get(
          url,
          options: Options(
            headers: {"Authorization": "Bearer ${widget.accessToken}"},
            responseType: ResponseType.bytes,
          ),
        );
        if (!current()) return null;
        if (response.statusCode == 200) {
          logger?.debug(
              'Content-Type header: ${response.headers['content-type']?.first}',
              source: 'OverlayWidget');
          rawImageData = Uint8List.fromList(response.data);
          logger?.debug(
              'Successfully fetched image from $url, original size: ${rawImageData.length} bytes',
              source: 'OverlayWidget');
        }
      } catch (e) {
        if (e is DioException) {
          logger?.error(
              'Error fetching image from $url: ${e.message}, Status: ${e.response?.statusCode}, Data: ${e.response?.data}',
              source: 'OverlayWidget');
        } else {
          logger?.error('Error fetching image from $url: $e',
              source: 'OverlayWidget');
        }
      }
    }

    // 3. Process (decode, resize, re-encode) the raw image data
    if (!current()) return null;
    if (rawImageData != null) {
      img.Image? image = img.decodeImage(rawImageData);
      if (image != null) {
        logger?.debug(
            'Image decoded successfully. Original dimensions: ${image.width}x${image.height}',
            source: 'OverlayWidget');
        // Resize image to a max width of 1000, maintaining aspect ratio
        img.Image resizedImage = img.copyResize(image, width: 1000);
        Uint8List resizedImageData =
            Uint8List.fromList(img.encodePng(resizedImage));

        // Store the *resized* image data in cache
        if (!current()) return null;
        try {
          await _imageCache?.putAll({url: resizedImageData});
        } catch (_) {
          // Display the fetched image even if local persistence failed.
        }
        if (!current()) return null;
        logger?.debug(
            'Resized and cached image from $url, new dimensions: ${resizedImage.width}x${resizedImage.height}, new size: ${resizedImageData.length} bytes',
            source: 'OverlayWidget');
        return resizedImageData;
      } else {
        logger?.error(
            'Could not decode image from $url. Raw data size: ${rawImageData.length} bytes',
            source: 'OverlayWidget');
        return null;
      }
    }
    logger?.debug('Failed to fetch or process image from $url',
        source: 'OverlayWidget');
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.black54,
      child: Center(
        child: Actions(
          actions: {
            DismissIntent: CallbackAction<DismissIntent>(onInvoke: (i) {
              widget.onClose();
              return null;
            }),
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onClose,
            child: Center(
              child: GestureDetector(
                onTap: () {}, // prevent close when tapping inside
                child: Container(
                  width: 620,
                  height: 320, // Fixed height for the image container
                  padding: const EdgeInsets.all(16),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: PageView.builder(
                        controller: _pageController,
                        itemCount: widget.urls.length,
                        itemBuilder: (context, index) {
                          final imageUrl = widget.urls[index];
                          return FutureBuilder<Uint8List?>(
                            future: _getImageData(imageUrl),
                            builder: (context, snapshot) {
                              if (snapshot.connectionState ==
                                      ConnectionState.done &&
                                  snapshot.hasData) {
                                return Image.memory(snapshot.data!,
                                    errorBuilder: (_, __, ___) => const Center(
                                        child: Text('Error loading image')));
                              } else if (snapshot.hasError ||
                                  snapshot.connectionState ==
                                      ConnectionState.done) {
                                return const Center(
                                    child: Text('Error loading image'));
                              }
                              return const Center(
                                  child: CircularProgressIndicator());
                            },
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }
}
