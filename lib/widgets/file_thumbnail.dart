import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../services/media_preview_service.dart';

class FileThumbnail extends StatefulWidget {
  final String fileName;
  final String? path;
  final bool vault;
  final IconData fallback;
  final Color color;

  const FileThumbnail({
    super.key,
    required this.fileName,
    required this.path,
    required this.fallback,
    required this.color,
    this.vault = false,
  });

  static const images = MediaPreviewService.images;
  static const videos = MediaPreviewService.videos;

  static void clearVaultCache() => _FileThumbnailState.clearVaultCache();

  @override
  State<FileThumbnail> createState() => _FileThumbnailState();
}

class _FileThumbnailState extends State<FileThumbnail> {
  static final _cache = <String, Future<Uint8List?>>{};

  static void clearVaultCache() {
    _cache.removeWhere((key, _) => key.startsWith('true:'));
  }

  late Future<Uint8List?> _preview;

  @override
  void initState() {
    super.initState();
    _preview = _load();
  }

  @override
  void didUpdateWidget(covariant FileThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path ||
        oldWidget.fileName != widget.fileName) {
      _preview = _load();
    }
  }

  Future<Uint8List?> _load() {
    final path = widget.path;
    final ext = widget.fileName.split('.').last.toLowerCase();
    final image = FileThumbnail.images.contains(ext);
    final video = FileThumbnail.videos.contains(ext);
    if (path == null || (!image && !video)) return Future.value(null);
    final vault = widget.vault;
    final key = '$vault:$path';
    final cached = _cache[key];
    if (cached != null) return cached;
    Future<Uint8List?> load() async {
      if (vault) {
        return MediaPreviewService.vaultThumbnail(path, widget.fileName);
      }
      if (image) return null;
      return MediaPreviewService.thumbnail(path, widget.fileName);
    }

    final future = load();
    if (_cache.length >= 64) _cache.remove(_cache.keys.first);
    _cache[key] = future;
    return future;
  }

  @override
  Widget build(BuildContext context) {
    final ext = widget.fileName.split('.').last.toLowerCase();
    final colors = Theme.of(context).colorScheme;
    final fallback = ColoredBox(
      color: colors.primaryContainer,
      child: Center(
        child: Icon(
          widget.fallback,
          color: colors.onPrimaryContainer,
          size: 21,
        ),
      ),
    );
    Widget image;
    if (!widget.vault &&
        widget.path != null &&
        FileThumbnail.images.contains(ext)) {
      image = Image.file(
        File(widget.path!),
        fit: BoxFit.cover,
        cacheWidth: 112,
        errorBuilder: (_, _, _) => fallback,
      );
    } else {
      image = FutureBuilder<Uint8List?>(
        future: _preview,
        builder: (context, snapshot) {
          final bytes = snapshot.data;
          if (bytes == null) return fallback;
          return Stack(
            fit: StackFit.expand,
            children: [
              Image.memory(
                bytes,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => fallback,
              ),
              if (FileThumbnail.videos.contains(ext))
                const Center(
                  child: Icon(
                    Icons.play_circle_fill,
                    color: Colors.white,
                    size: 22,
                  ),
                ),
            ],
          );
        },
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: 48,
        height: 48,
        child: ColoredBox(
          color: widget.color.withValues(alpha: 0.14),
          child: image,
        ),
      ),
    );
  }
}
