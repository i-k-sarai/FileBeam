import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:drift/drift.dart';
import 'package:path_provider/path_provider.dart';

import 'app_storage_paths.dart';
import 'media_preview_service.dart';
import 'vault_crypto.dart';
import 'vault_database.dart';

class VaultService {
  static final _sha256 = Sha256();

  static VaultDatabase get _db => VaultDatabase.instance;

  // ─── Password ───

  static Future<bool> isPasswordSet() async {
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

  // ─── Vault directory ───

  static Future<Directory> _vaultDir() async {
    final dir = await getApplicationDocumentsDirectory();
    final vault = Directory('${dir.path}/.vault');
    if (!vault.existsSync()) {
      vault.createSync(recursive: true);
    }
    return vault;
  }

  static Future<Directory> _tempDir() async {
    final dir = await getTemporaryDirectory();
    final tmp = Directory('${dir.path}/.vault_tmp');
    if (!tmp.existsSync()) {
      tmp.createSync(recursive: true);
    }
    return tmp;
  }

  // ─── Items ───

  static Future<List<VaultItem>> getItems() async {
    final documents = await getApplicationDocumentsDirectory();
    final items = await _db.getAllItems();
    final resolved = <VaultItem>[];
    for (final item in items) {
      final relative = AppStoragePaths.relativeToFolder(
        item.vaultPath,
        '.vault',
      )!;
      if (relative != item.vaultPath) {
        await _db.updateItemPath(item.id, relative);
      }
      resolved.add(
        item.copyWith(
          vaultPath: AppStoragePaths.resolve(
            relative,
            '.vault',
            documents.path,
          )!,
        ),
      );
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

  /// Copy a history file into the encrypted vault, preserving the original.
  static Future<VaultItem?> copyToVault({
    required String fileName,
    required int fileSize,
    required String direction,
    required DateTime originalTimestamp,
    required String sourcePath,
  }) async {
    final sourceFile = File(sourcePath);
    if (!sourceFile.existsSync()) return null;

    final vault = await _vaultDir();

    // Encrypted files are stored as <name>.enc
    var storedName = '$fileName.enc';
    var counter = 1;
    while (File('${vault.path}/$storedName').existsSync()) {
      final ext = fileName.contains('.') ? '.${fileName.split('.').last}' : '';
      final base = fileName.contains('.')
          ? fileName.substring(0, fileName.lastIndexOf('.'))
          : fileName;
      storedName = '$base ($counter)$ext.enc';
      counter++;
    }

    final vaultPath = '${vault.path}/$storedName';

    // Read → encrypt → write encrypted blob
    final plainBytes = await sourceFile.readAsBytes();
    final encryptedBytes = await VaultCrypto.encrypt(plainBytes);
    await File(vaultPath).writeAsBytes(encryptedBytes);
    await MediaPreviewService.saveVaultPreview(sourcePath, fileName, vaultPath);

    final id = await _db.insertItem(
      VaultItemsCompanion(
        fileName: Value(fileName), // store original name for display
        fileSize: Value(fileSize),
        direction: Value(direction),
        originalTimestamp: Value(originalTimestamp),
        addedToVault: Value(DateTime.now()),
        vaultPath: Value(
          AppStoragePaths.relativeToFolder(vaultPath, '.vault')!,
        ),
      ),
    );

    final items = await getItems();
    return items.firstWhere((item) => item.id == id);
  }

  /// Copy a file from the device gallery into the vault (encrypts on disk).
  static Future<VaultItem?> importFile({
    required String fileName,
    required String sourcePath,
  }) async {
    final sourceFile = File(sourcePath);
    if (!sourceFile.existsSync()) return null;

    final fileSize = await sourceFile.length();
    final vault = await _vaultDir();

    var storedName = '$fileName.enc';
    var counter = 1;
    while (File('${vault.path}/$storedName').existsSync()) {
      final ext = fileName.contains('.') ? '.${fileName.split('.').last}' : '';
      final base = fileName.contains('.')
          ? fileName.substring(0, fileName.lastIndexOf('.'))
          : fileName;
      storedName = '$base ($counter)$ext.enc';
      counter++;
    }

    final vaultPath = '${vault.path}/$storedName';

    // Read → encrypt → write
    final plainBytes = await sourceFile.readAsBytes();
    final encryptedBytes = await VaultCrypto.encrypt(plainBytes);
    await File(vaultPath).writeAsBytes(encryptedBytes);
    await MediaPreviewService.saveVaultPreview(sourcePath, fileName, vaultPath);

    final id = await _db.insertItem(
      VaultItemsCompanion(
        fileName: Value(fileName),
        fileSize: Value(fileSize),
        direction: const Value('imported'),
        originalTimestamp: Value(DateTime.now()),
        addedToVault: Value(DateTime.now()),
        vaultPath: Value(
          AppStoragePaths.relativeToFolder(vaultPath, '.vault')!,
        ),
      ),
    );

    final items = await getItems();
    return items.firstWhere((item) => item.id == id);
  }

  /// Decrypt a vault item to a temporary file for viewing/sharing.
  /// Returns the temp file path, or null if the encrypted file is missing.
  /// Caller should delete the temp file after use via [cleanupTempFile].
  static Future<String?> decryptToTemp(VaultItem item) async {
    final encFile = File(item.vaultPath);
    if (!encFile.existsSync()) return null;

    final tmp = await _tempDir();
    final tempPath = '${tmp.path}/${item.fileName}';

    final encryptedBytes = await encFile.readAsBytes();
    final plainBytes = await VaultCrypto.decrypt(encryptedBytes);
    await File(tempPath).writeAsBytes(plainBytes);

    return tempPath;
  }

  /// Remove a temporary decrypted file.
  static Future<void> cleanupTempFile(String path) async {
    final file = File(path);
    if (file.existsSync()) {
      await file.delete();
    }
  }

  /// Clean up all temp files from previous sessions.
  static Future<void> cleanupAllTempFiles() async {
    final tmp = await _tempDir();
    if (tmp.existsSync()) {
      await for (final entity in tmp.list()) {
        if (entity is File) {
          await entity.delete();
        }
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
