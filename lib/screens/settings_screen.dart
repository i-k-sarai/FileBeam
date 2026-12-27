import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import '../services/auth_service.dart';
import '../services/app_update_service.dart';
import '../services/app_feedback.dart';
import '../services/feature_flags.dart';
import '../services/history_service.dart';
import '../services/recycle_bin_service.dart';
import '../services/media_preferences.dart';
import '../services/user_service.dart';
import 'auth_screen.dart';
import 'storage_screen.dart';
import 'vault_screen.dart';

class SettingsScreen extends StatefulWidget {
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;

  const SettingsScreen({
    super.key,
    required this.themeMode,
    required this.onThemeModeChanged,
  });

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  bool _passwordSet = false;
  bool _biometricAvailable = false;
  bool _biometricEnabled = false;
  String _biometricLabel = 'Biometric unlock';
  bool _notificationsEnabled = false;
  bool _exportReceivedMedia = false;
  bool _checkingForUpdate = false;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final passwordSet = await AuthService.isPasswordSet();
    final bioAvailable = await AuthService.isBiometricAvailable();
    final bioEnabled = await AuthService.isBiometricEnabled();
    final bioLabel = await AuthService.getBiometricLabel();

    var notifEnabled = false;
    final exportReceivedMedia = await MediaPreferences.exportReceivedMedia;
    try {
      final settings = await FirebaseMessaging.instance
          .getNotificationSettings();
      notifEnabled =
          settings.authorizationStatus == AuthorizationStatus.authorized ||
          settings.authorizationStatus == AuthorizationStatus.provisional;
    } catch (_) {}

    // Refresh remote config to pick up latest feature flags.
    await FeatureFlags.refresh();

