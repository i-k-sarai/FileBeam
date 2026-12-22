/// Converts stored paths to paths under the current app's Documents directory.
/// iOS can change the absolute container path during an app update.
class AppStoragePaths {
  static String? relativeToFolder(String? path, String folder) {
    if (path == null) return null;
    final normalized = path.replaceAll('\\', '/');
    final prefix = '$folder/';
    final marker = '/$prefix';
    final markerIndex = normalized.lastIndexOf(marker);
    final relative = normalized.startsWith(prefix)
        ? normalized
        : markerIndex >= 0
        ? normalized.substring(markerIndex + 1)
        : null;
    if (relative == null) return path;
    final parts = relative.split('/');
    if (parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
      return path;
    }
    return relative;
  }

  static String? resolve(String? path, String folder, String documentsPath) {
    final relative = relativeToFolder(path, folder);
    if (relative == null || !relative.startsWith('$folder/')) return relative;
    if (relative
        .split('/')
        .any((part) => part.isEmpty || part == '.' || part == '..')) {
      return path;
    }
    return '$documentsPath/$relative';
  }
}
