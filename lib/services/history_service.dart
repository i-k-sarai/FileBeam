import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_storage_paths.dart';

class TransferRecord {
  final String id;
  final String fileName;
  final int fileSize;
  final String direction; // 'sent' or 'received'
  final DateTime timestamp;
  final String? filePath; // local path if saved

  TransferRecord({
    required this.id,
    required this.fileName,
    required this.fileSize,
    required this.direction,
    required this.timestamp,
    this.filePath,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'fileName': fileName,
    'fileSize': fileSize,
    'direction': direction,
    'timestamp': timestamp.toIso8601String(),
    'filePath': AppStoragePaths.relativeToFolder(filePath, 'transfers'),
  };

  factory TransferRecord.fromJson(
    Map<String, dynamic> json, {
    required String documentsPath,
  }) {
    return TransferRecord(
      id: json['id'] as String,
      fileName: json['fileName'] as String,
      fileSize: json['fileSize'] as int,
      direction: json['direction'] as String,
      timestamp: DateTime.parse(json['timestamp'] as String),
      filePath: AppStoragePaths.resolve(
        json['filePath'] as String?,
        'transfers',
        documentsPath,
      ),
    );
  }

  bool get fileExists => filePath != null && File(filePath!).existsSync();
}

class HistoryService {
  static const _key = 'transfer_history';

  static Future<List<TransferRecord>> getHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return [];
    final list = jsonDecode(raw) as List;
    final documents = await getApplicationDocumentsDirectory();
    final records = list
        .map(
          (e) => TransferRecord.fromJson(
            e as Map<String, dynamic>,
            documentsPath: documents.path,
          ),
        )
        .toList();
    // Persist legacy absolute paths as relative paths once they are rebased.
    if (records.asMap().entries.any(
      (entry) =>
          (list[entry.key] as Map<String, dynamic>)['filePath'] !=
          entry.value.toJson()['filePath'],
    )) {
      await _saveHistory(records);
    }
    return records..sort((a, b) => b.timestamp.compareTo(a.timestamp));
  }

  static Future<void> _saveHistory(List<TransferRecord> records) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _key,
      jsonEncode(records.map((r) => r.toJson()).toList()),
    );
  }

  static Future<TransferRecord> addSentRecord({
    required String fileName,
    required int fileSize,
    required List<int> fileData,
  }) async {
    final filePath = await _saveTransferFile(fileName, fileData);
    final records = await getHistory();
    final record = TransferRecord(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      fileName: fileName,
      fileSize: fileSize,
      direction: 'sent',
      timestamp: DateTime.now(),
      filePath: filePath,
    );
    records.insert(0, record);
    await _saveHistory(records);
    return record;
  }

  static Future<TransferRecord> addSentRecordFromPath({
    required String fileName,
    required int fileSize,
    required String sourcePath,
  }) async {
    final filePath = await _saveTransferFileFromPath(fileName, sourcePath);
    final records = await getHistory();
    final record = TransferRecord(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      fileName: fileName,
      fileSize: fileSize,
      direction: 'sent',
      timestamp: DateTime.now(),
      filePath: filePath,
    );
    records.insert(0, record);
    await _saveHistory(records);
    return record;
  }

  static Future<TransferRecord> addReceivedRecord({
    required String fileName,
    required int fileSize,
    required List<int> fileData,
  }) async {
    final filePath = await _saveTransferFile(fileName, fileData);

    final records = await getHistory();
    final record = TransferRecord(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      fileName: filePath.split('/').last,
      fileSize: fileSize,
      direction: 'received',
      timestamp: DateTime.now(),
      filePath: filePath,
    );
    records.insert(0, record);
    await _saveHistory(records);
    return record;
  }

  static Future<TransferRecord> addReceivedRecordFromPath({
    required String fileName,
    required int fileSize,
    required String sourcePath,
  }) async {
    final filePath = await _saveTransferFileFromPath(fileName, sourcePath);
    final records = await getHistory();
    final record = TransferRecord(
      id: DateTime.now().microsecondsSinceEpoch.toString(),
      fileName: filePath.split('/').last,
      fileSize: fileSize,
      direction: 'received',
      timestamp: DateTime.now(),
      filePath: filePath,
    );
    records.insert(0, record);
    await _saveHistory(records);
    return record;
  }

  /// Registers an existing file so it can participate in the recycle-bin
  /// lifecycle. Used for legacy/orphaned files found by Storage.
  static Future<TransferRecord> registerExistingFile({
    required String filePath,
    String? fileName,
    int? fileSize,
  }) async {
    final file = File(filePath);
    final records = await getHistory();
    final existing = records.where((record) => record.filePath == filePath);
    if (existing.isNotEmpty) return existing.first;
    final stat = await file.stat();
    final record = TransferRecord(
      id: 'storage-${DateTime.now().microsecondsSinceEpoch}',
      fileName: fileName ?? file.uri.pathSegments.last,
      fileSize: fileSize ?? stat.size,
      direction: 'stored',
      timestamp: stat.modified,
      filePath: filePath,
    );
    records.insert(0, record);
    await _saveHistory(records);
    return record;
  }

  static Future<String> _saveTransferFile(
    String fileName,
    List<int> fileData,
  ) async {
    final dir = await getApplicationDocumentsDirectory();
    final transferDir = Directory('${dir.path}/transfers');
    if (!transferDir.existsSync()) {
      transferDir.createSync(recursive: true);
    }

    // Handle duplicate names
    var targetName = fileName;
    var counter = 1;
    while (File('${transferDir.path}/$targetName').existsSync()) {
      final ext = fileName.contains('.') ? '.${fileName.split('.').last}' : '';
      final base = fileName.contains('.')
          ? fileName.substring(0, fileName.lastIndexOf('.'))
          : fileName;
      targetName = '$base ($counter)$ext';
      counter++;
    }

    final filePath = '${transferDir.path}/$targetName';
    await File(filePath).writeAsBytes(fileData);
    return filePath;
  }

  static Future<String> _saveTransferFileFromPath(
    String fileName,
    String sourcePath,
  ) async {
    final dir = await getApplicationDocumentsDirectory();
    final transferDir = Directory('${dir.path}/transfers');
    await transferDir.create(recursive: true);

    var targetName = fileName;
    var counter = 1;
    while (await File('${transferDir.path}/$targetName').exists()) {
      final ext = fileName.contains('.') ? '.${fileName.split('.').last}' : '';
      final base = fileName.contains('.')
          ? fileName.substring(0, fileName.lastIndexOf('.'))
          : fileName;
      targetName = '$base ($counter)$ext';
      counter++;
    }
    final destination = '${transferDir.path}/$targetName';
    await File(sourcePath).copy(destination);
    return destination;
  }

  static Future<void> deleteRecord(String id) async {
    final records = await getHistory();
    final record = records.firstWhere(
      (r) => r.id == id,
      orElse: () => throw StateError('not found'),
    );

    // Delete file if exists
    if (record.filePath != null) {
      final file = File(record.filePath!);
      if (file.existsSync()) {
        await file.delete();
      }
    }

    records.removeWhere((r) => r.id == id);
    await _saveHistory(records);
  }

  static Future<void> clearHistory() async {
    final records = await getHistory();
    for (final r in records) {
      if (r.filePath != null) {
        final file = File(r.filePath!);
        if (file.existsSync()) {
          await file.delete();
        }
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}
