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
import '../widgets/image_gallery_screen.dart';
import '../widgets/file_thumbnail.dart';
import '../widgets/filebeam_design.dart';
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
  bool _busy = false;
  bool _selectionMode = false;
  String? _direction;
  List<TransferRecord> get _visibleRecords => _records
      .where((r) => _direction == null || r.direction == _direction)
      .toList();

  void startSelection() {
    if (!_loading && !_busy && _visibleRecords.isNotEmpty) {
      setState(() => _selectionMode = true);
    }
  }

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
    setState(() {
      _selectionMode = true;
      _selectedIds.add(id);
    });
  }

  void _toggleSelection(String id) {
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _selectAll() {
    if (_busy) return;
    final visible = _visibleRecords;
    setState(() {
      if (_selectedIds.length == visible.length) {
        _selectedIds.clear();
      } else {
        _selectedIds.addAll(visible.map((record) => record.id));
      }
    });
  }

  void _cancelSelection() => setState(() {
    _selectedIds.clear();
    _selectionMode = false;
  });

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

    if (MediaViewerScreen.isImage(record.fileName)) {
      await ImageGalleryScreen.openFiles(
        context,
        selectedId: record.id,
        files: _visibleRecords.map(
          (entry) => (id: entry.id, name: entry.fileName, path: entry.filePath),
        ),
      );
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
    if (_loading) return const Center(child: CircularProgressIndicator());
    final records = _visibleRecords;
    final theme = Theme.of(context);
    const filters = [(null, 'All'), ('received', 'Received'), ('sent', 'Sent')];
    final groups = <String, List<TransferRecord>>{};
    for (final record in records) {
      final date = _formatDate(record.timestamp);
      (groups[date == _formatDate(DateTime.now()) ? 'Today' : date] ??= []).add(
        record,
      );
    }
    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
            children: [
              if (_selectionMode) ...[
                Row(
                  children: [
                    IconButton(
                      tooltip: 'Exit selection',
                      onPressed: _cancelSelection,
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                    Expanded(
                      child: Text(
                        '${_selectedIds.length} selected',
                        style: theme.textTheme.titleLarge,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Select all visible transfers',
                      onPressed: _selectAll,
                      icon: const Icon(Icons.select_all_rounded),
                    ),
                  ],
                ),
                FileBeamSummary(
                  title:
                      '${formatBytes(records.where((r) => _selectedIds.contains(r.id)).fold<int>(0, (size, r) => size + r.fileSize))} selected',
                ),
              ] else
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: ToggleButtons(
                      constraints: const BoxConstraints(minHeight: 36),
                      borderRadius: BorderRadius.circular(18),
                      borderColor: theme.colorScheme.outline,
                      selectedBorderColor: theme.colorScheme.outline,
                      fillColor: theme.colorScheme.primary,
                      color: theme.colorScheme.primary,
                      selectedColor: theme.colorScheme.onPrimary,
                      textStyle: theme.textTheme.labelLarge,
                      isSelected: [
                        for (final (direction, _) in filters)
                          _direction == direction,
                      ],
                      onPressed: (index) =>
                          setState(() => _direction = filters[index].$1),
                      children: [
                        for (final (_, label) in filters)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            child: Text(label),
                          ),
                      ],
                    ),
                  ),
                ),
              if (groups.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(child: Text('No transfers to show')),
                ),
              for (final group in groups.entries) ...[
                Padding(
                  padding: const EdgeInsets.only(top: 16, bottom: 8),
                  child: Text(group.key, style: theme.textTheme.labelLarge),
                ),
                Card(
                  margin: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (final (i, record) in group.value.indexed) ...[
                        if (i > 0) const Divider(height: 1),
                        _historyTile(record),
                      ],
                    ],
                  ),
                ),
              ],
              if (!_selectionMode) ...[
                const SizedBox(height: 18),
                Text('Manage', style: theme.textTheme.labelLarge),
                const SizedBox(height: 8),
                RecycleBinTile(onTap: _openBin),
              ],
            ],
          ),
        ),
        if (_selectionMode)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8,
              children: [
                if (FeatureFlags.isVaultEnabled)
                  FilledButton(
                    onPressed: _selectedIds.isEmpty || _busy
                        ? null
                        : () => _runBulkAction(_moveSelectedToVault),
                    child: const Text('Move to Vault'),
                  ),
                OutlinedButton(
                  onPressed: _selectedIds.isEmpty || _busy
                      ? null
                      : () => _runBulkAction(_deleteSelected),
                  child: const Text('Move to Recently Deleted'),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Future<void> _runBulkAction(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      if (mounted) _cancelSelection();
    } catch (_) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not finish updating the selected files.',
          type: FeedbackType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _historyTile(TransferRecord record) {
    final cs = Theme.of(context).colorScheme;
    final sent = record.direction == 'sent';
    final received = record.direction == 'received';
    final hasFile = record.fileExists;
    return ListTile(
      selected: _selectedIds.contains(record.id),
      leading: FileThumbnail(
        fileName: record.fileName,
        path: hasFile ? record.filePath : null,
        fallback: _fileIcon(record.fileName),
        color: cs.primary,
      ),
      title: Text(
        record.fileName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(formatBytes(record.fileSize)),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (sent || received)
            Tooltip(
              message: sent ? 'Sent' : 'Received',
              child: FileBeamTransferIcon(
                glyph: sent
                    ? FileBeamTransferGlyph.sent
                    : FileBeamTransferGlyph.received,
                color: sent ? cs.primary : cs.tertiary,
              ),
            ),
          if (_selectionMode)
            Checkbox(
              value: _selectedIds.contains(record.id),
              onChanged: _busy ? null : (_) => _toggleSelection(record.id),
            ),
        ],
      ),
      onTap: _busy
          ? null
          : _selectionMode
          ? () => _toggleSelection(record.id)
          : hasFile
          ? () => _openFile(record)
          : () => _showFileUnavailable(record),
      onLongPress: _busy ? null : () => _startSelection(record.id),
    );
  }
}
