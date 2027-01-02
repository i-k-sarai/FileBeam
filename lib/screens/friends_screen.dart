import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/app_feedback.dart';
import '../widgets/filebeam_design.dart';
import '../services/user_service.dart';
import 'send_to_friend_screen.dart';

class FriendsScreen extends StatefulWidget {
  const FriendsScreen({super.key});

  @override
  State<FriendsScreen> createState() => FriendsScreenState();
}

class FriendsScreenState extends State<FriendsScreen> {
  List<UserProfile> _friends = [];
  List<FriendRequest> _requests = [];
  List<UserProfile> _searchResults = [];
  bool _loadingFriends = true;
  bool _loadingRequests = true;
  bool _friendsLoadFailed = false;
  bool _requestsLoadFailed = false;
  int _friendsLoadVersion = 0;
  int _requestsLoadVersion = 0;
  bool _searching = false;

  final _searchCtrl = TextEditingController();
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    if (UserService.isLoggedIn) {
      _loadFriends();
      _loadRequests();
    } else {
      _loadingFriends = false;
      _loadingRequests = false;
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> reload() async {
    await Future.wait([_loadFriends(), _loadRequests()]);
  }

  void resetSearch() {
    _searchCtrl.clear();
    _debounce?.cancel();
    if (mounted) {
      setState(() {
        _searchResults = [];
        _searching = false;
      });
    }
  }

  Future<void> _loadFriends() async {
    final version = ++_friendsLoadVersion;
    setState(() => _loadingFriends = true);
    try {
      final friends = await UserService.getFriends();
      if (!mounted || version != _friendsLoadVersion) return;
      setState(() {
        _friends = friends;
        _friendsLoadFailed = false;
        _loadingFriends = false;
      });
    } catch (error) {
      if (!mounted || version != _friendsLoadVersion) return;
      debugPrint('Could not load friends: $error');
      setState(() {
        _friendsLoadFailed = true;
        _loadingFriends = false;
      });
    }
  }

  Future<void> _loadRequests() async {
    final version = ++_requestsLoadVersion;
    setState(() => _loadingRequests = true);
    try {
      final requests = await UserService.getPendingRequests();
      if (!mounted || version != _requestsLoadVersion) return;
      setState(() {
        _requests = requests;
        _requestsLoadFailed = false;
        _loadingRequests = false;
      });
    } catch (error) {
      if (!mounted || version != _requestsLoadVersion) return;
      debugPrint('Could not load friend requests: $error');
      setState(() {
        _requestsLoadFailed = true;
        _loadingRequests = false;
      });
    }
  }

  void _onSearchChanged(String query) {
    _debounce?.cancel();
    if (query.trim().isEmpty) {
      setState(() {
        _searchResults = [];
        _searching = false;
      });
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 400), () async {
      if (mounted) setState(() => _searching = true);
      final results = await UserService.searchUsers(query);
      if (mounted) {
        setState(() {
          _searchResults = results;
          _searching = false;
        });
      }
    });
  }

