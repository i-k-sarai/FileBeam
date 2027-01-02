import 'dart:async';
import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../services/app_feedback.dart';
import '../services/recycle_bin_service.dart';
import '../services/recycle_bin_maintenance.dart';
import '../services/vault_crypto.dart';
import '../services/vault_database.dart';
import '../services/vault_service.dart';
import '../transfer.dart';
import '../widgets/media_viewer.dart';
import '../widgets/image_gallery_screen.dart';
import '../widgets/file_thumbnail.dart';
import '../widgets/recycle_bin_screen.dart';
import '../widgets/apple_back_button.dart';
import '../widgets/filebeam_design.dart';
import 'storage_screen.dart';

class VaultScreen extends StatefulWidget {
  const VaultScreen({super.key});

  @override
  State<VaultScreen> createState() => _VaultScreenState();
}

enum _VaultState { loading, unavailable, setup, locked, unlocked }

class _VaultScreenState extends State<VaultScreen> with WidgetsBindingObserver {
  _VaultState _state = _VaultState.loading;
  List<VaultItem> _items = [];
  final Set<int> _selectedIds = <int>{};
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  String? _error;
  bool _obscure = true;
  final _vaultRoutes = <Route<void>>[];
  int _session = 0;
  bool _backgrounded = false;

  bool get _selectionMode => _selectedIds.isNotEmpty;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkState();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _passwordController.dispose();
    _confirmController.dispose();
    FileThumbnail.clearVaultCache();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _backgrounded = false;
      return;
    }
    if (_backgrounded ||
        (state != AppLifecycleState.hidden &&
            state != AppLifecycleState.paused &&
            state != AppLifecycleState.detached)) {
      return;
    }

    _backgrounded = true;
    _session++;
    if (_state != _VaultState.unlocked) return;
    setState(() {
      _state = _VaultState.locked;
      _items = [];
      _selectedIds.clear();
      _error = null;
    });
    FileThumbnail.clearVaultCache();
    for (final route in _vaultRoutes.reversed.toList()) {
      if (route.isActive) route.navigator?.removeRoute(route);
    }
    unawaited(VaultService.cleanupPreviewsOnLock().catchError((Object _) {}));
  }

  Future<void> _pushVaultRoute(Route<void> route) async {
    if (_state != _VaultState.unlocked || _backgrounded) return;
    _vaultRoutes.add(route);
    try {
      await Navigator.of(context).push<void>(route);
    } finally {
      _vaultRoutes.remove(route);
    }
  }

  Future<void> _checkState() async {
    try {
      final hasPassword = await VaultService.isPasswordSet();
      if (!mounted) return;
      setState(() {
        _state = hasPassword ? _VaultState.locked : _VaultState.setup;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _state = _VaultState.unavailable);
    }
  }

  Future<void> _handleSetup() async {
    final session = _session;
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
    if (!mounted) return;
    if (session != _session || _backgrounded) {
      _passwordController.clear();
      _confirmController.clear();
      await _checkState();
      return;
    }
    _passwordController.clear();
    _confirmController.clear();
    await _loadItems(unlockSession: session);
  }

  Future<void> _handleUnlock() async {
    final session = _session;
    final ok = await VaultService.verifyPassword(_passwordController.text);
    if (!mounted || session != _session || _backgrounded) return;
    if (!ok) {
      setState(() => _error = 'Incorrect password.');
      return;
    }
    _passwordController.clear();
    await _loadItems(unlockSession: session);
  }

  Future<void> _loadItems({int? unlockSession}) async {
    final session = unlockSession ?? _session;
    await _purgeExpired();
    final items = await VaultService.getItems();
    final deleted = await RecycleBinService.entries(RecycleBinScope.vault);
    if (!mounted ||
        _backgrounded ||
        _session != session ||
        (unlockSession == null && _state != _VaultState.unlocked)) {
      return;
    }
    setState(() {
      _items = items
          .where((item) => !deleted.containsKey(item.id.toString()))
          .toList();
      _selectedIds.removeWhere((id) => !_items.any((item) => item.id == id));
      _state = _VaultState.unlocked;
      _error = null;
    });
  }

  static const _videoExts = {'mp4', 'mov', 'avi', 'mkv', 'webm', '3gp'};

  String _ext(String name) =>
      name.contains('.') ? name.split('.').last.toLowerCase() : '';

  bool _isImage(String name) => MediaViewerScreen.isImage(name);
  bool _isVideo(String name) => _videoExts.contains(_ext(name));

  Future<void> _openFile(VaultItem item, {List<VaultItem>? gallery}) async {
    if (!mounted || _state != _VaultState.unlocked) return;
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
      await _viewImage(item, gallery ?? _items);
    } else if (_isVideo(item.fileName)) {
      await _viewVideo(item);
    } else {
      await _shareDecrypted(item, unsupportedPreview: true);
    }
  }

  Future<void> _viewImage(VaultItem item, List<VaultItem> gallery) async {
    final images = gallery.where((entry) => _isImage(entry.fileName)).toList();
    var index = images.indexWhere((entry) => entry.id == item.id);
    if (index < 0) {
      images.add(item);
      index = images.length - 1;
    }

    await _pushVaultRoute(
      MaterialPageRoute<void>(
        builder: (_) => ImageGalleryScreen(
          initialIndex: index,
          images: [
            for (final entry in images)
              GalleryImage(
                name: entry.fileName,
                loadBytes: () async => VaultCrypto.decrypt(
                  await File(entry.vaultPath).readAsBytes(),
                ),
                onShare: () => _shareDecrypted(entry),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _viewVideo(VaultItem item) async {
    String? path;
    try {
      path = await VaultService.decryptToTemp(item);
      if (path == null || !mounted) return;
      final playbackPath = path;
      await _pushVaultRoute(
        MaterialPageRoute<void>(
          builder: (_) => _VaultVideoPlayer(
            fileName: item.fileName,
            filePath: playbackPath,
            onShare: () => _shareDecrypted(item),
          ),
        ),
      );
    } catch (_) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not open this Vault video.',
          type: FeedbackType.error,
        );
      }
    } finally {
      if (path != null) await VaultService.cleanupTempFile(path);
    }
  }

  Future<void> _shareDecrypted(
    VaultItem item, {
    bool unsupportedPreview = false,
  }) async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Share a decrypted copy?'),
        content: Text(
          unsupportedPreview
              ? 'FileBeam cannot preview this file. Sharing gives the receiving app a readable copy outside the Vault.'
              : 'The receiving app will get a readable copy outside the Vault.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Share copy'),
          ),
        ],
      ),
    );
    if (approved != true || !mounted || _state != _VaultState.unlocked) return;
    String? path;
    var shared = false;
    try {
      path = await VaultService.decryptToTemp(item, forSharing: true);
      if (path == null || !mounted) return;
      final result = await SharePlus.instance.share(
        ShareParams(files: [XFile(path)]),
      );
      shared = result.status != ShareResultStatus.dismissed;
    } catch (_) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not share this Vault file.',
          type: FeedbackType.error,
        );
      }
    } finally {
      if (path != null) {
        final exportPath = path;
        unawaited(
          Future<void>.delayed(
            shared ? const Duration(seconds: 30) : Duration.zero,
            () async {
              try {
                await VaultService.cleanupTempFile(exportPath);
              } on FileSystemException {
                // Startup retries if the share target still holds a file open.
              }
            },
          ),
        );
      }
    }
  }

  Future<void> _deletePermanently(String id) async {
    final itemId = int.parse(id);
    final items = await VaultService.getItems();
    if (items.any((item) => item.id == itemId)) {
      await VaultService.deleteItem(itemId);
    }
    await RecycleBinService.remove(RecycleBinScope.vault, id);
  }

  void _startSelection(int id) {
    setState(() => _selectedIds.add(id));
  }

  void _toggleSelection(int id) {
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _selectAll() {
    setState(() {
      if (_selectedIds.length == _items.length) {
        _selectedIds.clear();
      } else {
        _selectedIds
          ..clear()
          ..addAll(_items.map((item) => item.id));
      }
    });
  }

  void _cancelSelection() => setState(_selectedIds.clear);

  Future<void> _deleteSelected() async {
    final ids = _selectedIds.map((id) => id.toString()).toList();
    await RecycleBinService.moveMany(RecycleBinScope.vault, ids);
    _selectedIds.clear();
    await _loadItems();
    if (mounted) {
      AppFeedback.show(
        context,
        message:
            '${ids.length} file${ids.length == 1 ? '' : 's'} moved to Recently Deleted.',
        type: FeedbackType.info,
      );
    }
  }

  Future<void> _purgeExpired() => RecycleBinMaintenance.purgeVault();

  Future<List<RecycledFile>> _loadBin() async {
    await _purgeExpired();
    final deleted = await RecycleBinService.entries(RecycleBinScope.vault);
    final items = await VaultService.getItems();
    final files = [
      for (final item in items)
        if (deleted[item.id.toString()] != null)
          RecycledFile(
            id: item.id.toString(),
            name: item.fileName,
            path: item.vaultPath,
            deletedAt: deleted[item.id.toString()]!,
            vault: true,
          ),
    ];
    files.sort((a, b) => b.deletedAt.compareTo(a.deletedAt));
    return files;
  }

  Future<void> _openBin() async {
    await _pushVaultRoute(
      MaterialPageRoute<void>(
        builder: (_) => RecycleBinScreen(
          load: _loadBin,
          restore: (id) => RecycleBinService.remove(RecycleBinScope.vault, id),
          deletePermanently: _deletePermanently,
        ),
      ),
    );
    if (mounted) await _loadItems();
  }

  Future<void> _importFromGallery() async {
    final picker = ImagePicker();
    final media = await picker.pickMultipleMedia();
    if (media.isEmpty) return;

    var imported = 0;
    for (final xfile in media) {
      final result = await VaultService.importFile(
        fileName: xfile.name,
        sourcePath: xfile.path,
      );
      if (result != null) imported++;
    }

    await _loadItems();
    if (mounted && imported > 0) {
      AppFeedback.show(
        context,
        message:
            '$imported file${imported == 1 ? '' : 's'} '
            'copied to vault.',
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
            20,
            8,
            20,
            MediaQuery.viewInsetsOf(ctx).bottom + 20,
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
                    setDialogState(() => error = 'Use at least 4 characters.');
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
        leading: _selectionMode
            ? IconButton(
                tooltip: 'Cancel selection',
                onPressed: _cancelSelection,
                icon: const Icon(Icons.close_rounded),
              )
            : fileBeamBackButton(context),
        title: Text(
          _selectionMode ? '${_selectedIds.length} selected' : 'Vault',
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
                  onPressed: _deleteSelected,
                  icon: Icon(Icons.delete_outline, color: cs.error),
                ),
              ]
            : null,
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        scrolledUnderElevation: 0,
      ),
      body: switch (_state) {
        _VaultState.loading => const Center(child: CircularProgressIndicator()),
        _VaultState.unavailable => Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Vault storage is unavailable'),
              TextButton(
                onPressed: _checkState,
                child: const Text('Try again'),
              ),
            ],
          ),
        ),
        _VaultState.setup => _buildSetup(),
        _VaultState.locked => _buildLocked(),
        _VaultState.unlocked => _buildGallery(),
      },
      bottomNavigationBar: _state == _VaultState.unlocked && !_selectionMode
          ? SafeArea(
              minimum: const EdgeInsets.fromLTRB(20, 8, 20, 16),
              child: FilledButton.icon(
                onPressed: _importFromGallery,
                icon: const Icon(Icons.add_rounded),
                label: const Text('Import files'),
              ),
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
              style: TextStyle(color: cs.onSurfaceVariant, fontSize: 14),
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
              Text(_error!, style: TextStyle(color: cs.error, fontSize: 12)),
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

  Widget _buildLocked() => FileBeamFlow(
    content: [
      const FileBeamSummary(
        title: 'Unlock your vault',
        detail: 'Enter your vault password to view private files.',
        child: Align(
          alignment: Alignment.centerLeft,
          child: Icon(Icons.shield_rounded),
        ),
      ),
      const SizedBox(height: 20),
      TextField(
        controller: _passwordController,
        obscureText: _obscure,
        onSubmitted: (_) => _handleUnlock(),
        decoration: InputDecoration(
          labelText: 'Vault password',
          prefixIcon: const Icon(Icons.lock_outline),
          errorText: _error,
          suffixIcon: IconButton(
            icon: Icon(_obscure ? Icons.visibility_off : Icons.visibility),
            tooltip: _obscure ? 'Show password' : 'Hide password',
            onPressed: () => setState(() => _obscure = !_obscure),
          ),
        ),
      ),
    ],
    actions: [
      FilledButton(onPressed: _handleUnlock, child: const Text('Unlock vault')),
    ],
  );

  Future<void> _openVaultStorage() async {
    await _pushVaultRoute(
      MaterialPageRoute<void>(
        builder: (_) => StorageScreen.vault(
          openVaultBin: _openBin,
          openVaultFile: (item, gallery) => _openFile(item, gallery: gallery),
        ),
      ),
    );
    if (mounted) await _loadItems();
  }

  Widget _vaultStorageTile() => Card(
    child: ListTile(
      leading: const Icon(Icons.storage_rounded),
      title: const Text('Vault storage'),
      subtitle: const Text('Sort by size'),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: _openVaultStorage,
    ),
  );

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
            'Copy files here from your transfer history',
            style: TextStyle(
              fontSize: 12,
              color: cs.onSurface.withValues(alpha: 0.4),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          _vaultStorageTile(),
          RecycleBinTile(onTap: _openBin),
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
                FileBeamSummary(
                  title: 'Private files',
                  detail:
                      '${_items.length} file${_items.length == 1 ? '' : 's'} · ${formatBytes(_items.fold<int>(0, (sum, item) => sum + item.fileSize))}',
                ),
              ],
            ),
          );
        }

        // Footer: vault settings
        if (index == _items.length + 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _vaultStorageTile(),
              RecycleBinTile(onTap: _openBin),
              _buildVaultSettings(cs),
            ],
          );
        }

        final item = _items[index - 1];
        final hasFile = File(item.vaultPath).existsSync();
        final isSent = item.direction == 'sent';

        return Card(
          margin: const EdgeInsets.only(bottom: 10),
          clipBehavior: Clip.antiAlias,
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 15,
              vertical: 7,
            ),
            leading: _selectionMode
                ? Checkbox(
                    value: _selectedIds.contains(item.id),
                    onChanged: (_) => _toggleSelection(item.id),
                  )
                : FileThumbnail(
                    fileName: item.fileName,
                    path: hasFile ? item.vaultPath : null,
                    vault: true,
                    fallback: _fileIcon(item.fileName),
                    color: cs.primary,
                  ),
            title: Text(
              item.fileName,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: [
                  Icon(Icons.shield_outlined, size: 12, color: cs.primary),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      '${item.direction == 'imported'
                          ? 'Imported'
                          : isSent
                          ? 'Sent'
                          : 'Received'} · ${formatBytes(item.fileSize)} · ${_formatDate(item.addedToVault)}',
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
            onTap: _selectionMode
                ? () => _toggleSelection(item.id)
                : hasFile
                ? () => _openFile(item)
                : null,
            onLongPress: () => _selectionMode
                ? _toggleSelection(item.id)
                : _startSelection(item.id),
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
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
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

// ─── In-app video player ───

class _VaultVideoPlayer extends StatefulWidget {
  final String fileName;
  final String filePath;
  final VoidCallback onShare;

  const _VaultVideoPlayer({
    required this.fileName,
    required this.filePath,
    required this.onShare,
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
        if (!mounted) return;
        setState(() => _initialized = true);
        _controller.play();
      });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: MediaViewerAppBar(
        title: widget.fileName,
        onShare: widget.onShare,
      ),
      body: _initialized
          ? FileBeamVideoStage(
              controller: _controller,
              controls: FileBeamVideoControls(controller: _controller),
            )
          : const Center(child: CircularProgressIndicator(color: Colors.white)),
    );
  }
}