    if (!mounted) return;
    setState(() {
      _passwordSet = passwordSet;
      _biometricAvailable = bioAvailable;
      _biometricEnabled = bioEnabled;
      _biometricLabel = bioLabel;
      _notificationsEnabled = notifEnabled;
      _exportReceivedMedia = exportReceivedMedia;
    });
  }

  Future<void> _handleNotificationToggle() async {
    if (_notificationsEnabled) {
      // Already enabled — open system settings so user can disable manually
      await openAppSettings();
      // Re-check status when user comes back
      Future.delayed(const Duration(seconds: 1), _loadSettings);
    } else {
      // Try requesting permission first
      final settings = await FirebaseMessaging.instance.requestPermission();
      if (settings.authorizationStatus == AuthorizationStatus.authorized ||
          settings.authorizationStatus == AuthorizationStatus.provisional) {
        setState(() => _notificationsEnabled = true);
        if (mounted) {
          AppFeedback.show(
            context,
            message: 'Notifications enabled.',
            type: FeedbackType.success,
          );
        }
      } else {
        // Permission denied — send to system settings
        await openAppSettings();
        Future.delayed(const Duration(seconds: 1), _loadSettings);
      }
    }
  }

  Future<void> _checkForUpdate() async {
    if (_checkingForUpdate) return;
    setState(() => _checkingForUpdate = true);
    try {
      final release = await AppUpdateService.check();
      if (!mounted) return;
      if (release == null && !Platform.isIOS) {
        AppFeedback.show(
          context,
          message: 'FileBeam is up to date.',
          type: FeedbackType.success,
        );
        return;
      }
      if (release != null &&
          ((Platform.isAndroid && release.apkUrl == null) ||
              (Platform.isIOS && !release.hasIos))) {
        AppFeedback.show(
          context,
          message: 'The latest release has no update for this device.',
          type: FeedbackType.error,
        );
        return;
      }
      final result = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(
            release == null ? 'FileBeam is up to date' : 'Update available',
          ),
          content: Text(
            release == null
                ? 'Add the FileBeam source to AltStore Classic to receive future updates.'
                : 'Version ${release.version} (build ${release.build}) is available. '
                      '${Platform.isIOS ? 'Continue in AltStore Classic to install it.' : 'Download and install the update on this device.'}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Close'),
            ),
            if (Platform.isIOS && (release == null || release.hasIos))
              TextButton(
                onPressed: () => Navigator.pop(ctx, 'source'),
                child: const Text('Add AltStore source'),
              ),
            if (Platform.isIOS && release != null && release.hasIos)
              FilledButton(
                onPressed: () => Navigator.pop(ctx, 'altstore'),
                child: const Text('Open AltStore'),
              ),
            if (Platform.isAndroid && release?.apkUrl != null)
              FilledButton(
                onPressed: () => Navigator.pop(ctx, 'android'),
                child: const Text('Download update'),
              ),
          ],
        ),
      );
      if (!mounted || result == null) return;
      if (result == 'source' || result == 'altstore') {
        await AppUpdateService.openAltStore(addSource: result == 'source');
      } else if (result == 'android' && release != null) {
        await _downloadUpdate(release);
      }
    } catch (error) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: error.toString().replaceFirst('Exception: ', ''),
          type: FeedbackType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _checkingForUpdate = false);
    }
  }

  Future<void> _downloadUpdate(FileBeamRelease release) async {
    final progress = ValueNotifier<double>(0);
    final dialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Preparing update'),
          content: ValueListenableBuilder<double>(
            valueListenable: progress,
            builder: (_, value, _) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(value: value > 0 ? value : null),
                const SizedBox(height: 12),
                Text('${(value * 100).round()}%'),
              ],
            ),
          ),
        ),
      ),
    );
    try {
      await AppUpdateService.installAndroid(
        release,
        (value) => progress.value = value,
      );
    } finally {
      if (mounted) Navigator.of(context, rootNavigator: true).pop();
      await dialog;
      progress.dispose();
    }
  }

  Future<void> _showSetPasswordDialog() async {
    final controller = TextEditingController();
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
              Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  width: 52,
                  height: 52,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(
                    Icons.lock_outline_rounded,
                    color: Theme.of(ctx).colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Protect your FileBeam app',
                style: Theme.of(ctx).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                'Choose a password to keep your app private on this device.',
                style: TextStyle(
                  color: Theme.of(ctx).colorScheme.onSurface
                      .withValues(alpha: 0.6),
                ),
              ),
              const SizedBox(height: 18),
              TextField(
                controller: controller,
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
                  labelText: 'Confirm password',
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
                onPressed: () {
                  final password = controller.text;
                  if (password.length < 4) {
                    setDialogState(() => error = 'Use at least 4 characters.');
                    return;
                  }
                  if (password != confirmController.text) {
                    setDialogState(() => error = 'Passwords do not match.');
                    return;
                  }
                  Navigator.pop(ctx, true);
                },
                child: const Text('Set password'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Not now'),
              ),
            ],
          ),
        ),
      ),
    );

    if (result == true) {
      await AuthService.setPassword(controller.text);
      await _loadSettings();
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Your app password is set.',
          type: FeedbackType.success,
        );
      }
    }
    controller.dispose();
    confirmController.dispose();
  }

  Future<void> _showChangePasswordDialog() async {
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
              Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  width: 52,
                  height: 52,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(
                    Icons.key_rounded,
                    color: Theme.of(ctx).colorScheme.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Change your password',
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
                  final ok = await AuthService.changePassword(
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

    if (result == true && mounted) {
      AppFeedback.show(
        context,
        message: 'Password updated.',
        type: FeedbackType.success,
      );
    }
  }

  Future<void> _removePassword() async {
    final controller = TextEditingController();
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
              Align(
                alignment: Alignment.centerLeft,
                child: Container(
                  width: 52,
                  height: 52,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Icon(
                    Icons.lock_open_rounded,
                    color: Theme.of(ctx).colorScheme.onErrorContainer,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                'Remove password',
                style: Theme.of(ctx).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Text(
                'Enter your current password to disable the lock.',
                style: TextStyle(
                  color: Theme.of(ctx).colorScheme.onSurface
                      .withValues(alpha: 0.6),
                ),
              ),
              const SizedBox(height: 18),
              TextField(
                controller: controller,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Current password',
                  prefixIcon: Icon(Icons.lock_outline),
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
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                ),
                onPressed: () async {
                  final ok = await AuthService.verifyPassword(controller.text);
                  if (!ok) {
                    setDialogState(() => error = 'Incorrect password.');
                    return;
                  }
                  if (ctx.mounted) Navigator.pop(ctx, true);
                },
                child: const Text('Remove password'),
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

    if (result == true) {
      await AuthService.removePassword();
      await _loadSettings();
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Password removed.',
          type: FeedbackType.info,
        );
      }
    }
  }

  Future<void> _toggleBiometric(bool value) async {
    if (value) {
      final success = await AuthService.authenticateWithBiometrics();
      if (!success) {
        if (mounted) {
          AppFeedback.show(
            context,
            message: 'Biometric verification failed.',
            type: FeedbackType.error,
          );
        }
        return;
      }
    }
    await AuthService.setBiometricEnabled(value);
    setState(() => _biometricEnabled = value);
  }

  Future<void> _clearHistory() async {
    final cs = Theme.of(context).colorScheme;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear History'),
        content: const Text(
          'This will move transfer history and its saved files to Recently Deleted for 30 days. Vault items will remain untouched.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: FilledButton.styleFrom(backgroundColor: cs.error),
            child: const Text('Move all'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      final history = await HistoryService.getHistory();
      await RecycleBinService.moveMany(
        RecycleBinScope.history,
        history.map((r) => r.id),
      );
      if (mounted) {
        AppFeedback.show(
          context,
          message:
              'Transfer history moved to Recently Deleted. Vault unchanged.',
          type: FeedbackType.success,
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
      children: [
        Text(
          'Make it yours',
          style: Theme.of(context).textTheme.headlineMedium
              ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.8),
        ),
        const SizedBox(height: 20),
        _sectionHeader('App', cs),
        Card(
          child: Column(
            children: [
              _tile(
                cs: cs,
                icon: _checkingForUpdate
                    ? Icons.sync_rounded
                    : Icons.system_update_alt_rounded,
                title: _checkingForUpdate
                    ? 'Checking for updates…'
                    : 'Check for updates',
                subtitle: 'Check the latest FileBeam release on GitHub',
                onTap: _checkForUpdate,
              ),
              _tile(
                cs: cs,
                icon: Icons.storage_rounded,
                title: 'Storage',
                subtitle: 'Review your largest files outside the vault',
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const StorageScreen()),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 22),
        _sectionHeader('Appearance', cs),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      widget.themeMode == ThemeMode.light
                          ? Icons.light_mode_rounded
                          : Icons.dark_mode_rounded,
                      color: cs.primary,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'App theme',
                            style: TextStyle(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            widget.themeMode == ThemeMode.system
                                ? 'Following your device'
                                : widget.themeMode == ThemeMode.dark
                                ? 'Dark appearance'
                                : 'Light appearance',
                            style: TextStyle(
                              color: cs.onSurface.withValues(alpha: 0.6),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                SegmentedButton<ThemeMode>(
                  segments: const [
                    ButtonSegment(
                      value: ThemeMode.light,
                      icon: Icon(Icons.light_mode_outlined),
                      label: Text('Light'),
                    ),
                    ButtonSegment(
                      value: ThemeMode.dark,
                      icon: Icon(Icons.dark_mode_outlined),
                      label: Text('Dark'),
                    ),
                    ButtonSegment(
                      value: ThemeMode.system,
                      icon: Icon(Icons.settings_suggest_outlined),
                      label: Text('System'),
                    ),
                  ],
                  selected: {widget.themeMode},
                  onSelectionChanged: (selection) =>
                      widget.onThemeModeChanged(selection.first),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 22),
        _sectionHeader('Notifications', cs),
        Card(
          child: _tile(
            cs: cs,
            icon: _notificationsEnabled
                ? Icons.notifications_active_outlined
                : Icons.notifications_off_outlined,
            title: _notificationsEnabled
                ? 'Notifications enabled'
                : 'Enable notifications',
            subtitle: _notificationsEnabled
                ? 'Receiving transfer and friend request alerts'
                : 'Get notified about transfers and friend requests',
            onTap: _handleNotificationToggle,
          ),
        ),
        const SizedBox(height: 22),
        _sectionHeader('Security', cs),
        Card(
          child: Column(
            children: [
              _tile(
                cs: cs,
                icon: Icons.lock_outline,
                title: _passwordSet ? 'Change password' : 'Set up password',
                subtitle: _passwordSet
                    ? 'App is password-protected'
                    : 'Protect app with a password',
                onTap: _passwordSet
                    ? _showChangePasswordDialog
                    : _showSetPasswordDialog,
              ),
              if (_passwordSet)
                _tile(
                  cs: cs,
                  icon: Icons.lock_open,
                  title: 'Remove password',
                  subtitle: 'Disable password lock',
                  onTap: _removePassword,
                ),
              if (_passwordSet && _biometricAvailable)
                SwitchListTile(
                  secondary: Icon(Icons.fingerprint, color: cs.primary),
                  title: Text(_biometricLabel),
                  subtitle: Text(
                    _biometricEnabled ? 'Enabled' : 'Use biometrics to unlock',
                    style: TextStyle(
                      color: cs.onSurface.withValues(alpha: 0.6),
                      fontSize: 12,
                    ),
                  ),
                  value: _biometricEnabled,
                  onChanged: _toggleBiometric,
                ),
            ],
          ),
        ),
        if (FeatureFlags.isVaultEnabled) ...[
          const SizedBox(height: 22),
          _sectionHeader('Vault', cs),
          Card(
            child: _tile(
              cs: cs,
              icon: Icons.shield_rounded,
              title: 'Vault',
              subtitle: 'Access your hidden files',
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const VaultScreen()),
              ),
            ),
          ),
        ],
        const SizedBox(height: 22),
        _sectionHeader('Account', cs),
        Card(
          child: _tile(
            cs: cs,
            icon: UserService.isLoggedIn ? Icons.logout : Icons.login,
            title: UserService.isLoggedIn ? 'Log out' : 'Log in / Sign up',
            subtitle: UserService.isLoggedIn
                ? 'Signed in as ${UserService.currentUser?.email ?? "phone user"}'
                : 'Create an account to add friends and send files',
            onTap: () async {
              if (UserService.isLoggedIn) {
                await UserService.logout();
                if (mounted) setState(() {});
                return;
              }
              final result = await Navigator.push<bool>(
                context,
                MaterialPageRoute(builder: (_) => const AuthScreen()),
              );
              if (result == true && mounted) setState(() {});
            },
            iconColor: UserService.isLoggedIn ? cs.error : null,
          ),
        ),
        const SizedBox(height: 22),
        _sectionHeader('Data', cs),
        Card(
          child: Column(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.save_alt_rounded),
                title: const Text('Export received files'),
                subtitle: const Text(
                  'Offer a device export after each receive. Files are also kept in FileBeam.',
                ),
                value: _exportReceivedMedia,
                onChanged: (value) async {
                  await MediaPreferences.setExportReceivedMedia(value);
                  if (mounted) setState(() => _exportReceivedMedia = value);
                },
              ),
              const Divider(height: 1),
              _tile(
                cs: cs,
                icon: Icons.delete_outline,
                title: 'Clear transfer history',
                subtitle: 'Move history files to Recently Deleted',
                onTap: _clearHistory,
                iconColor: cs.error,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sectionHeader(String text, ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: cs.primary,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  Widget _tile({
    required ColorScheme cs,
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? iconColor,
  }) {
    return ListTile(
      leading: Icon(icon, color: iconColor ?? cs.onSurfaceVariant),
      title: Text(title, style: const TextStyle(fontSize: 14)),
      subtitle: Text(
        subtitle,
        style: TextStyle(
          fontSize: 12,
          color: cs.onSurface.withValues(alpha: 0.6),
        ),
      ),
      onTap: onTap,
    );
  }
}
