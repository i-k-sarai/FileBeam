import 'dart:io';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:open_file/open_file.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../services/app_feedback.dart';
import '../services/vault_crypto.dart';
import '../services/vault_database.dart';
import '../services/vault_service.dart';
import '../transfer.dart';

class VaultScreen extends StatefulWidget {
  const VaultScreen({super.key});

  @override
  State<VaultScreen> createState() => _VaultScreenState();
}

enum _VaultState { loading, setup, locked, unlocked }

class _VaultScreenState extends State<VaultScreen> {
  _VaultState _state = _VaultState.loading;
  List<VaultItem> _items = [];
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  String? _error;
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    _checkState();
  }

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmController.dispose();
    VaultService.cleanupAllTempFiles();
    super.dispose();
  }

  Future<void> _checkState() async {
    final hasPassword = await VaultService.isPasswordSet();
    if (!mounted) return;
    setState(() {
      _state = hasPassword ? _VaultState.locked : _VaultState.setup;
    });
  }

  Future<void> _handleSetup() async {
    final password = _passwordController.text;
    if (password.length < 4) {
      setState(() => _error = 'Use at least 4 characters.');
      return;
    }
    if (password != _confirmController.text) {
      setState(() => _error = 'Passwords do not match.');
      return;
    }
    await VaultService.setPassword(password);
    _passwordController.clear();
    _confirmController.clear();
    await _loadItems();
  }

  Future<void> _handleUnlock() async {
    final ok = await VaultService.verifyPassword(_passwordController.text);
    if (!ok) {
      setState(() => _error = 'Incorrect password.');
      return;
    }
    _passwordController.clear();
    await _loadItems();
  }

  Future<void> _loadItems() async {
    final items = await VaultService.getItems();
    if (!mounted) return;
    setState(() {
      _items = items;
      _state = _VaultState.unlocked;
      _error = null;
    });
  }

  static const _imageExts = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp', 'heic'};
  static const _videoExts = {'mp4', 'mov', 'avi', 'mkv', 'webm', '3gp'};

  String _ext(String name) =>
      name.contains('.') ? name.split('.').last.toLowerCase() : '';

  bool _isImage(String name) => _imageExts.contains(_ext(name));
  bool _isVideo(String name) => _videoExts.contains(_ext(name));

  Future<void> _openFile(VaultItem item) async {
    final encFile = File(item.vaultPath);
    if (!encFile.existsSync()) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'File not found.',
          type: FeedbackType.error,
        );
      }
      return;
    }

    if (_isImage(item.fileName)) {
      await _viewImage(item);
    } else if (_isVideo(item.fileName)) {
      await _viewVideo(item);
    } else {
      await _openExternal(item);
    }
  }

  Future<void> _viewImage(VaultItem item) async {
    try {
      final encrypted = await File(item.vaultPath).readAsBytes();
      final bytes = await VaultCrypto.decrypt(encrypted);
      if (!mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => _VaultImageViewer(
            fileName: item.fileName,
            bytes: bytes,
            onShare: () => _shareDecrypted(item),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not decrypt file.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _viewVideo(VaultItem item) async {
    String? tempPath;
    try {
      tempPath = await VaultService.decryptToTemp(item);
      if (tempPath == null || !mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => _VaultVideoPlayer(
            fileName: item.fileName,
            filePath: tempPath!,
            onShare: () => _shareDecrypted(item),
            onDispose: () => VaultService.cleanupTempFile(tempPath!),
          ),
        ),
      );
    } catch (e) {
      if (tempPath != null) VaultService.cleanupTempFile(tempPath);
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not decrypt file.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _openExternal(VaultItem item) async {
    String? tempPath;
    try {
      tempPath = await VaultService.decryptToTemp(item);
      if (tempPath == null) {
        if (mounted) {
          AppFeedback.show(
            context,
            message: 'Could not decrypt file.',
            type: FeedbackType.error,
          );
        }
        return;
      }
      final result = await OpenFile.open(tempPath);
      if (result.type != ResultType.done && mounted) {
        await SharePlus.instance.share(
          ShareParams(files: [XFile(tempPath)]),
        );
      }
    } catch (_) {
      if (mounted && tempPath != null) {
        await SharePlus.instance.share(
          ShareParams(files: [XFile(tempPath)]),
        );
      }
    } finally {
      if (tempPath != null) {
        Future.delayed(const Duration(seconds: 30), () {
          VaultService.cleanupTempFile(tempPath!);
        });
      }
    }
  }

  Future<void> _shareDecrypted(VaultItem item) async {
    final tempPath = await VaultService.decryptToTemp(item);
    if (tempPath == null) return;
    await SharePlus.instance.share(
      ShareParams(files: [XFile(tempPath)]),
    );
    Future.delayed(const Duration(seconds: 30), () {
      VaultService.cleanupTempFile(tempPath);
    });
  }

  Future<void> _deleteItem(VaultItem item) async {
    final cs = Theme.of(context).colorScheme;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete from vault?'),
        content: Text(
          'This will permanently delete ${item.fileName}. This cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: cs.error),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      await VaultService.deleteItem(item.id);
      await _loadItems();
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Removed ${item.fileName} from vault.',
          type: FeedbackType.info,
        );
      }
    }
  }

  Future<void> _importFromGallery() async {
    final cs = Theme.of(context).colorScheme;

    final deleteOriginal = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(Icons.copy_rounded, color: cs.primary),
                title: const Text('Copy to vault'),
                subtitle: const Text('Keep the original in your gallery'),
                onTap: () => Navigator.pop(ctx, false),
              ),
              ListTile(
                leading: Icon(Icons.drive_file_move_rounded, color: cs.primary),
                title: const Text('Move to vault'),
                subtitle: const Text('Remove from gallery after importing'),
                onTap: () => Navigator.pop(ctx, true),
              ),
            ],
          ),
        ),
      ),
    );

    if (deleteOriginal == null) return; // dismissed

    final picker = ImagePicker();
    final media = await picker.pickMultipleMedia();
    if (media.isEmpty) return;

    var imported = 0;
    for (final xfile in media) {
      final result = await VaultService.importFile(
        fileName: xfile.name,
        sourcePath: xfile.path,
        deleteOriginal: deleteOriginal,
      );
      if (result != null) imported++;
    }

    await _loadItems();
    if (mounted && imported > 0) {
      AppFeedback.show(
        context,
        message: '$imported file${imported == 1 ? '' : 's'} '
            '${deleteOriginal ? 'moved' : 'copied'} to vault.',
        type: FeedbackType.success,
      );
    }
  }

  Future<void> _changePassword() async {
    final oldController = TextEditingController();
    final newController = TextEditingController();
    final confirmController = TextEditingController();
    String? error;

    final result = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surfaceContainerLow,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => Padding(
          padding: EdgeInsets.fromLTRB(
            20, 8, 20, MediaQuery.viewInsetsOf(ctx).bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Change vault password',
                style: Theme.of(ctx).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 18),
              TextField(
                controller: oldController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Current password',
                  prefixIcon: Icon(Icons.lock_outline),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: newController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'New password',
                  prefixIcon: Icon(Icons.key_rounded),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: confirmController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Confirm new password',
                  prefixIcon: Icon(Icons.check_circle_outline_rounded),
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 9),
                Text(
                  error!,
                  style: TextStyle(
                    color: Theme.of(ctx).colorScheme.error,
                    fontSize: 12,
                  ),
                ),
              ],
              const SizedBox(height: 18),
              FilledButton(
                onPressed: () async {
                  if (newController.text.length < 4) {
                    setDialogState(
                      () => error = 'Use at least 4 characters.',
                    );
                    return;
                  }
                  if (newController.text != confirmController.text) {
                    setDialogState(() => error = 'Passwords do not match.');
                    return;
                  }
                  final ok = await VaultService.changePassword(
                    oldController.text,
                    newController.text,
                  );
                  if (!ok) {
                    setDialogState(
                      () => error = 'Current password is incorrect.',
                    );
                    return;
                  }
                  if (ctx.mounted) Navigator.pop(ctx, true);
                },
                child: const Text('Update password'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ),
      ),
    );

    oldController.dispose();
    newController.dispose();
    confirmController.dispose();

    if (result == true && mounted) {
      AppFeedback.show(
        context,
        message: 'Vault password updated.',
        type: FeedbackType.success,
      );
    }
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
      default:
        return Icons.insert_drive_file_outlined;
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Icon(Icons.shield_rounded, color: cs.primary, size: 22),
            const SizedBox(width: 8),
            Text(
              'Vault',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4),
            ),
          ],
        ),
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        scrolledUnderElevation: 0,
      ),
      body: switch (_state) {
        _VaultState.loading => const Center(child: CircularProgressIndicator()),
        _VaultState.setup => _buildSetup(),
        _VaultState.locked => _buildLocked(),
        _VaultState.unlocked => _buildGallery(),
      },
      floatingActionButton: _state == _VaultState.unlocked
          ? FloatingActionButton(
              onPressed: _importFromGallery,
              tooltip: 'Import from gallery',
              child: const Icon(Icons.add_photo_alternate_outlined),
            )
          : null,
    );
  }

  Widget _buildSetup() {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Icon(
                Icons.shield_rounded,
                color: cs.onPrimaryContainer,
                size: 34,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Set up your vault',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              'Create a password to protect your hidden files. This is separate from your app lock.',
              style: TextStyle(
                color: cs.onSurface.withValues(alpha: 0.6),
                fontSize: 14,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 28),
            TextField(
              controller: _passwordController,
              obscureText: _obscure,
              decoration: InputDecoration(
                labelText: 'Password',
                prefixIcon: const Icon(Icons.key_rounded),
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscure ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _confirmController,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Confirm password',
                prefixIcon: Icon(Icons.check_circle_outline_rounded),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(color: cs.error, fontSize: 12),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _handleSetup,
                child: const Text('Create vault'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLocked() {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(24),
              ),
              child: Icon(
                Icons.lock_rounded,
                color: cs.onPrimaryContainer,
                size: 34,
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'Vault is locked',
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              'Enter your vault password to access hidden files.',
              style: TextStyle(
                color: cs.onSurface.withValues(alpha: 0.6),
                fontSize: 14,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 28),
            TextField(
              controller: _passwordController,
              obscureText: _obscure,
              onSubmitted: (_) => _handleUnlock(),
              decoration: InputDecoration(
                labelText: 'Password',
                prefixIcon: const Icon(Icons.key_rounded),
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscure ? Icons.visibility_off : Icons.visibility,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: TextStyle(color: cs.error, fontSize: 12),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _handleUnlock,
                child: const Text('Unlock'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGallery() {
    final cs = Theme.of(context).colorScheme;

    if (_items.isEmpty) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
        children: [
          const SizedBox(height: 60),
          Icon(
            Icons.shield_outlined,
            size: 56,
            color: cs.onSurface.withValues(alpha: 0.2),
          ),
          const SizedBox(height: 16),
          Text(
            'Your vault is empty',
            style: TextStyle(
              fontSize: 15,
              color: cs.onSurface.withValues(alpha: 0.5),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 6),
          Text(
            'Move files here from your transfer history',
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.4),
            ),
            textAlign: TextAlign.center,
          ),
          _buildVaultSettings(cs),
        ],
      );
    }

    // header + items + settings section footer
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      itemCount: _items.length + 2, // +1 header, +1 footer
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Hidden files',
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.8,
                  ),
                ),
                const SizedBox(height: 5),
                Text(
                  '${_items.length} item${_items.length == 1 ? '' : 's'} in your vault',
                  style: TextStyle(
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
                ),
              ],
            ),
          );
        }

        // Footer: vault settings
        if (index == _items.length + 1) {
          return _buildVaultSettings(cs);
        }

        final item = _items[index - 1];
        final hasFile = File(item.vaultPath).existsSync();
        final isSent = item.direction == 'sent';

        return Dismissible(
          key: Key(item.id.toString()),
          direction: DismissDirection.endToStart,
          background: Card(
            color: cs.error,
            margin: const EdgeInsets.only(bottom: 10),
            child: Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 20),
                child: Icon(Icons.delete, color: cs.onError),
              ),
            ),
          ),
          confirmDismiss: (_) async {
            return await showDialog<bool>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: const Text('Delete from vault?'),
                content: Text(
                  'Permanently delete ${item.fileName}?',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    style: FilledButton.styleFrom(backgroundColor: cs.error),
                    child: const Text('Delete'),
                  ),
                ],
              ),
            ) ?? false;
          },
          onDismissed: (_) async {
            await VaultService.deleteItem(item.id);
            await _loadItems();
          },
          child: Card(
            margin: const EdgeInsets.only(bottom: 10),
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
                  color: cs.primaryContainer.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(
                  _fileIcon(item.fileName),
                  color: cs.primary,
                  size: 23,
                ),
              ),
              title: Text(
                item.fileName,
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
                      Icons.shield_outlined,
                      size: 12,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        '${item.direction == 'imported' ? 'Imported' : isSent ? 'Sent' : 'Received'} · ${formatBytes(item.fileSize)} · ${_formatDate(item.addedToVault)}',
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
              trailing: hasFile
                  ? Icon(Icons.open_in_new_rounded, size: 19, color: cs.primary)
                  : Icon(
                      Icons.error_outline,
                      size: 19,
                      color: cs.onSurface.withValues(alpha: 0.3),
                    ),
              onTap: hasFile ? () => _openFile(item) : null,
              onLongPress: () => _deleteItem(item),
            ),
          ),
        );
      },
    );
  }

  Widget _buildVaultSettings(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 22),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            'Vault settings',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: cs.primary,
              letterSpacing: 0.5,
            ),
          ),
        ),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: Icon(Icons.key_rounded, color: cs.onSurfaceVariant),
                title: const Text(
                  'Change password',
                  style: TextStyle(fontSize: 14),
                ),
                subtitle: Text(
                  'Update your vault password',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurface.withValues(alpha: 0.6),
                  ),
                ),
                onTap: _changePassword,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