  Future<void> _sendFriendRequest(UserProfile user) async {
    try {
      await UserService.sendFriendRequest(user.uid);
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Friend request sent to ${user.displayName}.',
          type: FeedbackType.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: e.toString().replaceAll('Exception: ', ''),
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _acceptRequest(FriendRequest request) async {
    try {
      await UserService.acceptFriendRequest(request);
      await reload();
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Friend request accepted.',
          type: FeedbackType.success,
        );
      }
    } catch (error) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not accept the request. Try again.',
          type: FeedbackType.error,
        );
      }
    }
  }

  Future<void> _rejectRequest(FriendRequest request) async {
    try {
      await UserService.rejectFriendRequest(request);
      await _loadRequests();
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Friend request declined.',
          type: FeedbackType.info,
        );
      }
    } catch (error) {
      if (mounted) {
        AppFeedback.show(
          context,
          message: 'Could not decline the request. Try again.',
          type: FeedbackType.error,
        );
      }
    }
  }

  void _sendToFriend(UserProfile friend) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => SendToFriendScreen(friend: friend)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isSearching = _searchCtrl.text.trim().isNotEmpty;

    return Scaffold(
      body: RefreshIndicator(
        onRefresh: reload,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
          children: [
            TextField(
              controller: _searchCtrl,
              onChanged: (value) {
                setState(() {});
                _onSearchChanged(value);
              },
              decoration: InputDecoration(
                hintText: 'Find people by name or username',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _searchCtrl.text.isNotEmpty
                    ? IconButton(
                        tooltip: 'Clear search',
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() {
                            _searchResults = [];
                            _searching = false;
                          });
                        },
                      )
                    : null,
                filled: true,
                fillColor: cs.surfaceContainerHighest,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(18),
                  borderSide: BorderSide(color: cs.outlineVariant),
                ),
              ),
            ),
            if (isSearching) ...[
              const SizedBox(height: 24),
              _sectionTitle(
                context,
                _searching
                    ? 'Searching'
                    : _searchResults.isEmpty
                    ? 'Search results'
                    : 'People you can add',
              ),
              const SizedBox(height: 10),
              if (_searching)
                const Center(
                  child: Padding(
                    padding: EdgeInsets.all(20),
                    child: CircularProgressIndicator(),
                  ),
                )
              else if (_searchResults.isEmpty)
                _emptyCard(
                  context,
                  icon: Icons.person_search_outlined,
                  title: 'No one found',
                  message: 'Try a different name or username.',
                )
              else
                Card(
                  child: Column(
                    children: _searchResults.map((user) {
                      final isFriend = _friends.any(
                        (friend) => friend.uid == user.uid,
                      );
                      return _personTile(
                        context,
                        initials: _initials(user.displayName),
                        title: user.displayName,
                        subtitle: '@${user.username}',
                        action: isFriend
                            ? const Icon(Icons.check_circle_rounded)
                            : FilledButton.tonalIcon(
                                onPressed: () => _sendFriendRequest(user),
                                icon: const Icon(
                                  Icons.person_add_alt_1,
                                  size: 17,
                                ),
                                label: const Text('Add'),
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                  ),
                                  minimumSize: const Size(0, 42),
                                ),
                              ),
                      );
                    }).toList(),
                  ),
                ),
            ],
            const SizedBox(height: 26),
            Row(
              children: [
                Expanded(child: _sectionTitle(context, 'Friend requests')),
                if (_requests.isNotEmpty)
                  Text(
                    '${_requests.length} pending',
                    style: TextStyle(
                      color: cs.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (_loadingRequests)
              const LinearProgressIndicator()
            else if (_requestsLoadFailed)
              _retryCard('Could not load friend requests', _loadRequests)
            else if (_requests.isEmpty)
              _emptyCard(
                context,
                icon: Icons.mark_email_read_outlined,
                title: 'All caught up',
                message: 'New friend requests will show up here.',
              )
            else
              Card(
                child: Column(
                  children: _requests.map((request) {
                    return _personTile(
                      context,
                      initials: _initials(request.fromDisplayName),
                      title: request.fromDisplayName,
                      subtitle: 'Friend request',
                      leadingIcon: Icons.person_add_alt_1_outlined,
                      action: TextButton(
                        onPressed: () => _reviewRequest(request),
                        child: const Text('Review'),
                      ),
                    );
                  }).toList(),
                ),
              ),
            const SizedBox(height: 26),
            Row(
              children: [
                Expanded(child: _sectionTitle(context, 'Your friends')),
                if (!_loadingFriends && !_friendsLoadFailed)
                  Text(
                    '${_friends.length}',
                    style: TextStyle(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
            if (_loadingFriends)
              const LinearProgressIndicator()
            else if (_friendsLoadFailed)
              _retryCard('Could not load friends', _loadFriends)
            else if (_friends.isEmpty)
              _emptyCard(
                context,
                icon: Icons.group_outlined,
                title: 'Your circle starts here',
                message: 'Search above and add someone to share with.',
              )
            else
              Card(
                child: Column(
                  children: _friends.map((friend) {
                    return _personTile(
                      context,
                      initials: _initials(friend.displayName),
                      title: friend.displayName,
                      subtitle: '@${friend.username}',
                      action: IconButton.filledTonal(
                        tooltip: 'Send files',
                        onPressed: () => _sendToFriend(friend),
                        style: IconButton.styleFrom(
                          backgroundColor: cs.primaryContainer,
                          foregroundColor: cs.onPrimaryContainer,
                        ),
                        icon: FileBeamTransferIcon(
                          glyph: FileBeamTransferGlyph.sendFile,
                          color: cs.onPrimaryContainer,
                        ),
                      ),
                      onLongPress: () => _showFriendOptions(friend),
                    );
                  }).toList(),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _retryCard(String title, VoidCallback retry) {
    return Card(
      child: ListTile(
        title: Text(title),
        trailing: TextButton(onPressed: retry, child: const Text('Retry')),
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String title) {
    return Text(
      title,
      style: Theme.of(context).textTheme.titleMedium
          ?.copyWith(fontWeight: FontWeight.w700),
    );
  }

  Widget _emptyCard(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String message,
  }) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Row(
          children: [
            Icon(icon, color: cs.primary, size: 24),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    message,
                    style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _reviewRequest(FriendRequest request) async {
    final accepted = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        minimum: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            FileBeamSummary(
              title: request.fromDisplayName,
              detail: '@${request.fromUsername} sent you a friend request.',
            ),
            const SizedBox(height: 4),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Accept request'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Decline'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || accepted == null) return;
    if (accepted) {
      await _acceptRequest(request);
    } else {
      await _rejectRequest(request);
    }
  }

  Widget _personTile(
    BuildContext context, {
    required String initials,
    required String title,
    required String subtitle,
    required Widget action,
    IconData? leadingIcon,
    VoidCallback? onLongPress,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      leading: CircleAvatar(
        backgroundColor: cs.primaryContainer,
        foregroundColor: cs.onPrimaryContainer,
        child: leadingIcon == null
            ? Text(initials)
            : Icon(leadingIcon, size: 20),
      ),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle, style: TextStyle(color: cs.onSurfaceVariant)),
      trailing: action,
      onLongPress: onLongPress,
    );
  }

  String _initials(String name) {
    if (name.trim().isEmpty) return '?';
    return name.trim().characters.first.toUpperCase();
  }

  void _showFriendOptions(UserProfile friend) {
    final cs = Theme.of(context).colorScheme;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.send_rounded),
              title: const Text('Send files'),
              onTap: () {
                Navigator.pop(ctx);
                _sendToFriend(friend);
              },
            ),
            ListTile(
              leading: Icon(Icons.person_remove_outlined, color: cs.error),
              title: Text('Remove friend', style: TextStyle(color: cs.error)),
              onTap: () async {
                Navigator.pop(ctx);
                await UserService.removeFriend(friend.uid);
                await _loadFriends();
              },
            ),
          ],
        ),
      ),
    );
  }
}
