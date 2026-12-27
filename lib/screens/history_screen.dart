import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:open_file/open_file.dart';
import 'package:share_plus/share_plus.dart';

import '../services/app_feedback.dart';
import '../services/feature_flags.dart';
import '../services/history_service.dart';
import '../services/recycle_bin_service.dart';
import '../services/recycle_bin_maintenance.dart';
import '../services/vault_service.dart';
import '../transfer.dart';
import '../widgets/media_viewer.dart';
import '../widgets/file_thumbnail.dart';
import '../widgets/recycle_bin_screen.dart';

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  @override
  State<HistoryScreen> createState() => HistoryScreenState();
}

class HistoryScreenState extends State<HistoryScreen> {
  List<TransferRecord> _records = [];
  final Set<String> _selectedIds = <String>{};
  bool _loading = true;

  bool get _selectionMode => _selectedIds.isNotEmpty;

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    await _purgeExpired();
    final records = await HistoryService.getHistory();
    final deleted = await RecycleBinService.entries(RecycleBinScope.history);
    if (!mounted) return;
    setState(() {
      _records = records.where((r) => !deleted.containsKey(r.id)).toList();
      _selectedIds.removeWhere(
        (id) => !_records.any((record) => record.id == id),
      );
      _loading = false;
    });
  }

  void _startSelection(String id) {
    setState(() => _selectedIds.add(id));
  }

  void _toggleSelection(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _selectAll() {
    setState(() {
      if (_selectedIds.length == _records.length) {
        _selectedIds.clear();
      } else {
        _selectedIds
          ..clear()
          ..addAll(_records.map((record) => record.id));
      }
    });
  }

  void _cancelSelection() => setState(_selectedIds.clear);

  Future<void> _openFile(TransferRecord record) async {
    if (record.filePath == null) return;

    final file = File(record.filePath!);
    if (!file.existsSync()) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'The saved copy of ${record.fileName} is missing.',
          type: FeedbackType.error,
        );
      }
      return;
    }

    try {
      if (MediaViewerScreen.canPreview(record.fileName)) {
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) => MediaViewerScreen(
              filePath: record.filePath!,
              fileName: record.fileName,
            ),
          ),
        );
        return;
      }
      final result = await OpenFile.open(record.filePath!);
      if (result.type != ResultType.done && mounted) {
        await SharePlus.instance.share(
          ShareParams(files: [XFile(record.filePath!)]),
        );
      }
    } catch (_) {
      if (mounted) {
        await SharePlus.instance.share(
          ShareParams(files: [XFile(record.filePath!)]),
        );
      }
    }
  }

  Future<void> _deletePermanently(String id) async {
    final records = await HistoryService.getHistory();
    if (records.any((r) => r.id == id)) {
      await HistoryService.deleteRecord(id);
    }
    await RecycleBinService.remove(RecycleBinScope.history, id);
  }

  Future<void> _purgeExpired() => RecycleBinMaintenance.purgeHistory();

  Future<List<RecycledFile>> _loadBin() async {
    await _purgeExpired();
    final deleted = await RecycleBinService.entries(RecycleBinScope.history);
    final records = await HistoryService.getHistory();
    final files = [
      for (final r in records)
        if (deleted[r.id] != null)
          RecycledFile(
            id: r.id,
            name: r.fileName,
            path: r.filePath,
            deletedAt: deleted[r.id]!,
            vault: false,
          ),
    ];
    files.sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    return files;
  }

  Future<void> _openBin() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => RecycleBinScreen(
          load: _loadBin,
          restore: (id) =>
              RecycleBinService.remove(RecycleBinScope.history, id),
          deletePermanently: _deletePermanently,
        ),
      ),
    );
    if (mounted) await reload();
  }

  Future<int> _moveRecordsToVault(Iterable<TransferRecord> records) async {
    var moved = 0;
    for (final record in records) {
      if (record.filePath == null || !record.fileExists) continue;
      final item = await VaultService.copyToVault(
        fileName: record.fileName,
        fileSize: record.fileSize,
        direction: record.direction,
        originalTimestamp: record.timestamp,
        sourcePath: record.filePath!,
      );
      if (item != null) {
        await HistoryService.deleteRecord(record.id);
        moved++;
      }
    }
    return moved;
  }

  Future<void> _moveSelectedToVault() async {
    final selected = _records
        .where((record) => _selectedIds.contains(record.id))
        .toList();
    final moved = await _moveRecordsToVault(selected);
    _selectedIds.clear();
    await reload();
    if (mounted) {
      AppFeedback.show(
        context,
        message:
            '$moved of ${selected.length} file${selected.length == 1 ? '' : 's'} moved to vault.',
        type: moved == selected.length
            ? FeedbackType.success
            : FeedbackType.info,
      );
    }
  }

  Future<void> _deleteSelected() async {
    final ids = _selectedIds.toList();
    await RecycleBinService.moveMany(RecycleBinScope.history, ids);
    _selectedIds.clear();
    await reload();
    if (mounted) {
      AppFeedback.show(
        context,
        message:
            '${ids.length} file${ids.length == 1 ? '' : 's'} moved to Recently Deleted.',
        type: FeedbackType.info,
      );
    }
  }

  void _showFileUnavailable(TransferRecord record) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) {
        final cs = Theme.of(context).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 8, 22, 28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.folder_off_outlined, size: 30, color: cs.error),
                const SizedBox(height: 12),
                Text(
                  'Saved copy unavailable',
                  style: Theme.of(context).textTheme.titleLarge
                      ?.copyWith(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Text(
                  '${record.fileName} was recorded before FileBeam began saving sent files locally. The original file cannot be recovered from this history entry.',
                  style: TextStyle(color: cs.onSurface.withValues(alpha: 0.65)),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Understood'),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  String _formatDate(DateTime dt) {
    final now = DateTime.now();
    final diff = now.difference(dt);
    if (diff.inMinutes < 1) return 'Just now';
    if (diff.inHours < 1) return '${diff.inMinutes}m ago';
    if (diff.inDays < 1) return '${diff.inHours}h ago';
    if (diff.inDays == 1) return 'Yesterday';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    return '${dt.day}/${dt.month}/${dt.year}';
  }

  IconData _fileIcon(String name) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    switch (ext) {
      case 'jpg':
      case 'jpeg':
      case 'png':
      case 'gif':
      case 'webp':
      case 'bmp':
        return Icons.image_outlined;
      case 'mp4':
      case 'mov':
      case 'avi':
      case 'mkv':
        return Icons.movie_outlined;
      case 'mp3':
      case 'wav':
      case 'aac':
      case 'flac':
        return Icons.music_note_outlined;
      case 'pdf':
        return Icons.picture_as_pdf_outlined;
      case 'doc':
      case 'docx':
      case 'txt':
      case 'rtf':
        return Icons.description_outlined;
      case 'zip':
      case 'rar':
      case 'tar':
      case 'gz':
        return Icons.folder_zip_outlined;
      case 'apk':
        return Icons.android_outlined;
      default:
        return Icons.insert_drive_file_outlined;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      itemCount: _records.length + 2 + (_records.isEmpty ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 18),
            child: _selectionMode
                ? Row(
                    children: [
                      IconButton(
                        tooltip: 'Cancel selection',
                        onPressed: _cancelSelection,
                        icon: const Icon(Icons.close_rounded),
                      ),
                      Expanded(
                        child: Text(
                          '${_selectedIds.length} selected',
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Select all',
                        onPressed: _selectAll,
                        icon: const Icon(Icons.select_all_rounded),
                      ),
                      if (FeatureFlags.isVaultEnabled)
                        IconButton(
                          tooltip: 'Move to vault',
                          onPressed: _moveSelectedToVault,
                          icon: Icon(Icons.shield_rounded, color: cs.primary),
                        ),
                      IconButton(
                        tooltip: 'Move to Recently Deleted',
                        onPressed: _deleteSelected,
                        icon: Icon(Icons.delete_outline, color: cs.error),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Your transfers',
                        style: Theme.of(context).textTheme.headlineMedium
                            ?.copyWith(
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.8,
                            ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        'Sent and received files, all in one place.',
                        style: TextStyle(
                          color: cs.onSurface.withValues(alpha: 0.6),
                        ),
                      ),
                    ],
                  ),
          );
        }

        if (index == 1) return RecycleBinTile(onTap: _openBin);
        if (_records.isEmpty) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 48),
            child: Column(
              children: [
                Icon(
                  Icons.history,
                  size: 56,
                  color: cs.onSurface.withValues(alpha: 0.2),
                ),
                const SizedBox(height: 16),
                const Text('No transfer history'),
                const SizedBox(height: 6),
                Text(
                  'Files you send or receive will appear here',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.5),
                  ),
                ),
              ],
            ),
          );
        }
        final record = _records[index - 2];
        final isSent = record.direction == 'sent';
        final hasFile = record.fileExists;

        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 15,
                vertical: 7,
              ),
              leading: _selectionMode
                  ? Checkbox(
                      value: _selectedIds.contains(record.id),
                      onChanged: (_) => _toggleSelection(record.id),
                    )
                  : FileThumbnail(
                      fileName: record.fileName,
                      path: hasFile ? record.filePath : null,
                      fallback: _fileIcon(record.fileName),
                      color: isSent ? cs.tertiary : cs.primary,
                    ),
              title: Text(
                record.fileName,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  children: [
                    Icon(
                      isSent ? Icons.arrow_upward : Icons.arrow_downward,
                      size: 12,
                      color: isSent ? cs.tertiary : cs.primary,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        '${isSent ? "Sent" : "Received"} · ${formatBytes(record.fileSize)} · ${_formatDate(record.timestamp)}',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface.withValues(alpha: 0.56),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              trailing: Icon(
                hasFile ? Icons.open_in_new_rounded : Icons.info_outline,
                size: 19,
                color: hasFile
                    ? cs.primary
                    : cs.onSurface.withValues(alpha: 0.3),
              ),
              onTap: _selectionMode
                  ? () => _toggleSelection(record.id)
                  : hasFile
                  ? () => _openFile(record)
                  : () => _showFileUnavailable(record),
              onLongPress: () => _selectionMode
                  ? _toggleSelection(record.id)
                  : _startSelection(record.id),
            ),
          ),
        );
      },
    );
  }
}
