import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_service.dart';
import 'screens/friends_screen.dart';
import 'screens/home_screen.dart';
import 'screens/lock_screen.dart';
import 'screens/receiver_screen.dart';
import 'services/auth_service.dart';
import 'services/recycle_bin_maintenance.dart';
import 'services/feature_flags.dart';
import 'services/local_notification_service.dart';
import 'services/user_service.dart';
import 'services/vault_database.dart';

@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // Background message handling (app in background/terminated)
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FirebaseService.initialize();
  await FeatureFlags.initialize();
  await VaultDatabase.initialize();
  // Expiration is processed when the app starts and when a bin is opened.
  for (final purge in [
    RecycleBinMaintenance.purgeHistory,
    RecycleBinMaintenance.purgeVault,
  ]) {
    try {
      await purge();
    } catch (_) {
      // Retry on the next bin access if storage is temporarily unavailable.
    }
  }

  // Set up FCM + local notifications
  FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  await FirebaseMessaging.instance.requestPermission();
  await LocalNotificationService.initialize();
  await UserService.refreshFcmToken();

  final needsLock = await AuthService.isPasswordSet();
  final preferences = await SharedPreferences.getInstance();
  final savedTheme = preferences.getString('theme_mode');
  final themeMode = switch (savedTheme) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.dark,
  };
  runApp(FileBeamApp(needsLock: needsLock, initialThemeMode: themeMode));
}

class FileBeamApp extends StatefulWidget {
  final bool needsLock;
  final ThemeMode initialThemeMode;

  const FileBeamApp({
    super.key,
    required this.needsLock,
    this.initialThemeMode = ThemeMode.dark,
  });

  @override
  State<FileBeamApp> createState() => _FileBeamAppState();
}

class _FileBeamAppState extends State<FileBeamApp> {
  late bool _locked;
  final _navKey = GlobalKey<NavigatorState>();
  final _homeKey = GlobalKey<HomeScreenState>();
  late ThemeMode _themeMode = widget.initialThemeMode;
  late final AppLinks _appLinks;
  StreamSubscription? _linkSub;

  @override
  void initState() {
    super.initState();
    _locked = widget.needsLock;
    _setupFcmHandlers();
    _setupAppLinks();
  }

  @override
  void dispose() {
    _linkSub?.cancel();
    super.dispose();
  }

  void _setupAppLinks() {
    _appLinks = AppLinks();

    // Handle link that launched the app (cold start)
    _appLinks.getInitialLink().then((uri) {
      if (uri != null) _handleDeepLink(uri);
    });

    // Handle links while the app is already open
    _linkSub = _appLinks.uriLinkStream.listen((uri) {
      _handleDeepLink(uri);
    });
  }

  void _handleDeepLink(Uri uri) {
    // Parse /s/{sid}#{secret} from either
    //   https://p2p-file-transfer-ipy4.vercel.app/s/{sid}#{secret}
    //   filebeam://transfer/s/{sid}#{secret}
    final segments = uri.pathSegments;
    if (segments.length >= 2 && segments[segments.length - 2] == 's') {
      final sid = segments.last;
      final secret = uri.fragment;
      if (sid.isNotEmpty && secret.isNotEmpty) {
        _navKey.currentState?.popUntil((route) => route.isFirst);
        _navKey.currentState?.push(
          MaterialPageRoute(
            builder: (_) => ReceiverScreen(sid: sid, secret: secret),
          ),
        );
        return;
      }
    }
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    setState(() => _themeMode = mode);
    final preferences = await SharedPreferences.getInstance();
    await preferences.setString('theme_mode', switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      _ => 'system',
    });
  }

  void _setupFcmHandlers() {
    // Handle notification taps when app is in background (not terminated)
    FirebaseMessaging.onMessageOpenedApp.listen(_handlePushTap);

    // Handle notification that launched the app from terminated state
    FirebaseMessaging.instance.getInitialMessage().then((msg) {
      if (msg != null) _handlePushTap(msg);
    });

    // Foreground FCM: show a local system notification (not an in-app popup)
    FirebaseMessaging.onMessage.listen((message) {
      LocalNotificationService.showFromFcmMessage(message);
    });

    // Handle taps on local notifications (foreground notifications)
    LocalNotificationService.onNotificationTap = (payload) {
      if (payload == null) return;
      final data = LocalNotificationService.parsePayload(payload);
      _handleDataTap(data);
    };
  }

  void _handlePushTap(RemoteMessage message) {
    _handleDataTap(message.data);
  }

  void _handleDataTap(Map<String, dynamic> data) {
    final type = data['type'];
    if (type == 'transfer_request') {
      final sid = data['sid'] as String?;
      final secret = data['secret'] as String?;
      if (sid != null &&
          secret != null &&
          sid.isNotEmpty &&
          secret.isNotEmpty) {
        // Navigate directly to the receive screen
        _navKey.currentState?.popUntil((route) => route.isFirst);
        _navKey.currentState?.push(
          MaterialPageRoute(
            builder: (_) => ReceiverScreen(sid: sid, secret: secret),
          ),
        );
      } else {
        _homeKey.currentState?.showTransferRequests();
        _navKey.currentState?.popUntil((route) => route.isFirst);
      }
    } else if (type == 'friend_request') {
      _homeKey.currentState?.showFriends();
      _navKey.currentState?.popUntil((route) => route.isFirst);
    }
  }

  void _unlock() {
    setState(() => _locked = false);
  }

  static const _seedColor = Color(0xFFAAA0FF);

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: _navKey,
      title: 'FileBeam',
      debugShowCheckedModeBanner: false,
      themeMode: _themeMode,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: _seedColor,
        brightness: Brightness.light,
        scaffoldBackgroundColor: const Color(0xFFF6F5FA),
        cardTheme: CardThemeData(
          color: const Color(0xFFFFFFFF),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: const BorderSide(color: Color(0xFFE9E7F0)),
          ),
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: _seedColor,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF111116),
        cardTheme: CardThemeData(
          color: const Color(0xFF222127),
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: const BorderSide(color: Color(0xFF302F38)),
          ),
        ),
      ),
      home: _locked
          ? LockScreen(onUnlocked: _unlock)
          : HomeScreen(
              key: _homeKey,
              themeMode: _themeMode,
              onThemeModeChanged: setThemeMode,
            ),
      onGenerateRoute: (settings) {
        if (settings.name == '/friends') {
          return MaterialPageRoute(builder: (_) => const FriendsScreen());
        }
        // Handle deep links: /s/{sid} with fragment as secret
        final uri = Uri.parse(settings.name ?? '/');
        if (uri.pathSegments.length >= 2 && uri.pathSegments[0] == 's') {
          final sid = uri.pathSegments[1];
          final secret = uri.fragment;
          return MaterialPageRoute(
            builder: (_) => ReceiverScreen(sid: sid, secret: secret),
          );
        }
        return MaterialPageRoute(
          builder: (_) => HomeScreen(
            key: _homeKey,
            themeMode: _themeMode,
            onThemeModeChanged: setThemeMode,
          ),
        );
      },
    );
  }
}
