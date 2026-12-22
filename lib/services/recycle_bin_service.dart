import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

enum RecycleBinScope { history, vault }

class RecycleBinService {
  static const retention = Duration(days: 30);

  static String _key(RecycleBinScope scope) => 'recycle_bin_v1_${scope.name}';

  static Future<Map<String, DateTime>> entries(RecycleBinScope scope) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key(scope));
    if (raw == null) return {};
    final values = jsonDecode(raw) as Map<String, dynamic>;
    return values.map(
      (id, value) => MapEntry(id, DateTime.parse(value as String)),
    );
  }

  static Future<void> _save(
    RecycleBinScope scope,
    Map<String, DateTime> entries,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key(scope),
      jsonEncode(
        entries.map((id, date) => MapEntry(id, date.toIso8601String())),
      ),
    );
  }

  static Future<void> moveMany(
    RecycleBinScope scope,
    Iterable<String> ids,
  ) async {
    final current = await entries(scope);
    final now = DateTime.now();
    for (final id in ids) {
      current.putIfAbsent(id, () => now);
    }
    await _save(scope, current);
  }

  static Future<void> remove(RecycleBinScope scope, String id) async {
    final current = await entries(scope);
    current.remove(id);
    await _save(scope, current);
  }

  static int daysLeft(DateTime deletedAt, {DateTime? now}) {
    final remaining = deletedAt
        .add(retention)
        .difference(now ?? DateTime.now());
    if (remaining <= Duration.zero) return 0;
    return (remaining.inMilliseconds / Duration.millisecondsPerDay).ceil();
  }

  /// Remove expired files when the bin is next accessed.
  static Future<void> purgeExpired(
    RecycleBinScope scope,
    Future<void> Function(String id) deletePermanently,
  ) async {
    final current = await entries(scope);
    for (final entry in current.entries) {
      if (daysLeft(entry.value) == 0) {
        try {
          await deletePermanently(entry.key);
          await remove(scope, entry.key);
        } catch (_) {
          // Keep the entry for a later retry if storage is temporarily unavailable.
        }
      }
    }
  }
}
