import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';
import 'package:path_provider/path_provider.dart';

import 'app_storage_paths.dart';
import 'media_preview_service.dart';
import 'vault_crypto.dart';
import 'vault_database.dart';
import 'vault_paths.dart';

class VaultService {
  static final _sha256 = Sha256();
  static final _random = Random.secure();
  static int _previewGeneration = 0;
  static final _previewPaths = <String>{};

  static VaultDatabase get _db => VaultDatabase.instance;

  // ─── Password ───

  static Future<bool> isPasswordSet() async {
    await VaultDatabase.initialize();
    final hash = await _db.getConfigValue('password_hash');
    return hash != null;
  }

  static Future<void> setPassword(String password) async {
    final salt = _generateSalt();
    final hash = await _hashPassword(password, salt);
    await _db.setConfigValue('password_salt', salt);
    await _db.setConfigValue('password_hash', hash);
  }

  static Future<bool> verifyPassword(String password) async {
    final storedHash = await _db.getConfigValue('password_hash');
    final salt = await _db.getConfigValue('password_salt');
    if (storedHash == null || salt == null) return false;
    final hash = await _hashPassword(password, salt);
    return hash == storedHash;
  }

  static Future<bool> changePassword(
    String oldPassword,
    String newPassword,
  ) async {
    if (!await verifyPassword(oldPassword)) return false;
    await setPassword(newPassword);
    return true;
  }

  static Future<void> removePassword() async {
    await _db.deleteConfigValue('password_hash');
    await _db.deleteConfigValue('password_salt');
  }

  static Future<String> _hashPassword(String password, String salt) async {
    final data = utf8.encode('vault:$salt:$password');
    final hash = await _sha256.hash(Uint8List.fromList(data));
    return base64Encode(hash.bytes);
  }

  static String _generateSalt() {
    final bytes = Uint8List(16);
    final rng = DateTime.now().microsecondsSinceEpoch;
    for (var i = 0; i < 16; i++) {
      bytes[i] = ((rng >> (i * 2)) ^ (i * 41 + 103)) & 0xFF;
    }
    return base64Encode(bytes);
  }

