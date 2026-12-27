import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:open_file/open_file.dart';
import 'package:share_plus/share_plus.dart';

import '../services/app_feedback.dart';
import '../services/history_service.dart';
import '../services/recycle_bin_service.dart';
import '../widgets/apple_back_button.dart';
import '../widgets/file_thumbnail.dart';
import '../widgets/media_viewer.dart';

class StorageScreen extends StatefulWidget {
  const StorageScreen({super.key});

  @override
  State<StorageScreen> createState() => _StorageScreenState();
}

class _StorageScreenState extends State<StorageScreen> {
  List<TransferRecord> _files = [];
  final Set<String> _selectedIds = <String>{};
  bool _loading = true;

  bool get _selectionMode => _selectedIds.isNotEmpty;
  int get _totalBytes => _files.fold(0, (sum, file) => sum + file.fileSize);

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final records = await HistoryService.getHistory();
    final deleted = await RecycleBinService.entries(RecycleBinScope.history);
    final files =
        records
            .where(
              (record) =>
                  record.filePath != null &&
                  record.fileExists &&
                  !deleted.containsKey(record.id),
            )
            .toList()
          ..sort((a, b) {
            final size = b.fileSize.compareTo(a.fileSize);
            return size != 0 ? size : b.timestamp.compareTo(a.timestamp);
          });

    if (!mounted) return;
    setState(() {
      _files = files;
      _selectedIds.removeWhere((id) => !_files.any((file) => file.id == id));
      _loading = false;
    });
  }

  void _toggleSelection(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _selectAll() {
    setState(() {
      if (_selectedIds.length == _files.length) {
        _selectedIds.clear();
      } else {
        _selectedIds
          ..clear()
          ..addAll(_files.map((file) => file.id));
      }
    });
  }

  Future<void> _openFile(TransferRecord record) async {
    final path = record.filePath;
    if (path == null || !File(path).existsSync()) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'This file is no longer available.',
          type: FeedbackType.error,
        );
      }
      await _reload();
      return;
    }

    try {
      if (MediaViewerScreen.canPreview(record.fileName)) {
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) =>
                MediaViewerScreen(filePath: path, fileName: record.fileName),
          ),
        );
        return;
      }
      final result = await OpenFile.open(path);
      if (result.type != ResultType.done && mounted) {
        await SharePlus.instance.share(ShareParams(files: [XFile(path)]));
      }
    } catch (_) {
      if (mounted) {
        await SharePlus.instance.share(ShareParams(files: [XFile(path)]));
      }
    }
  }

  Future<void> _deleteSelected() async {
    final ids = _selectedIds.toList();
    if (ids.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete files?'),
        content: Text(
          '${ids.length} file${ids.length == 1 ? '' : 's'} will move to Recently Deleted. Vault files are not affected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await RecycleBinService.moveMany(RecycleBinScope.history, ids);
    _selectedIds.clear();
    await _reload();
    if (mounted) {
      AppFeedback.show(
        context,
        message:
            '${ids.length} file${ids.length == 1 ? '' : 's'} moved to Recently Deleted.',
        type: FeedbackType.info,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        leading: fileBeamBackButton(context),
        title: Text(
          _selectionMode ? '${_selectedIds.length} selected' : 'Storage',
        ),
        actions: _selectionMode
            ? [
                IconButton(
                  tooltip: 'Select all',
                  onPressed: _selectAll,
                  icon: const Icon(Icons.select_all_rounded),
                ),
                IconButton(
                  tooltip: 'Delete selected',
                  onPressed: _deleteSelected,
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
              ]
            : null,
      ),
      body: RefreshIndicator(
        onRefresh: _reload,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _files.isEmpty
            ? ListView(
                padding: const EdgeInsets.all(32),
                children: [
                  const SizedBox(height: 80),
                  Icon(Icons.storage_rounded, size: 64, color: cs.primary),
                  const SizedBox(height: 16),
                  const Center(
                    child: Text('No files stored outside the vault.'),
                  ),
                  const SizedBox(height: 8),
                  Center(
                    child: Text(
                      'Received and sent files will appear here.',
                      style: TextStyle(
                        color: cs.onSurface.withValues(alpha: 0.6),
                      ),
                    ),
                  ),
                ],
              )
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
                children: [
                  Card(
                    child: ListTile(
                      leading: Icon(Icons.storage_rounded, color: cs.primary),
                      title: Text(_formatBytes(_totalBytes)),
                      subtitle: Text(
                        '${_files.length} file${_files.length == 1 ? '' : 's'} • largest files first',
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  ..._files.map((file) => _fileTile(file, cs)),
                ],
              ),
      ),
    );
  }

  Widget _fileTile(TransferRecord file, ColorScheme cs) {
    final selected = _selectedIds.contains(file.id);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        onTap: () =>
            _selectionMode ? _toggleSelection(file.id) : _openFile(file),
        onLongPress: () => _toggleSelection(file.id),
        leading: selected
            ? Icon(Icons.check_circle_rounded, color: cs.primary)
            : FileThumbnail(
                fileName: file.fileName,
                path: file.filePath,
                fallback: Icons.insert_drive_file_outlined,
                color: cs.primary,
              ),
        title: Text(
          file.fileName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        subtitle: Text(
          '${_formatBytes(file.fileSize)} • ${file.direction == 'received' ? 'Received' : 'Sent'}',
        ),
        trailing: IconButton(
          tooltip: 'View file',
          onPressed: () => _openFile(file),
          icon: const Icon(Icons.open_in_new_rounded),
        ),
      ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    const units = ['KB', 'MB', 'GB', 'TB'];
    var value = bytes.toDouble();
    var index = -1;
    do {
      value /= 1024;
      index++;
    } while (value >= 1024 && index < units.length - 1);
    return '${value.toStringAsFixed(value >= 10 ? 0 : 1)} ${units[index]}';
  }
}
