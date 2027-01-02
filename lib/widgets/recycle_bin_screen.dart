import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/app_feedback.dart';
import '../services/recycle_bin_service.dart';
import '../widgets/apple_back_button.dart';
import 'file_thumbnail.dart';
import 'filebeam_design.dart';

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
  bool _selecting = false;
  final _selected = <String>{};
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
      if (mounted) {
        setState(() {
          _files = files;
          _selected.retainAll(files.map((file) => file.id).toSet());
        });
      }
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

  Future<void> _restoreSelected() async {
    if (_busy || _selected.isEmpty) return;
    final ids = _selected.toList();
    setState(() => _busy = true);
    var failures = 0;
    try {
      for (final id in ids) {
        try {
          await widget.restore(id);
        } catch (_) {
          failures++;
        }
      }
      await _reload();
      if (!mounted) return;
      if (failures == 0) {
        setState(() => _selecting = false);
      } else {
        AppFeedback.show(
          context,
          message: 'Some files could not be restored.',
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
        leading: _selecting
            ? IconButton(
                tooltip: 'Exit selection',
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _selecting = false;
                        _selected.clear();
                      }),
                icon: const Icon(Icons.arrow_back_rounded),
              )
            : fileBeamBackButton(context),
        title: Text(
          _selecting ? '${_selected.length} selected' : 'Recently Deleted',
        ),
      ),
      body: _files == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
              children: [
                const FileBeamSummary(
                  title: 'Recover deleted files',
                  detail: 'Files expire 30 days after deletion.',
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
                      selected: _selected.contains(file.id),
                      onTap: _selecting && !_busy
                          ? () => setState(() {
                              if (!_selected.remove(file.id)) {
                                _selected.add(file.id);
                              }
                            })
                          : null,
                      trailing: _selecting
                          ? Checkbox(
                              value: _selected.contains(file.id),
                              onChanged: _busy
                                  ? null
                                  : (selected) => setState(() {
                                      if (selected == true) {
                                        _selected.add(file.id);
                                      } else {
                                        _selected.remove(file.id);
                                      }
                                    }),
                            )
                          : PopupMenuButton<bool>(
                              enabled: !_busy,
                              onSelected: (restore) =>
                                  _act(file, restore: restore),
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: true,
                                  child: Text('Recover'),
                                ),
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
      bottomNavigationBar: _files?.isNotEmpty == true
          ? SafeArea(
              minimum: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: _selecting
                  ? FilledButton(
                      onPressed: _busy || _selected.isEmpty
                          ? null
                          : _restoreSelected,
                      child: const Text('Restore selected'),
                    )
                  : OutlinedButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() => _selecting = true),
                      child: const Text('Select files'),
                    ),
            )
          : null,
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
        leading: Container(
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: cs.primaryContainer,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(
            Icons.restore_from_trash_outlined,
            size: 20,
            color: cs.onPrimaryContainer,
          ),
        ),
        title: const Text(
          'Recently Deleted',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        subtitle: const Text('Restore files within 30 days'),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: onTap,
      ),
    );
  }
}