// ─── In-app image viewer ───

class _VaultImageViewer extends StatelessWidget {
  final String fileName;
  final Uint8List bytes;
  final VoidCallback onShare;

  const _VaultImageViewer({
    required this.fileName,
    required this.bytes,
    required this.onShare,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          fileName,
          style: const TextStyle(fontSize: 14, color: Colors.white70),
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.share_rounded),
            onPressed: onShare,
            tooltip: 'Share',
          ),
        ],
      ),
      body: InteractiveViewer(
        minScale: 0.5,
        maxScale: 5.0,
        child: Center(
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            errorBuilder: (_, _, _) => Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.broken_image_outlined,
                    size: 48, color: cs.onSurface.withValues(alpha: 0.4)),
                const SizedBox(height: 12),
                Text(
                  'Unable to display image',
                  style: TextStyle(
                    color: cs.onSurface.withValues(alpha: 0.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ─── In-app video player ───

class _VaultVideoPlayer extends StatefulWidget {
  final String fileName;
  final String filePath;
  final VoidCallback onShare;
  final VoidCallback onDispose;

  const _VaultVideoPlayer({
    required this.fileName,
    required this.filePath,
    required this.onShare,
    required this.onDispose,
  });

  @override
  State<_VaultVideoPlayer> createState() => _VaultVideoPlayerState();
}

class _VaultVideoPlayerState extends State<_VaultVideoPlayer> {
  late VideoPlayerController _controller;
  bool _initialized = false;

  @override
  void initState() {
    super.initState();
    _controller = VideoPlayerController.file(File(widget.filePath))
      ..initialize().then((_) {
        if (mounted) setState(() => _initialized = true);
        _controller.play();
      });
  }

  @override
  void dispose() {
    _controller.dispose();
    widget.onDispose();
    super.dispose();
  }

  String _formatDuration(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (d.inHours > 0) {
      return '${d.inHours}:$m:$s';
    }
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(
          widget.fileName,
          style: const TextStyle(fontSize: 14, color: Colors.white70),
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.share_rounded),
            onPressed: widget.onShare,
            tooltip: 'Share',
          ),
        ],
      ),
      body: _initialized
          ? Column(
              children: [
                Expanded(
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: _controller.value.aspectRatio,
                      child: VideoPlayer(_controller),
                    ),
                  ),
                ),
                // Controls
                ValueListenableBuilder<VideoPlayerValue>(
                  valueListenable: _controller,
                  builder: (_, value, _) => Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6,
                            ),
                            activeTrackColor: Colors.white,
                            inactiveTrackColor: Colors.white24,
                            thumbColor: Colors.white,
                          ),
                          child: Slider(
                            value: value.position.inMilliseconds.toDouble(),
                            max: value.duration.inMilliseconds
                                .toDouble()
                                .clamp(1, double.infinity),
                            onChanged: (v) {
                              _controller.seekTo(
                                Duration(milliseconds: v.toInt()),
                              );
                            },
                          ),
                        ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              _formatDuration(value.position),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                            IconButton(
                              icon: Icon(
                                value.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                color: Colors.white,
                                size: 32,
                              ),
                              onPressed: () {
                                value.isPlaying
                                    ? _controller.pause()
                                    : _controller.play();
                              },
                            ),
                            Text(
                              _formatDuration(value.duration),
                              style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            )
          : const Center(child: CircularProgressIndicator(color: Colors.white)),
    );
  }
}
