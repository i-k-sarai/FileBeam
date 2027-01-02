import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// Private locations shared by Vault, storage scans and temporary-file cleanup.
class VaultPaths {
  static const directoryName = '.vault';
  static const temporaryDirectoryName = '.vault_tmp';

  static const exportPrefix = 'filebeam-vault-export-';

  static bool isVaultPath(String path) {
    final parts = path.split(Platform.pathSeparator);
    return parts.contains(directoryName) ||
        parts.contains(temporaryDirectoryName) ||
        (parts.contains('share_plus') && parts.last.startsWith(exportPrefix));
  }

  // share_plus stages another copy in the Android cache before granting access.
  static Future<Directory> androidShareCache() async {
    final cache = await getTemporaryDirectory();
    return Directory('${cache.path}/share_plus');
  }

  static Future<Directory> directory() async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/$directoryName');
  }

  static Future<Directory> temporaryDirectory() async {
    final temporary = await getTemporaryDirectory();
    return Directory('${temporary.path}/$temporaryDirectoryName');
  }

  /// Move the database and encrypted files together, retaining paths and IDs.
  static Future<Directory> prepareDirectory() async {
    final target = await directory();
    final documents = await getApplicationDocumentsDirectory();
    final legacy = Directory('${documents.path}/$directoryName');
    for (final entry in [legacy, target]) {
      final type = await FileSystemEntity.type(entry.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory) {
        throw FileSystemException('Invalid Vault directory.', entry.path);
      }
    }
    if (legacy.path != target.path && await legacy.exists()) {
      if (await target.exists()) {
        if (!await target.list(followLinks: false).isEmpty) {
          throw FileSystemException('Both Vault locations contain data.');
        }
        await target.delete();
      }
      await target.parent.create(recursive: true);
      await legacy.rename(target.path);
    } else {
      await target.create(recursive: true);
    }
    if (Platform.isIOS) {
      try {
        await const MethodChannel('com.filebeam/vault_backup')
            .invokeMethod<void>('excludeVaultFromBackup');
      } on PlatformException {
        // Retry the backup policy on the next open without locking out files.
      } on MissingPluginException {
        // A development runner may not have the native handler installed yet.
      }
    }
    return target;
  }
}
