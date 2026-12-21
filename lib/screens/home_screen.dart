import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:material_ui/material_ui.dart';

import '../services/transfer_log.dart';
import '../services/user_service.dart';
import '../widgets/log_viewer.dart';
import 'auth_screen.dart';
import 'friends_screen.dart';
import 'history_screen.dart';
import 'receiver_screen.dart';
import 'sender_screen.dart';
import 'settings_screen.dart';
import '../signaling.dart';
import '../services/app_feedback.dart';
import '../widgets/apple_back_button.dart';

class HomeScreen extends StatefulWidget {
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode> onThemeModeChanged;

  const HomeScreen({
    super.key,
    required this.themeMode,
    required this.onThemeModeChanged,
  });

  @override
  State<HomeScreen> createState() => HomeScreenState();
}

class HomeScreenState extends State<HomeScreen> {
  int _currentIndex = 0;
  int _pendingFriendRequests = 0;
  List<TransferNotification> _incomingTransfers = [];
  StreamSubscription? _notifSub;
  StreamSubscription? _friendReqSub;

  final _senderKey = GlobalKey<SenderScreenState>();
  final _historyKey = GlobalKey<HistoryScreenState>();
  final _friendsKey = GlobalKey<FriendsScreenState>();

  @override
  void initState() {
    super.initState();
    _listenNotifications();
    _listenFriendRequests();
    // Listen after first frame so the sender GlobalKey is attached.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _senderKey.currentState?.activeNotifier.addListener(_onSenderStateChanged);
    });
  }

  void _onSenderStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _senderKey.currentState?.activeNotifier.removeListener(_onSenderStateChanged);
    _notifSub?.cancel();
    _friendReqSub?.cancel();
    super.dispose();
  }

  void _listenFriendRequests() {
    _friendReqSub?.cancel();
    if (!UserService.isLoggedIn) return;

    final myUid = UserService.currentUser?.uid;
    if (myUid == null) return;

    _friendReqSub = FirebaseFirestore.instance
        .collection('friend_requests')
        .where('toUid', isEqualTo: myUid)
        .where('status', isEqualTo: 'pending')
        .snapshots()
        .listen(
          (snap) {
            if (!mounted) return;
            setState(() => _pendingFriendRequests = snap.docs.length);
          },
          onError: (e) {
            debugPrint('Friend request listener error: $e');
          },
        );
  }

  void _listenNotifications() {
    _notifSub?.cancel();
    if (!UserService.isLoggedIn) {
      if (mounted) setState(() => _incomingTransfers = []);
      return;
    }

    _notifSub = UserService.notificationStream().listen(
      (snap) {
        if (!mounted) return;
        setState(() {
          _incomingTransfers = snap.docs
              .map(TransferNotification.fromDoc)
              .where((notification) => notification.type == 'transfer_request')
              .toList();
        });
      },
      onError: (e) {
        debugPrint('Notification listener error: $e');
      },
    );
  }

  Future<void> allowTransfer(TransferNotification request) async {
    final data = request.data;
    final sid = data?['sid'] as String?;
    final secret = data?['secret'] as String?;
    if (sid == null || secret == null) {
      AppFeedback.show(
        context,
        message: 'This transfer request is incomplete.',
        type: FeedbackType.error,
      );
      return;
    }

    try {
      await UserService.markNotificationRead(request.id);
      if (!mounted) return;
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => ReceiverScreen(sid: sid, secret: secret),
        ),
      );
    } catch (e) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not open this transfer. Try again.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> denyTransfer(TransferNotification request) async {
    final sid = request.data?['sid'] as String?;
    if (sid == null) {
      AppFeedback.show(
        context,
        message: 'This transfer request is incomplete.',
        type: FeedbackType.error,
      );
      return;
    }

    try {
      await updateSessionStatus(sid, 'rejected');
      await UserService.markNotificationRead(request.id);
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Transfer request declined.',
          type: FeedbackType.info,
        );
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not decline the request. Try again.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> refreshTransfers() async {
    // Re-subscribe to get the latest snapshot immediately
    _listenNotifications();
  }

  void showTransferRequests() {
    setState(() => _currentIndex = 0);
  }

  void showFriends() {
    setState(() => _currentIndex = 1);
    _friendsKey.currentState?.reload();
  }

  void _promptLogin({VoidCallback? then}) async {
    final result = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => const AuthScreen()),
    );
    if (result == true) {
      _listenNotifications();
      _listenFriendRequests();
      if (mounted) setState(() {});
      then?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final titles = ['Transfer', 'Friends', 'History', 'Settings'];

    return Scaffold(
      appBar: AppBar(
        leading: fileBeamBackButton(context),
        title: Row(
          children: [
            Icon(Icons.bolt_rounded, color: cs.primary, size: 25),
            const SizedBox(width: 8),
            Text(
              titles[_currentIndex],
              style: Theme.of(context).textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.4),
            ),
          ],
        ),
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        scrolledUnderElevation: 0,
        actions: [
          // Transfer log icon when sender is in active transfer
          if (_currentIndex == 0 &&
              _senderKey.currentState != null &&
              _senderKey.currentState!.isActiveTransfer)
            ListenableBuilder(
              listenable: _senderKey.currentState!.log,
              builder: (ctx, _) => IconButton(
                icon: Badge(
                  isLabelVisible: _senderKey.currentState!.log.entries.any(
                    (e) => e.level == LogLevel.error,
                  ),
                  smallSize: 8,
                  child: const Icon(Icons.terminal_rounded, size: 20),
                ),
                tooltip: 'Transfer log',
                onPressed: () => showTransferLog(
                  context,
                  _senderKey.currentState!.log,
                ),
              ),
            ),
          // Only show login button if NOT logged in
          if (!UserService.isLoggedIn)
            IconButton(
              icon: const Icon(Icons.login),
              onPressed: () => _promptLogin(),
              tooltip: 'Log in',
            ),
        ],
      ),
      body: IndexedStack(
        index: _currentIndex,
        children: [
          SenderScreen(
            key: _senderKey,
            incomingRequests: _incomingTransfers,
            onAllowRequest: allowTransfer,
            onDenyRequest: denyTransfer,
            onRefresh: refreshTransfers,
          ),
          FriendsScreen(key: _friendsKey),
          HistoryScreen(key: _historyKey),
          SettingsScreen(
            themeMode: widget.themeMode,
            onThemeModeChanged: widget.onThemeModeChanged,
          ),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) {
          if (index == 1 && !UserService.isLoggedIn) {
            _promptLogin(
              then: () {
                _friendsKey.currentState?.reload();
                setState(() => _currentIndex = index);
              },
            );
            return;
          }
          setState(() => _currentIndex = index);
          if (index == 0) {
            refreshTransfers();
          } else if (index == 1) {
            _friendsKey.currentState?.resetSearch();
            _friendsKey.currentState?.reload();
          } else if (index == 2) {
            _historyKey.currentState?.reload();
          }
        },
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        indicatorColor: cs.primaryContainer,
        backgroundColor: Theme.of(context).colorScheme.surface,
        destinations: [
          NavigationDestination(
            icon: Icon(Icons.swap_horiz_outlined),
            selectedIcon: Icon(Icons.swap_horiz),
            label: 'Transfer',
          ),
          NavigationDestination(
            icon: Badge(
              isLabelVisible: _pendingFriendRequests > 0,
              label: Text('$_pendingFriendRequests'),
              child: Icon(Icons.people_outline),
            ),
            selectedIcon: Badge(
              isLabelVisible: _pendingFriendRequests > 0,
              label: Text('$_pendingFriendRequests'),
              child: Icon(Icons.people),
            ),
            label: 'Friends',
          ),
          NavigationDestination(
            icon: Icon(Icons.history_outlined),
            selectedIcon: Icon(Icons.history),
            label: 'History',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: 'Settings',
          ),
        ],
      ),
    );
  }
}
