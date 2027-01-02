import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'vault_paths.dart';

/// Temporary diagnostic helper for finding unexpected app-container growth.
class StorageDiagnostics {
  static Future<void> printStorage() async {
    try {
      final documents = await getApplicationDocumentsDirectory();
      final root = documents.parent;
      final folders = <String, int>{};

      await for (final entity
          in root
              .list(recursive: true, followLinks: false)
              .handleError((_) {})) {
        if (entity is! File || VaultPaths.isVaultPath(entity.path)) continue;
        try {
          final size = (await entity.stat()).size;
          final relative = entity.path.substring(root.path.length + 1);
          final parts = relative.split(Platform.pathSeparator);
          final key = parts
              .take(parts.length > 3 ? 3 : parts.length - 1)
              .join(Platform.pathSeparator);
          folders[key] = (folders[key] ?? 0) + size;
        } catch (_) {
          // Ignore files that disappear or cannot be inspected.
        }
      }

      final sorted = folders.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      debugPrint('[FileBeam storage diagnostic]');
      for (final entry in sorted.take(15)) {
        debugPrint(
          '${(entry.value / 1000000).toStringAsFixed(1)} MB  ${entry.key}',
        );
      }
    } catch (error) {
      debugPrint('[FileBeam storage diagnostic] Failed: $error');
    }
  }

  /// Removes stale temporary files that are safe to regenerate.
  /// Recently-created files are left alone to avoid interrupting an active
  /// picker, preview, or transfer.
  static Future<({int files, int bytes})> cleanupTemporaryFiles({
    Duration olderThan = const Duration(hours: 1),
  }) async {
    final root = await getTemporaryDirectory();
    final cutoff = DateTime.now().subtract(olderThan);
    var files = 0;
    var bytes = 0;
    if (!root.existsSync()) return (files: files, bytes: bytes);

    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File || VaultPaths.isVaultPath(entity.path)) continue;
      try {
        final stat = await entity.stat();
        if (stat.modified.isAfter(cutoff)) continue;
        await entity.delete();
        files++;
        bytes += stat.size;
      } catch (_) {
        // Ignore files that are locked or disappear during cleanup.
      }
    }
    return (files: files, bytes: bytes);
  }
}
