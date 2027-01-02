import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// AES-256-GCM file encryption/decryption for the vault.
///
/// The encryption key is a random 256-bit key stored in the platform keystore
/// (iOS Keychain / Android Keystore). Files are encrypted with a random 12-byte
/// nonce prepended to the ciphertext: `[nonce 12B][ciphertext][tag 16B]`.
class VaultCrypto {
  static const _storage = FlutterSecureStorage();
  static const _keyName = 'vault_file_encryption_key';
  static final _algo = AesGcm.with256bits();

  static Future<SecretKey>? _keyRequest;

  /// Concurrent writes must use the same persisted key on first use.
  static Future<SecretKey> _getKey({required bool createIfMissing}) async {
    final request = _keyRequest ??= _loadKey(createIfMissing);
    try {
      return await request;
    } catch (_) {
      if (identical(request, _keyRequest)) _keyRequest = null;
      rethrow;
    }
  }

  static Future<SecretKey> _loadKey(bool createIfMissing) async {
    final stored = await _storage.read(key: _keyName);
    if (stored != null && stored.isNotEmpty) {
      return SecretKeyData(_hexDecode(stored));
    }
    if (!createIfMissing) throw StateError('The existing Vault key is unavailable.');

    final key = await _algo.newSecretKey();
    final keyBytes = await key.extractBytes();
    await _storage.write(key: _keyName, value: _hexEncode(keyBytes));
    return key;
  }

  /// Encrypt raw file bytes. Returns `nonce + ciphertext + tag`.
  static Future<Uint8List> encrypt(
    Uint8List plaintext, {
    bool createIfMissing = true,
  }) async {
    final key = await _getKey(createIfMissing: createIfMissing);
    final nonce = _algo.newNonce();

    final secretBox = await _algo.encrypt(
      plaintext,
      secretKey: key,
      nonce: nonce,
    );

    // Pack: [nonce 12B][ciphertext][mac 16B]
    final out = Uint8List(
      secretBox.nonce.length +
          secretBox.cipherText.length +
          secretBox.mac.bytes.length,
    );
    var offset = 0;
    out.setAll(offset, secretBox.nonce);
    offset += secretBox.nonce.length;
    out.setAll(offset, secretBox.cipherText);
    offset += secretBox.cipherText.length;
    out.setAll(offset, secretBox.mac.bytes);
    return out;
  }

  /// Decrypt a blob previously produced by [encrypt].
  static Future<Uint8List> decrypt(Uint8List encrypted) async {
    final key = await _getKey(createIfMissing: false);

    const nonceLen = 12;
    const macLen = 16;
    if (encrypted.length < nonceLen + macLen) {
      throw StateError('Encrypted data too short');
    }

    final nonce = encrypted.sublist(0, nonceLen);
    final cipherText = encrypted.sublist(nonceLen, encrypted.length - macLen);
    final mac = Mac(encrypted.sublist(encrypted.length - macLen));

    final secretBox = SecretBox(cipherText, nonce: nonce, mac: mac);
    final plaintext = await _algo.decrypt(secretBox, secretKey: key);
    return Uint8List.fromList(plaintext);
  }

  // ─── Hex helpers (avoid base64 for key storage clarity) ───

  static String _hexEncode(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List _hexDecode(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }
}
