import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:open_file/open_file.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../services/app_feedback.dart';
import '../services/history_service.dart';
import '../services/recycle_bin_service.dart';
import '../services/storage_diagnostics.dart';
import '../services/vault_service.dart';
import '../services/vault_database.dart';
import '../services/vault_paths.dart';
import '../widgets/apple_back_button.dart';
import '../widgets/file_thumbnail.dart';
import '../widgets/media_viewer.dart';
import '../widgets/image_gallery_screen.dart';
import '../widgets/filebeam_design.dart';
import '../widgets/recycle_bin_screen.dart';
import '../services/recycle_bin_maintenance.dart';

class StorageScreen extends StatefulWidget {
  const StorageScreen({super.key}) : openVaultBin = null, openVaultFile = null;

  const StorageScreen.vault({
    super.key,
    required Future<void> Function() this.openVaultBin,
    required Future<void> Function(VaultItem, List<VaultItem>)
    this.openVaultFile,
  });

  bool get vaultOnly => openVaultFile != null;
  final Future<void> Function()? openVaultBin;
  final Future<void> Function(VaultItem, List<VaultItem>)? openVaultFile;

  @override
  State<StorageScreen> createState() => _StorageScreenState();
}

class _StorageFile {
  final String id;
  final String name;
  final String path;
  final int size;
  final TransferRecord? record;
  final bool recentlyDeleted;
  final bool vault;
  final int? vaultId;
  final bool temporary;

  const _StorageFile({
    required this.id,
    required this.name,
    required this.path,
    required this.size,
    required this.record,
    required this.recentlyDeleted,
    this.vault = false,
    this.vaultId,
    this.temporary = false,
  });
}

class _StorageScreenState extends State<StorageScreen> {
  List<_StorageFile> _files = [];
  List<_StorageFile> _vaultFiles = [];
  final Set<String> _selectedIds = <String>{};
  bool _loading = true;
  int get _tab => widget.vaultOnly ? 1 : 0;

  bool _selectionMode = false;
  List<_StorageFile> get _visibleFiles => _tab == 0 ? _files : _vaultFiles;
  int get _totalBytes => _visibleFiles.fold(0, (sum, file) => sum + file.size);

  @override
  void initState() {
    super.initState();
    _reload();
    StorageDiagnostics.printStorage();
  }

  Future<void> _reload() async {
    final records = widget.vaultOnly
        ? <TransferRecord>[]
        : await HistoryService.getHistory();
    final deleted = widget.vaultOnly
        ? <String, DateTime>{}
        : await RecycleBinService.entries(RecycleBinScope.history);
    final byPath = {
      for (final record in records)
        if (record.filePath != null) record.filePath!: record,
    };
    final temporary = await getTemporaryDirectory();
    final roots = widget.vaultOnly
        ? <Directory>[]
        : [
            await getApplicationDocumentsDirectory(),
            await getApplicationSupportDirectory(),
            if (Platform.isIOS || Platform.isMacOS) await getLibraryDirectory(),
            temporary,
          ];
    final temporaryRoot = temporary.path;
    final scanned = <String, _StorageFile>{};

    for (final root in roots) {
      if (!root.existsSync()) continue;
      await for (final entity in root.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is! File || VaultPaths.isVaultPath(entity.path)) continue;
        try {
          final stat = await entity.stat();
          if (stat.size == 0) continue;
          final record = byPath[entity.path];
          scanned[entity.path] = _StorageFile(
            id: record?.id ?? 'orphan-${entity.path}',
            name: record?.fileName ?? entity.uri.pathSegments.last,
            path: entity.path,
            size: stat.size,
            record: record,
            recentlyDeleted: record != null && deleted.containsKey(record.id),
            temporary: entity.path.startsWith(
              '$temporaryRoot${Platform.pathSeparator}',
            ),
          );
        } catch (_) {
          // Ignore files that disappear during the scan.
        }
      }
    }

