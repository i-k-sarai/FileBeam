import 'dart:convert';

import 'package:firebase_remote_config/firebase_remote_config.dart';
import 'package:flutter/foundation.dart';

import '../firebase_service.dart';

class FeatureFlags {
  static final _rc = FirebaseRemoteConfig.instance;
  static bool _initialized = false;

  /// Call once during app startup, after FirebaseService.initialize().
  static Future<void> initialize() async {
    if (_initialized) return;
    try {
      await _rc.setConfigSettings(RemoteConfigSettings(
        fetchTimeout: const Duration(seconds: 10),
        // Short interval so config updates are picked up quickly.
        minimumFetchInterval: const Duration(minutes: 5),
      ));
      await _rc.setDefaults({
        'vault_enabled_uids': '[]',
      });
      await _rc.fetchAndActivate();
      _initialized = true;
      debugPrint('[FeatureFlags] initialized, vault_enabled_uids='
          '${_rc.getString('vault_enabled_uids')}');
    } catch (e) {
      debugPrint('Remote Config init failed: $e');
    }
  }

  /// Whether the vault feature is enabled for the current user.
  static bool get isVaultEnabled {
    try {
      final uid = FirebaseService.auth.currentUser?.uid;
      if (uid == null) return false;
      final raw = _rc.getString('vault_enabled_uids');
      if (raw.isEmpty) return false;
      final list = (jsonDecode(raw) as List).cast<String>();
      return list.contains(uid);
    } catch (e) {
      debugPrint('Vault flag check failed: $e');
      return false;
    }
  }

  /// Force a refresh (e.g. after login when UID may change).
  static Future<void> refresh() async {
    try {
      // Temporarily set zero interval to force a fresh fetch.
      await _rc.setConfigSettings(RemoteConfigSettings(
        fetchTimeout: const Duration(seconds: 10),
        minimumFetchInterval: Duration.zero,
      ));
      final activated = await _rc.fetchAndActivate();
      debugPrint('[FeatureFlags] refresh: activated=$activated, '
          'vault_enabled_uids=${_rc.getString('vault_enabled_uids')}');
      // Restore normal interval.
      await _rc.setConfigSettings(RemoteConfigSettings(
        fetchTimeout: const Duration(seconds: 10),
        minimumFetchInterval: const Duration(minutes: 5),
      ));
    } catch (e) {
      debugPrint('[FeatureFlags] refresh failed: $e');
    }
  }
}
