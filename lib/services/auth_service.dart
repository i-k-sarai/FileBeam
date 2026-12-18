import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AuthService {
  static const _keyPasswordHash = 'app_password_hash';
  static const _keySalt = 'app_password_salt';
  static const _keyBiometricEnabled = 'app_biometric_enabled';

  static final _sha256 = Sha256();
  static final _localAuth = LocalAuthentication();

  /// Check if a password has been set up.
  static Future<bool> isPasswordSet() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.containsKey(_keyPasswordHash);
  }

  /// Hash password with salt using SHA-256.
  static Future<String> _hashPassword(String password, String salt) async {
    final data = utf8.encode('$salt:$password');
    final hash = await _sha256.hash(Uint8List.fromList(data));
    return base64Encode(hash.bytes);
  }

  /// Generate a random salt.
  static String _generateSalt() {
    final bytes = Uint8List(16);
    final rng = DateTime.now().microsecondsSinceEpoch;
    for (var i = 0; i < 16; i++) {
      bytes[i] = ((rng >> (i * 2)) ^ (i * 37 + 97)) & 0xFF;
    }
    return base64Encode(bytes);
  }

  /// Set up a new password.
  static Future<void> setPassword(String password) async {
    final prefs = await SharedPreferences.getInstance();
    final salt = _generateSalt();
    final hash = await _hashPassword(password, salt);
    await prefs.setString(_keySalt, salt);
    await prefs.setString(_keyPasswordHash, hash);
  }

  /// Verify a password attempt.
  static Future<bool> verifyPassword(String password) async {
    final prefs = await SharedPreferences.getInstance();
    final storedHash = prefs.getString(_keyPasswordHash);
    final salt = prefs.getString(_keySalt);
    if (storedHash == null || salt == null) return false;
    final hash = await _hashPassword(password, salt);
    return hash == storedHash;
  }

  /// Remove the password.
  static Future<void> removePassword() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_keyPasswordHash);
    await prefs.remove(_keySalt);
    await prefs.remove(_keyBiometricEnabled);
  }

  /// Change password (verify old first).
  static Future<bool> changePassword(
      String oldPassword, String newPassword) async {
    if (!await verifyPassword(oldPassword)) return false;
    await setPassword(newPassword);
    return true;
  }

  // --- Biometric ---

  /// Check if device supports biometrics.
  static Future<bool> isBiometricAvailable() async {
    try {
      final canCheck = await _localAuth.canCheckBiometrics;
      final isSupported = await _localAuth.isDeviceSupported();
      return canCheck && isSupported;
    } catch (_) {
      return false;
    }
  }

  /// Get available biometric types.
  static Future<List<BiometricType>> getAvailableBiometrics() async {
    try {
      return await _localAuth.getAvailableBiometrics();
    } catch (_) {
      return [];
    }
  }

  /// Check if biometric unlock is enabled in app settings.
  static Future<bool> isBiometricEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_keyBiometricEnabled) ?? false;
  }

  /// Enable or disable biometric unlock.
  static Future<void> setBiometricEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_keyBiometricEnabled, enabled);
  }

  /// Authenticate with biometrics.
  static Future<bool> authenticateWithBiometrics() async {
    try {
      return await _localAuth.authenticate(
        localizedReason: 'Unlock P2P File Transfer',
        biometricOnly: true,
        persistAcrossBackgrounding: true,
      );
    } catch (_) {
      return false;
    }
  }

  /// Get a human-readable label for available biometric types.
  static Future<String> getBiometricLabel() async {
    final types = await getAvailableBiometrics();
    if (types.contains(BiometricType.face)) return 'Face unlock';
    if (types.contains(BiometricType.fingerprint)) return 'Fingerprint';
    if (types.contains(BiometricType.iris)) return 'Iris scan';
    if (types.contains(BiometricType.strong)) return 'Biometric unlock';
    if (types.contains(BiometricType.weak)) return 'Biometric unlock';
    return 'Biometric unlock';
  }
}
