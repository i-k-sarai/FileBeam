import 'package:shared_preferences/shared_preferences.dart';

/// Controls whether completed receives stay in FileBeam or are offered for export.
class MediaPreferences {
  static const _exportKey = 'export_received_media';

  static Future<bool> get exportReceivedMedia async =>
      (await SharedPreferences.getInstance()).getBool(_exportKey) ?? false;

  static Future<void> setExportReceivedMedia(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_exportKey, value);
  }
}