    final files = scanned.values.toList()
      ..sort((a, b) => b.size.compareTo(a.size));
    final vaultDeleted = widget.vaultOnly
        ? await RecycleBinService.entries(RecycleBinScope.vault)
        : <String, DateTime>{};
    final vaultFiles = <_StorageFile>[];
    for (final item
        in widget.vaultOnly ? await VaultService.getItems() : const <Never>[]) {
      final encrypted = File(item.vaultPath);
      if (!encrypted.existsSync()) continue;
      var size = await encrypted.length();
      final preview = File('${item.vaultPath}.preview');
      if (preview.existsSync()) size += await preview.length();
      vaultFiles.add(
        _StorageFile(
          id: 'vault-${item.id}',
          name: item.fileName,
          path: item.vaultPath,
          size: size,
          record: null,
          recentlyDeleted: vaultDeleted.containsKey(item.id.toString()),
          vault: true,
          vaultId: item.id,
        ),
      );
    }
    vaultFiles.sort((a, b) => b.size.compareTo(a.size));
    if (!mounted) return;
    setState(() {
      _files = files;
      _vaultFiles = vaultFiles;
      _selectedIds.removeWhere(
        (id) => !_visibleFiles.any((file) => file.id == id),
      );
      _loading = false;
    });
  }

  void _toggleSelection(String id) {
    setState(() {
      _selectionMode = true;
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _selectAll() {
    setState(() {
      if (_selectedIds.length == _visibleFiles.length) {
        _selectedIds.clear();
      } else {
        _selectedIds
          ..clear()
          ..addAll(_visibleFiles.map((file) => file.id));
      }
    });
  }

  Future<void> _openFile(_StorageFile file) async {
    if (file.vault) {
      final items = await VaultService.getItems();
      final byId = {for (final item in items) item.id: item};
      final item = byId[file.vaultId];
      if (mounted && item != null) {
        await widget.openVaultFile?.call(item, [
          for (final entry in _visibleFiles) ?byId[entry.vaultId],
        ]);
      }
      return;
    }
    if (!File(file.path).existsSync()) {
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
    if (MediaViewerScreen.isImage(file.name)) {
      await ImageGalleryScreen.openFiles(
        context,
        selectedId: file.id,
        files: _visibleFiles.map(
          (entry) => (id: entry.id, name: entry.name, path: entry.path),
        ),
      );
      return;
    }

    try {
      if (MediaViewerScreen.canPreview(file.name)) {
        await Navigator.push(
          context,
          MaterialPageRoute(
            builder: (_) =>
                MediaViewerScreen(filePath: file.path, fileName: file.name),
          ),
        );
        return;
      }
      final result = await OpenFile.open(file.path);
      if (result.type != ResultType.done && mounted) {
        await SharePlus.instance.share(ShareParams(files: [XFile(file.path)]));
      }
    } catch (_) {
      if (mounted) {
        await SharePlus.instance.share(ShareParams(files: [XFile(file.path)]));
      }
    }
  }

  Future<void> _deleteSelected() async {
    final selected = _visibleFiles
        .where((file) => _selectedIds.contains(file.id))
        .toList();
    if (selected.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Move to Recently Deleted?'),
        content: Text(
          '${selected.length} file${selected.length == 1 ? '' : 's'} will be kept for 30 days before automatic deletion. Vault files are not affected.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Move'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    if (_tab == 1) {
      await RecycleBinService.moveMany(
        RecycleBinScope.vault,
        selected.map((file) => file.vaultId.toString()),
      );
    } else {
      final ids = <String>[];
      for (final file in selected) {
        final record =
            file.record ??
            await HistoryService.registerExistingFile(
              filePath: file.path,
              fileName: file.name,
              fileSize: file.size,
            );
        ids.add(record.id);
      }
      await RecycleBinService.moveMany(RecycleBinScope.history, ids);
    }
    _selectedIds.clear();
    _selectionMode = false;
    await _reload();
    if (mounted) {
      AppFeedback.show(
        context,
        message:
            '${selected.length} file${selected.length == 1 ? '' : 's'} moved to Recently Deleted.',
        type: FeedbackType.info,
      );
    }
  }

  Future<void> _cleanTemporaryFiles() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clean temporary files?'),
        content: const Text(
          'FileBeam will remove temporary files older than one hour. Active or recently created files will be left untouched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Clean'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final result = await StorageDiagnostics.cleanupTemporaryFiles();
    await _reload();
    if (mounted) {
      AppFeedback.show(
        context,
        message: result.files == 0
            ? 'No stale temporary files found.'
            : 'Removed ${result.files} temporary files (${_formatBytes(result.bytes)}).',
        type: FeedbackType.success,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        leading: _selectionMode
            ? IconButton(
                tooltip: 'Exit selection',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => setState(() {
                  _selectionMode = false;
                  _selectedIds.clear();
                }),
              )
            : fileBeamBackButton(context),
        title: Text(
          _selectionMode
              ? '${_selectedIds.length} selected'
              : (_tab == 0 ? 'Storage' : 'Vault storage'),
        ),
        actions: _selectionMode
            ? [
                IconButton(
                  tooltip: 'Select all',
                  onPressed: _selectAll,
                  icon: const Icon(Icons.select_all_rounded),
                ),
                IconButton(
                  tooltip: 'Move to Recently Deleted',
                  onPressed: _selectedIds.isEmpty ? null : _deleteSelected,
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
              ]
            : null,
      ),
      body: RefreshIndicator(
        onRefresh: _reload,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : _buildFileList(cs),
      ),
    );
  }

  Future<void> _openRecentlyDeleted() async {
    if (widget.vaultOnly) {
      await widget.openVaultBin?.call();
    } else {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => RecycleBinScreen(
            load: () async {
              await RecycleBinMaintenance.purgeHistory();
              final records = await HistoryService.getHistory();
              final deleted = await RecycleBinService.entries(
                RecycleBinScope.history,
              );
              return [
                for (final file in records)
                  if (deleted[file.id] case final date?)
                    RecycledFile(
                      id: file.id,
                      name: file.fileName,
                      path: file.filePath,
                      deletedAt: date,
                      vault: false,
                    ),
              ]..sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
            },
            restore: (id) =>
                RecycleBinService.remove(RecycleBinScope.history, id),
            deletePermanently: (id) async {
              await HistoryService.deleteRecord(id);
              await RecycleBinService.remove(RecycleBinScope.history, id);
            },
          ),
        ),
      );
    }
    if (mounted) await _reload();
  }

  Widget _buildFileList(ColorScheme cs) {
    final temporaryBytes = _visibleFiles
        .where((file) => file.temporary)
        .fold(0, (sum, file) => sum + file.size);
    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      itemCount: _visibleFiles.length + 2,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              FileBeamSummary(
                title: _formatBytes(_totalBytes),
                detail: widget.vaultOnly
                    ? 'Encrypted files and previews'
                    : 'App files used',
                child: widget.vaultOnly
                    ? null
                    : Column(
                        spacing: 8,
                        children: [
                          LinearProgressIndicator(
                            value: _totalBytes == 0
                                ? 0
                                : temporaryBytes / _totalBytes,
                            borderRadius: BorderRadius.circular(4),
                            color: cs.tertiary,
                            backgroundColor: cs.tertiaryContainer,
                          ),
                          Row(
                            children: [
                              const Expanded(child: Text('Temporary')),
                              Text(_formatBytes(temporaryBytes)),
                            ],
                          ),
                        ],
                      ),
              ),
              if (!widget.vaultOnly)
                OutlinedButton(
                  onPressed: temporaryBytes == 0 ? null : _cleanTemporaryFiles,
                  child: const Text('Clean temporary files'),
                ),
              Row(
                children: [
                  const Expanded(child: Text('Files · Largest first')),
                  if (_visibleFiles.isNotEmpty && !_selectionMode)
                    TextButton(
                      onPressed: () => setState(() => _selectionMode = true),
                      child: const Text('Select'),
                    ),
                ],
              ),
              if (_visibleFiles.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16),
                  child: Text('No files to show'),
                ),
            ],
          );
        }
        if (index == _visibleFiles.length + 1) {
          return RecycleBinTile(onTap: _openRecentlyDeleted);
        }
        return _fileTile(_visibleFiles[index - 1], cs);
      },
    );
  }

  Widget _fileTile(_StorageFile file, ColorScheme cs) {
    final selected = _selectedIds.contains(file.id);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        onTap: () =>
            _selectionMode ? _toggleSelection(file.id) : _openFile(file),
        onLongPress: () => _toggleSelection(file.id),
        leading: _selectionMode
            ? Checkbox(
                value: selected,
                onChanged: (_) => _toggleSelection(file.id),
              )
            : FileThumbnail(
                fileName: file.name,
                path: file.path,
                vault: file.vault,
                fallback: Icons.insert_drive_file_outlined,
                color: cs.primary,
              ),
        title: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: file.temporary || file.recentlyDeleted
            ? Text(
                [
                  if (file.temporary) 'Temporary',
                  if (file.recentlyDeleted) 'Recently Deleted',
                ].join(' · '),
              )
            : null,
        trailing: Text(_formatBytes(file.size)),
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
