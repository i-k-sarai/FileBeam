import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show DeviceGestureSettings;
import 'package:material_ui/material_ui.dart';

import 'media_viewer.dart';

class GalleryImage {
  const GalleryImage({
    required this.name,
    required this.loadBytes,
    this.onShare,
  });

  final String name;
  final Future<Uint8List> Function() loadBytes;
  final VoidCallback? onShare;
}

class ImageGalleryScreen extends StatefulWidget {
  const ImageGalleryScreen({
    super.key,
    required this.images,
    required this.initialIndex,
  });

  final List<GalleryImage> images;
  final int initialIndex;

  /// Opens local images in the order supplied by the source screen.
  static Future<void> openFiles(
    BuildContext context, {
    required String selectedId,
    required Iterable<({String id, String name, String? path})> files,
  }) async {
    final images = <GalleryImage>[];
    int? initialIndex;
    for (final entry in files) {
      final path = entry.path;
      if (path == null || !MediaViewerScreen.isImage(entry.name)) continue;
      final file = File(path);
      if (entry.id == selectedId) {
        initialIndex = images.length;
      } else if (!file.existsSync()) {
        continue;
      }
      images.add(GalleryImage(name: entry.name, loadBytes: file.readAsBytes));
    }
    if (initialIndex == null) return;
    final index = initialIndex;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) => ImageGalleryScreen(images: images, initialIndex: index),
      ),
    );
  }

  @override
  State<ImageGalleryScreen> createState() => _ImageGalleryScreenState();
}

class _ImageGalleryScreenState extends State<ImageGalleryScreen> {
  late int _index = widget.initialIndex;
  late final _pages = PageController(initialPage: _index);
  bool _zoomed = false;
  bool _dismissed = false;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = widget.images[_index];
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: MediaViewerAppBar(title: image.name, onShare: image.onShare),
      body: _dismissed
          ? const SizedBox.shrink()
          : Dismissible(
              key: const ValueKey('image-gallery-dismiss'),
              direction: _zoomed
                  ? DismissDirection.none
                  : DismissDirection.down,
              dismissThresholds: const {DismissDirection.down: 0.18},
              resizeDuration: null,
              onDismissed: (_) {
                setState(() => _dismissed = true);
                Navigator.of(context).pop();
              },
              child: PageView.builder(
                controller: _pages,
                physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
                itemCount: widget.images.length,
                onPageChanged: (index) => setState(() {
                  _index = index;
                  _zoomed = false;
                }),
                itemBuilder: (_, index) => _GalleryImagePage(
                  image: widget.images[index],
                  onZoomChanged: (zoomed) {
                    if (mounted && _index == index && _zoomed != zoomed) {
                      setState(() => _zoomed = zoomed);
                    }
                  },
                ),
              ),
            ),
    );
  }
}

class _GalleryImagePage extends StatefulWidget {
  const _GalleryImagePage({required this.image, required this.onZoomChanged});

  final GalleryImage image;
  final ValueChanged<bool> onZoomChanged;

  @override
  State<_GalleryImagePage> createState() => _GalleryImagePageState();
}

class _GalleryImagePageState extends State<_GalleryImagePage> {
  final _transform = TransformationController();
  late final Future<MemoryImage> _image = widget.image.loadBytes().then((
    bytes,
  ) {
    final provider = MemoryImage(bytes);
    if (mounted) _provider = provider;
    return provider;
  });
  MemoryImage? _provider;
  bool _zoomed = false;

  void _updateZoom(ScaleUpdateDetails details) {
    final zoomed = _transform.value.getMaxScaleOnAxis() > 1.01;
    if (_zoomed == zoomed) return;
    setState(() => _zoomed = zoomed);
    widget.onZoomChanged(zoomed);
  }

  void _finishZoom(ScaleEndDetails details) {
    if (!_zoomed) _transform.value = Matrix4.identity();
  }

  @override
  void dispose() {
    _transform.dispose();
    final provider = _provider;
    if (provider != null) unawaited(provider.evict());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<MemoryImage>(
      future: _image,
      builder: (context, snapshot) {
        if (snapshot.hasError) return const _ImageError();
        final image = snapshot.data;
        if (image == null) {
          return const Center(child: CircularProgressIndicator());
        }
        final media = MediaQuery.of(context);
        return MediaQuery(
          // At fit scale, the image viewer only needs to recognize pinches.
          // Leave one-finger drags to the surrounding gallery.
          data: media.copyWith(
            gestureSettings: _zoomed
                ? media.gestureSettings
                : const DeviceGestureSettings(touchSlop: double.infinity),
          ),
          child: InteractiveViewer(
            transformationController: _transform,
            panEnabled: _zoomed,
            minScale: 1,
            maxScale: 5,
            onInteractionUpdate: _updateZoom,
            onInteractionEnd: _finishZoom,
            child: SizedBox.expand(
              child: Image(
                image: image,
                fit: BoxFit.contain,
                errorBuilder: (_, _, _) => const _ImageError(),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ImageError extends StatelessWidget {
  const _ImageError();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Text(
        'Unable to display image',
        style: TextStyle(color: Colors.white),
      ),
    );
  }
}
