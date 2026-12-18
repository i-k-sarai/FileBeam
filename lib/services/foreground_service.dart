import 'package:flutter_foreground_task/flutter_foreground_task.dart';

class TransferForegroundService {
  static bool _initialized = false;

  static Future<void> start({required String title, required String body}) async {
    if (_initialized) {
      await FlutterForegroundTask.updateService(
        notificationTitle: title,
        notificationText: body,
      );
      return;
    }

    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'p2p_transfer',
        channelName: 'File Transfer',
        channelDescription: 'Keeps file transfer running in background',
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
        showWhen: false,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: false,
        autoRunOnMyPackageReplaced: false,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );

    await FlutterForegroundTask.startService(
      notificationTitle: title,
      notificationText: body,
    );
    _initialized = true;
  }

  static Future<void> update({required String body}) async {
    if (!_initialized) return;
    await FlutterForegroundTask.updateService(
      notificationTitle: 'P2P File Transfer',
      notificationText: body,
    );
  }

  static Future<void> stop() async {
    if (!_initialized) return;
    await FlutterForegroundTask.stopService();
    _initialized = false;
  }
}
