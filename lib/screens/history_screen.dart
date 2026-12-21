import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:open_file/open_file.dart';
import 'package:share_plus/share_plus.dart';

import '../services/app_feedback.dart';
import '../services/feature_flags.dart';
import '../services/history_service.dart';
import '../services/vault_service.dart';
import '../transfer.dart';
import '../widgets/media_viewer.dart';

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  @override
  State<HistoryScreen> createState() => HistoryScreenState();
}

class HistoryScreenState extends State<HistoryScreen> {
  List<TransferRecord> _records = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    reload();
  }

  Future<void> reload() async {
    final records = await HistoryService.getHistory();
    if (!mounted) return;
    setState(() {
      _records = records;
      _loading = false;
    });
  }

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

  Future<void> _deleteRecord(TransferRecord record) async {
    await HistoryService.deleteRecord(record.id);
    await reload();
    if (mounted) {
      AppFeedback.show(
        context,
        message: 'Removed ${record.fileName} from history.',
        type: FeedbackType.info,
      );
    }
  }

  Future<void> _copyToVault(TransferRecord record) async {
    if (record.filePath == null || !record.fileExists) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'File not available to copy.',
          type: FeedbackType.error,
        );
      }
      return;
    }

    final item = await VaultService.copyToVault(
      fileName: record.fileName,
      fileSize: record.fileSize,
      direction: record.direction,
      originalTimestamp: record.timestamp,
      sourcePath: record.filePath!,
    );

    if (item != null) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: '${record.fileName} copied to vault.',
          type: FeedbackType.success,
        );
      }
    }
  }

  void _showItemActions(TransferRecord record) {
    final cs = Theme.of(context).colorScheme;
    final vaultEnabled = FeatureFlags.isVaultEnabled;

    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.open_in_new_rounded),
                title: const Text('Open'),
                enabled: record.fileExists,
                onTap: () {
                  Navigator.pop(ctx);
                  _openFile(record);
                },
              ),
              if (vaultEnabled && record.fileExists)
                ListTile(
                  leading: Icon(Icons.shield_rounded, color: cs.primary),
                  title: const Text('Copy to vault'),
                  subtitle: const Text('Keep the original in transfer history'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _copyToVault(record);
                  },
                ),
              ListTile(
                leading: Icon(Icons.delete_outline, color: cs.error),
                title: Text('Delete', style: TextStyle(color: cs.error)),
                onTap: () {
                  Navigator.pop(ctx);
                  _deleteRecord(record);
                },
              ),
            ],
          ),
        ),
      ),
    );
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

    if (_records.isEmpty) {
      return Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.history,
              size: 56,
              color: cs.onSurface.withValues(alpha: 0.2),
            ),
            const SizedBox(height: 16),
            Text(
              'No transfer history',
              style: TextStyle(
                fontSize: 15,
                color: cs.onSurface.withValues(alpha: 0.5),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Files you send or receive will appear here',
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurface.withValues(alpha: 0.4),
              ),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      itemCount: _records.length + 1,
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Your transfers',
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.8,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  'Sent and received files, all in one place.',
                  style: TextStyle(color: cs.onSurface.withValues(alpha: 0.6)),
                ),
              ],
            ),
          );
        }

        final record = _records[index - 1];
        final isSent = record.direction == 'sent';
        final hasFile = record.fileExists;

        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Dismissible(
            key: Key(record.id),
            direction: DismissDirection.endToStart,
            background: Container(
              decoration: BoxDecoration(
                color: cs.error,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 20),
                  child: Icon(Icons.delete, color: cs.onError),
                ),
              ),
            ),
            onDismissed: (_) => _deleteRecord(record),
            child: Card(
              margin: EdgeInsets.zero,
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 15,
                  vertical: 7,
                ),
                leading: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: (isSent ? cs.tertiary : cs.primary).withValues(
                      alpha: 0.14,
                    ),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    _fileIcon(record.fileName),
                    color: isSent ? cs.tertiary : cs.primary,
                    size: 23,
                  ),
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
                onTap: hasFile
                    ? () => _openFile(record)
                    : () => _showFileUnavailable(record),
                onLongPress: () => _showItemActions(record),
              ),
            ),
          ),
        );
      },
    );
  }
}
