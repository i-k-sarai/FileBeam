import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:open_file/open_file.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';

class FileBeamRelease {
  final String version;
  final int build;
  final String notes;
  final String? apkUrl;
  final int? apkSize;
  final bool hasIos;

  const FileBeamRelease({
    required this.version,
    required this.build,
    required this.notes,
    required this.apkUrl,
    required this.apkSize,
    required this.hasIos,
  });
}

class AppUpdateService {
  static const _repository = 'i-k-sarai/FileBeam';
  static const _androidUpdate = MethodChannel('com.filebeam/app_update');
  static const sourceUrl =
      'https://github.com/$_repository/releases/latest/download/FileBeam-AltStore.json';

  static Future<FileBeamRelease?> check() async {
    final installed = await PackageInfo.fromPlatform();
    final response = await http
        .get(
          Uri.parse(
            'https://api.github.com/repos/$_repository/releases/latest',
          ),
          headers: {'Accept': 'application/vnd.github+json'},
        )
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw Exception(
        'GitHub returned ${response.statusCode}. Try again later.',
      );
    }
    final release = jsonDecode(response.body) as Map<String, dynamic>;
    final tag = release['tag_name'] as String? ?? '';
    final match = RegExp(r'^v(\d+\.\d+\.\d+)-build\.(\d+)$').firstMatch(tag);
    if (match == null) {
      throw Exception('The latest release has an unrecognized version.');
    }
    final version = match.group(1)!;
    final build = int.parse(match.group(2)!);
    if (!_isNewer(version, build, installed.version, installed.buildNumber)) {
      return null;
    }
    final assets = (release['assets'] as List).cast<Map<String, dynamic>>();
    Map<String, dynamic>? assetNamed(String name) {
      for (final asset in assets) {
        if (asset['name'] == name) return asset;
      }
      return null;
    }

    final apk = assetNamed('FileBeam-$tag.apk');
    final ipa = assetNamed('FileBeam-$tag-unsigned.ipa');
    return FileBeamRelease(
      version: version,
      build: build,
      notes: release['body'] as String? ?? '',
      apkUrl: apk?['browser_download_url'] as String?,
      apkSize: apk?['size'] as int?,
      hasIos: ipa != null && assetNamed('FileBeam-AltStore.json') != null,
    );
  }

  static bool _isNewer(
    String version,
    int build,
    String current,
    String currentBuild,
  ) {
    final nextParts = version.split('.').map(int.parse).toList();
    final currentParts = current
        .split('.')
        .map((part) => int.tryParse(part) ?? 0)
        .toList();
    for (var i = 0; i < nextParts.length; i++) {
      final previous = i < currentParts.length ? currentParts[i] : 0;
      if (nextParts[i] != previous) return nextParts[i] > previous;
    }
    return build > (int.tryParse(currentBuild) ?? 0);
  }

  static Future<void> installAndroid(
    FileBeamRelease release,
    void Function(double) onProgress,
  ) async {
    final url = release.apkUrl;
    if (url == null || release.apkSize == null) {
      throw Exception('This release does not contain an Android APK.');
    }
    var permission = await Permission.requestInstallPackages.status;
    if (!permission.isGranted) {
      permission = await Permission.requestInstallPackages.request();
    }
    if (!permission.isGranted) {
      throw Exception(
        'Allow FileBeam to install apps in Android settings, then try again.',
      );
    }
    final uri = Uri.parse(url);
    if (uri.scheme != 'https' ||
        uri.host != 'github.com' ||
        !uri.path.startsWith('/$_repository/releases/download/')) {
      throw Exception('The APK download link is invalid.');
    }
    final directory = await getTemporaryDirectory();
    final file = File('${directory.path}/filebeam-update-${release.build}.apk');
    final client = http.Client();
    try {
      final response = await client
          .send(http.Request('GET', uri))
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw Exception(
          'APK download failed with status ${response.statusCode}.',
        );
      }
      final sink = file.openWrite();
      var received = 0;
      try {
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 60),
        )) {
          sink.add(chunk);
          received += chunk.length;
          onProgress((received / release.apkSize!).clamp(0.0, 1.0).toDouble());
        }
      } finally {
        await sink.close();
      }
      if (received != release.apkSize) {
        throw Exception('The APK download was incomplete. Try again.');
      }
      final compatibility = await _androidUpdate.invokeMethod<String>(
        'verifyUpdate',
        {'path': file.path, 'build': release.build},
      );
      if (compatibility == 'differentSigner') {
        throw Exception(
          'This update was signed with a different certificate. Keep FileBeam installed to preserve your History and Vault.',
        );
      }
      if (compatibility != 'compatible') {
        throw Exception('This APK could not be verified as a FileBeam update.');
      }
      final result = await OpenFile.open(
        file.path,
        type: 'application/vnd.android.package-archive',
      );
      if (result.type != ResultType.done) {
        throw Exception(
          'Android could not open the installer. ${result.message}',
        );
      }
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    } finally {
      client.close();
    }
  }

  static Future<void> openAltStore({bool addSource = false}) async {
    final uri = addSource
        ? Uri.parse('altstore://source')
              .replace(queryParameters: {'url': sourceUrl})
        : Uri.parse('altstore://viewApp').replace(
            queryParameters: {'bundleID': 'com.p2ptransfer.p2pFileTransfer'},
          );
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw Exception('AltStore Classic could not be opened.');
    }
  }
}
