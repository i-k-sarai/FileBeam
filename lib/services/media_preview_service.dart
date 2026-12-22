import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'vault_crypto.dart';

class MediaPreviewService {
  static const images = {
    'jpg',
    'jpeg',
    'png',
    'gif',
    'webp',
    'bmp',
    'heic',
    'heif',
  };
  static const videos = {'mp4', 'mov', 'avi', 'mkv', 'webm', '3gp', 'm4v'};
  static const _channel = MethodChannel('com.filebeam/media_thumbnail');
  static Future<void> _queue = Future.value();

  static Future<Uint8List?> thumbnail(String path, String name) async {
    final ext = name.split('.').last.toLowerCase();
    try {
      if (videos.contains(ext)) {
        return await _channel.invokeMethod<Uint8List>('video', {'path': path});
      }
      if (!images.contains(ext)) return null;
      final buffer = await ui.ImmutableBuffer.fromFilePath(path);
      final codec = await ui.instantiateImageCodecFromBuffer(
        buffer,
        targetWidth: 112,
      );
      try {
        final frame = await codec.getNextFrame();
        try {
          final data = await frame.image.toByteData(
            format: ui.ImageByteFormat.png,
          );
          return data?.buffer.asUint8List();
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } catch (_) {
      return null;
    }
  }

  /// Store a small preview alongside a vault item while the original is available.
  static Future<void> saveVaultPreview(
    String source,
    String name,
    String vaultPath,
  ) async {
    try {
      final bytes = await thumbnail(source, name);
      if (bytes == null) return;
      await File('$vaultPath.preview')
          .writeAsBytes(await VaultCrypto.encrypt(bytes));
    } catch (_) {
      // A missing preview must not prevent copying the file.
    }
  }

  static Future<Uint8List?> vaultThumbnail(String path, String name) async {
    final previous = _queue;
    Uint8List? result;
    final task = previous.then((_) async {
      try {
        final preview = File('$path.preview');
        if (await preview.exists()) {
          result = await VaultCrypto.decrypt(await preview.readAsBytes());
          return;
        }
        final ext = name.split('.').last.toLowerCase();
        if (!images.contains(ext) && !videos.contains(ext)) return;
        final file = File(path);
        // Older entries have no preview. Avoid loading very large files for a thumbnail.
        if (await file.length() > 32 * 1024 * 1024) return;
        final bytes = await VaultCrypto.decrypt(await file.readAsBytes());
        if (images.contains(ext)) {
          final codec = await ui.instantiateImageCodec(bytes, targetWidth: 112);
          try {
            final frame = await codec.getNextFrame();
            try {
              final data = await frame.image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              result = data?.buffer.asUint8List();
            } finally {
              frame.image.dispose();
            }
          } finally {
            codec.dispose();
          }
          return;
        }
        final temporary = await getTemporaryDirectory();
        final directory = Directory('${temporary.path}/.vault_tmp');
        await directory.create(recursive: true);
        final source = File(
          '${directory.path}/preview-${DateTime.now().microsecondsSinceEpoch}.$ext',
        );
        try {
          await source.writeAsBytes(bytes);
          result = await thumbnail(source.path, name);
        } finally {
          if (await source.exists()) await source.delete();
        }
      } catch (_) {
        result = null;
      }
    });
    _queue = task;
    await task;
    return result;
  }

  static Future<void> deleteVaultPreview(String path) async {
    final preview = File('$path.preview');
    if (await preview.exists()) await preview.delete();
  }
}