  static Future<List<VaultItem>> getItems() async {
    await VaultDatabase.initialize();
    final directory = await VaultPaths.directory();
    final items = await _db.getAllItems();
    final resolved = <VaultItem>[];
    for (final item in items) {
      final relative = AppStoragePaths.relativeToFolder(
        item.vaultPath,
        VaultPaths.directoryName,
      );
      final parts = relative?.split('/');
      if (parts == null ||
          parts.length != 2 ||
          parts.first != VaultPaths.directoryName ||
          !parts.last.endsWith('.enc')) {
        // Leave an invalid record on disk for recovery, but never resolve it
        // to a file outside the private Vault directory.
        continue;
      }
      final path = '${directory.path}/${parts.last}';
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.link) {
        continue;
      }
      if (relative != item.vaultPath) {
        await _db.updateItemPath(item.id, relative!);
      }
      resolved.add(item.copyWith(vaultPath: path));
    }
    return resolved;
  }

  /// Removes all encrypted vault files and their item records. Keeps the vault
  /// password configuration so the user can continue using the empty vault.
  static Future<void> clearItems() async {
    final items = await getItems();
    for (final item in items) {
      final file = File(item.vaultPath);
      if (await file.exists()) await file.delete();
      await MediaPreviewService.deleteVaultPreview(item.vaultPath);
    }
    await _db.deleteAllItems();
  }

  /// Store an encrypted copy. The caller controls the source file.
  static Future<VaultItem?> copyToVault({
    required String fileName,
    required int fileSize,
    required String direction,
    required DateTime originalTimestamp,
    required String sourcePath,
  }) async {
    await VaultDatabase.initialize();
    final source = File(sourcePath);
    if (!await source.exists()) return null;

    final directory = await VaultPaths.directory();
    final storedName = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final encrypted = File('${directory.path}/$storedName.enc');
    final hasExistingFiles = await directory
        .list(followLinks: false)
        .any((entry) => entry is File && entry.path.endsWith('.enc'));
    final ciphertext = await VaultCrypto.encrypt(
      await source.readAsBytes(),
      createIfMissing: !hasExistingFiles,
    );
    final added = DateTime.now();

    late final int id;
    try {
      await encrypted.writeAsBytes(ciphertext, flush: true);
      await MediaPreviewService.saveVaultPreview(
        sourcePath,
        fileName,
        encrypted.path,
      );
      id = await _db.insertItem(
        VaultItemsCompanion(
          fileName: Value(fileName),
          fileSize: Value(fileSize),
          direction: Value(direction),
          originalTimestamp: Value(originalTimestamp),
          addedToVault: Value(added),
          vaultPath: Value('${VaultPaths.directoryName}/$storedName.enc'),
        ),
      );
    } catch (_) {
      if (await encrypted.exists()) await encrypted.delete();
      await MediaPreviewService.deleteVaultPreview(encrypted.path);
      rethrow;
    }
    return VaultItem(
      id: id,
      fileName: fileName,
      fileSize: fileSize,
      direction: direction,
      originalTimestamp: originalTimestamp,
      addedToVault: added,
      vaultPath: encrypted.path,
    );
  }

  /// Release only the gallery picker's app-owned copy after a successful import.
  static Future<VaultItem?> importFile({
    required String fileName,
    required String sourcePath,
  }) async {
    final source = File(sourcePath);
    if (!await source.exists()) return null;
    final item = await copyToVault(
      fileName: fileName,
      fileSize: await source.length(),
      direction: 'imported',
      originalTimestamp: DateTime.now(),
      sourcePath: sourcePath,
    );
    if (item != null) {
      try {
        final temporary = await getTemporaryDirectory();
        final root = await temporary.resolveSymbolicLinks();
        final pickedPath = await source.resolveSymbolicLinks();
        if (pickedPath.startsWith('$root${Platform.pathSeparator}')) {
          await source.delete();
        }
      } on FileSystemException {
        // The picker may already have cleaned its temporary file.
      }
    }
    return item;
  }

  /// Media players and explicit exports can use an app-private, short-lived copy.
  static Future<String?> decryptToTemp(
    VaultItem item, {
    bool forSharing = false,
  }) async {
    final file = File(item.vaultPath);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }

    final generation = _previewGeneration;
    final plaintext = await VaultCrypto.decrypt(await file.readAsBytes());
    final root = await VaultPaths.temporaryDirectory();
    await root.create(recursive: true);
    final lease = await root.createTemp(forSharing ? 'share-' : 'open-');
    final name = item.fileName.replaceAll('\\', '/').split('/').last;
    final safeName = name.isEmpty || name == '.' || name == '..'
        ? 'file'
        : name;
    final leaseName = lease.uri.pathSegments
        .where((part) => part.isNotEmpty)
        .last;
    final outputName = forSharing && Platform.isAndroid
        ? '${VaultPaths.exportPrefix}$leaseName-$safeName'
        : safeName;
    try {
      final copy = await File('${lease.path}/$outputName')
          .writeAsBytes(plaintext);
      if (!forSharing && generation != _previewGeneration) {
        await cleanupTempFile(copy.path);
        return null;
      }
      if (!forSharing) _previewPaths.add(copy.path);
      return copy.path;
    } catch (_) {
      await lease.delete(recursive: true);
      rethrow;
    }
  }

  static Future<void> cleanupTempFile(String path) async {
    final file = File(path);
    final lease = file.parent;
    final root = await VaultPaths.temporaryDirectory();
    final leaseName = lease.uri.pathSegments
        .where((part) => part.isNotEmpty)
        .last;
    if (lease.parent.path != root.path ||
        (!leaseName.startsWith('open-') && !leaseName.startsWith('share-'))) {
      return;
    }

    if (await lease.exists()) await lease.delete(recursive: true);
    _previewPaths.remove(path);
    final name = file.uri.pathSegments.last;
    if (Platform.isAndroid && name.startsWith(VaultPaths.exportPrefix)) {
      final cache = await VaultPaths.androidShareCache();
      final staged = File('${cache.path}/$name');
      if (await staged.exists()) await staged.delete();
    }
  }

  /// Remove readable playback copies on lock. Explicit exports have their own lease.
  static Future<void> cleanupPreviewsOnLock() async {
    _previewGeneration++;
    for (final path in _previewPaths.toList()) {
      try {
        await cleanupTempFile(path);
      } on FileSystemException {
        // Playback disposal or cold startup can retry cleanup.
      }
    }
  }

  /// Clear any decrypted scratch copies left by an earlier process.
  static Future<void> cleanupAllTempFiles() async {
    _previewGeneration++;
    final directory = await VaultPaths.temporaryDirectory();
    if (await directory.exists()) await directory.delete(recursive: true);
    _previewPaths.clear();
    if (!Platform.isAndroid) return;

    final cache = await VaultPaths.androidShareCache();
    if (!await cache.exists()) return;
    await for (final entity in cache.list(followLinks: false)) {
      if (entity is File &&
          entity.uri.pathSegments.last.startsWith(VaultPaths.exportPrefix)) {
        await entity.delete();
      }
    }
  }

  static Future<void> deleteItem(int id) async {
    final items = await getItems();
    final item = items.firstWhere(
      (i) => i.id == id,
      orElse: () => throw StateError('not found'),
    );

    final file = File(item.vaultPath);
    if (file.existsSync()) {
      await file.delete();
    }

    await MediaPreviewService.deleteVaultPreview(item.vaultPath);
    await _db.deleteItem(id);
  }

  static Future<void> clearVault() async {
    final items = await getItems();
    for (final item in items) {
      final file = File(item.vaultPath);
      if (file.existsSync()) {
        await file.delete();
      }
      await MediaPreviewService.deleteVaultPreview(item.vaultPath);
    }
    await _db.deleteAllItems();
    await cleanupAllTempFiles();
  }
}
