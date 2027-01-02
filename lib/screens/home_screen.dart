import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/user_service.dart';
import 'auth_screen.dart';
import 'friends_screen.dart';
import 'history_screen.dart';
import 'receiver_screen.dart';
import 'sender_screen.dart';
import 'settings_screen.dart';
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
  final _dismissedTransfers = <String, Set<String>>{};
  StreamSubscription? _notifSub;
  StreamSubscription? _friendReqSub;

  final _historyKey = GlobalKey<HistoryScreenState>();
  final _friendsKey = GlobalKey<FriendsScreenState>();

  @override
  void initState() {
    super.initState();
    _listenNotifications();
    _listenFriendRequests();
  }

  @override
  void dispose() {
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
    final uid = UserService.currentUser?.uid;
    if (uid == null || !UserService.isLoggedIn) {
      if (mounted) setState(() => _incomingTransfers = []);
      return;
    }

    _notifSub = UserService.notificationStream()
        .asyncMap((snap) async {
          final saved = await _readDismissedTransfers(uid);
          return snap.docs
              .map(TransferNotification.fromDoc)
              .where(
                (notification) =>
                    notification.type == 'transfer_request' &&
                    !saved.contains(notification.id),
              )
              .toList();
        })
        .listen(
          (requests) {
            if (!mounted || UserService.currentUser?.uid != uid) return;
            final dismissed = _dismissedTransfers[uid];
            setState(() {
              _incomingTransfers = requests
                  .where((request) => dismissed?.contains(request.id) != true)
                  .toList();
            });
          },
          onError: (e) {
            debugPrint('Notification listener error: $e');
          },
        );
  }

  String _dismissalKey(String uid) => 'dismissedTransferRequests.$uid';

  Future<Set<String>> _readDismissedTransfers(String uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList(_dismissalKey(uid))?.toSet() ?? {};
    } catch (_) {
      debugPrint('Could not load local transfer dismissals.');
      return {};
    }
  }

  Future<void> _saveTransferDismissal(String uid, String id, bool save) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = _dismissalKey(uid);
      final ids = prefs.getStringList(key)?.toSet() ?? <String>{};
      final changed = save ? ids.add(id) : ids.remove(id);
      if (changed && !await prefs.setStringList(key, ids.toList())) {
        debugPrint('Could not save local transfer dismissals.');
      }
    } catch (_) {
      debugPrint('Could not save local transfer dismissals.');
    }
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
    final uid = UserService.currentUser?.uid;
    if (uid == null) return;
    final dismissed = _dismissedTransfers.putIfAbsent(uid, () => {});
    if (!dismissed.add(request.id)) return;

    setState(
      () => _incomingTransfers.removeWhere((item) => item.id == request.id),
    );
    AppFeedback.show(
      context,
      message: 'Transfer request dismissed.',
      type: FeedbackType.info,
    );

    await _saveTransferDismissal(uid, request.id, true);
    if (UserService.currentUser?.uid != uid) return;
    final sid = request.data?['sid'];
    if (sid is String && sid.isNotEmpty && !sid.contains('/')) {
      unawaited(_notifySenderOfDecline(sid, request.fromUid));
    }
    try {
      await UserService.markNotificationRead(request.id);
      await _saveTransferDismissal(uid, request.id, false);
    } catch (_) {
      debugPrint('Transfer request dismissal could not sync.');
    }
  }

  Future<void> _notifySenderOfDecline(String sid, String senderUid) async {
    final db = FirebaseFirestore.instance;
    final ref = db.collection('sessions').doc(sid);
    try {
      await db.runTransaction((transaction) async {
        final session = (await transaction.get(ref)).data();
        if (session?['status'] == 'waiting' &&
            session?['receiverUid'] == null &&
            session?['senderUid'] == senderUid) {
          transaction.update(ref, {'status': 'rejected'});
        }
      });
    } on FirebaseException catch (error) {
      if (error.code != 'permission-denied' && error.code != 'not-found') {
        debugPrint(
          'Transfer decline could not reach the sender: ${error.code}',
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
    final titleStyle = Theme.of(context).appBarTheme.titleTextStyle;
    final titles = ['Transfer', 'Friends', 'History', 'Settings'];
    return Scaffold(
      appBar: AppBar(
        leading: fileBeamBackButton(context),
        title: Text(
          titles[_currentIndex],
          overflow: TextOverflow.ellipsis,
          style: titleStyle?.copyWith(fontSize: 28),
        ),
        actions: [
          if (_currentIndex == 2)
            IconButton(
              tooltip: 'Select transfers',
              icon: const Icon(Icons.checklist_rounded),
              onPressed: () => _historyKey.currentState?.startSelection(),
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
