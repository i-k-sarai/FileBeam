import 'dart:io';

import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

class PickedGalleryFile {
  final String path;
  final String name;

  const PickedGalleryFile({required this.path, required this.name});
}

/// Keeps the existing native photo picker while preserving source names on iOS.
class GalleryPicker {
  static const _channel = MethodChannel('com.filebeam/gallery_picker');

  static Future<List<PickedGalleryFile>> pickMultipleMedia() async {
    if (Platform.isIOS) {
      final result = await _channel.invokeListMethod<Map<Object?, Object?>>(
        'pickMultipleMedia',
      );
      return (result ?? const [])
          .map(
            (item) => PickedGalleryFile(
              path: item['path']! as String,
              name: item['name']! as String,
            ),
          )
          .toList();
    }

    final files = await ImagePicker().pickMultipleMedia();
    return files
        .map((file) => PickedGalleryFile(path: file.path, name: file.name))
        .toList();
  }
}
