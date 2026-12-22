import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/app_feedback.dart';
import '../services/recycle_bin_service.dart';
import '../widgets/apple_back_button.dart';
import 'file_thumbnail.dart';

class RecycledFile {
  final String id;
  final String name;
  final String? path;
  final DateTime deletedAt;
  final bool vault;

  const RecycledFile({
    required this.id,
    required this.name,
    required this.path,
    required this.deletedAt,
    required this.vault,
  });
}

class RecycleBinScreen extends StatefulWidget {
  final Future<List<RecycledFile>> Function() load;
  final Future<void> Function(String) restore;
  final Future<void> Function(String) deletePermanently;

  const RecycleBinScreen({
    super.key,
    required this.load,
    required this.restore,
    required this.deletePermanently,
  });

  @override
  State<RecycleBinScreen> createState() => _RecycleBinScreenState();
}

class _RecycleBinScreenState extends State<RecycleBinScreen> {
  List<RecycledFile>? _files;
  bool _busy = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _reload();
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && !_busy) _reload();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _reload() async {
    try {
      final files = await widget.load();
      if (mounted) setState(() => _files = files);
    } catch (error) {
      if (mounted) {
        setState(() => _files = []);
        AppFeedback.show(
          context,
          message: 'Could not load the recycle bin.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _act(RecycledFile file, {required bool restore}) async {
    if (_busy) return;
    if (!restore) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Delete permanently?'),
          content: Text('${file.name} cannot be recovered after this.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error,
              ),
              child: const Text('Delete permanently'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      if (restore) {
        await widget.restore(file.id);
      } else {
        await widget.deletePermanently(file.id);
      }
      await _reload();
    } catch (_) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not update this file.',
          type: FeedbackType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        leading: fileBeamBackButton(context),
        title: const Text('Recently Deleted'),
      ),
      body: _files == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
              children: [
                Text(
                  'Recycle bin',
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.8,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  'Files are permanently deleted after 30 days.',
                  style: TextStyle(color: cs.onSurface.withValues(alpha: 0.6)),
                ),
                const SizedBox(height: 18),
                if (_files!.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 48),
                    child: Column(
                      children: [
                        Icon(
                          Icons.delete_outline_rounded,
                          size: 48,
                          color: cs.onSurface.withValues(alpha: 0.3),
                        ),
                        const SizedBox(height: 12),
                        const Text('No recently deleted files'),
                      ],
                    ),
                  ),
                for (final file in _files!)
                  Card(
                    margin: const EdgeInsets.only(bottom: 10),
                    clipBehavior: Clip.antiAlias,
                    child: ListTile(
                      contentPadding: const EdgeInsets.fromLTRB(15, 7, 8, 7),
                      leading: FileThumbnail(
                        fileName: file.name,
                        path: file.path,
                        vault: file.vault,
                        fallback: Icons.insert_drive_file_outlined,
                        color: cs.primary,
                      ),
                      title: Text(
                        file.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      subtitle: Text(
                        '${RecycleBinService.daysLeft(file.deletedAt)} days remaining',
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurface.withValues(alpha: 0.56),
                        ),
                      ),
                      trailing: PopupMenuButton<bool>(
                        enabled: !_busy,
                        onSelected: (restore) => _act(file, restore: restore),
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: true, child: Text('Recover')),
                          PopupMenuItem(
                            value: false,
                            child: Text('Delete permanently'),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
    );
  }
}

class RecycleBinTile extends StatelessWidget {
  final VoidCallback onTap;
  const RecycleBinTile({super.key, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      child: ListTile(
        leading: Icon(Icons.delete_outline_rounded, color: cs.primary),
        title: const Text(
          'Recently Deleted',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: const Text('Recover files or delete them permanently'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      ),
    );
  }
}
