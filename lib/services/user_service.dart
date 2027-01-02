import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

class UserProfile {
  final String uid;
  final String username;
  final String displayName;
  final String? email;
  final String? phone;
  final String? fcmToken;
  final DateTime createdAt;

  UserProfile({
    required this.uid,
    required this.username,
    required this.displayName,
    this.email,
    this.phone,
    this.fcmToken,
    required this.createdAt,
  });

  factory UserProfile.fromMap(String uid, Map<String, dynamic> data) {
    return UserProfile(
      uid: uid,
      username: data['username'] as String? ?? '',
      displayName: data['displayName'] as String? ?? '',
      email: data['email'] as String?,
      phone: data['phone'] as String?,
      fcmToken: data['fcmToken'] as String?,
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
    );
  }
}

class FriendRequest {
  final String id;
  final String fromUid;
  final String fromUsername;
  final String fromDisplayName;
  final String toUid;
  final String status; // pending, accepted, rejected
  final DateTime timestamp;

  FriendRequest({
    required this.id,
    required this.fromUid,
    required this.fromUsername,
    required this.fromDisplayName,
    required this.toUid,
    required this.status,
    required this.timestamp,
  });

  factory FriendRequest.fromDoc(DocumentSnapshot<Map<String, dynamic>> doc) {
    final data = doc.data()!;
    return FriendRequest(
      id: doc.id,
      fromUid: data['fromUid'] as String,
      fromUsername: data['fromUsername'] as String? ?? '',
      fromDisplayName: data['fromDisplayName'] as String? ?? '',
      toUid: data['toUid'] as String,
      status: data['status'] as String,
      timestamp: (data['timestamp'] as Timestamp?)?.toDate() ?? DateTime.now(),
    );
  }
}

class TransferNotification {
  final String id;
  final String type; // friend_request, transfer_request
  final String fromUid;
  final String fromUsername;
  final Map<String, dynamic>? data;
  final bool read;
  final DateTime timestamp;

  TransferNotification({
    required this.id,
    required this.type,
    required this.fromUid,
    required this.fromUsername,
    this.data,
    required this.read,
    required this.timestamp,
  });

  factory TransferNotification.fromDoc(
    DocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final d = doc.data()!;
    return TransferNotification(
      id: doc.id,
      type: d['type'] as String,
      fromUid: d['fromUid'] as String,
      fromUsername: d['fromUsername'] as String? ?? '',
      data: d['data'] as Map<String, dynamic>?,
      read: d['read'] as bool? ?? false,
      timestamp: (d['timestamp'] as Timestamp?)?.toDate() ?? DateTime.now(),
    );
  }
}

class UserService {
  static final _auth = FirebaseAuth.instance;
  static final _db = FirebaseFirestore.instance;

  static const _pushApiUrl =
      'https://p2p-file-transfer-ipy4.vercel.app/api/send-notification';
  // Set this to match the NOTIFICATION_API_SECRET env var on Vercel
  static const _pushApiSecret = String.fromEnvironment(
    'PUSH_API_SECRET',
    defaultValue: '',
  );

  /// Send a push notification via the Vercel API route.
  /// Falls back silently on failure — push is best-effort.
  static Future<void> _sendPushNotification({
    required String fcmToken,
    required String title,
    required String message,
    Map<String, String>? data,
  }) async {
    try {
      final headers = <String, String>{
        'Content-Type': 'application/json',
        if (_pushApiSecret.isNotEmpty)
          'Authorization': 'Bearer $_pushApiSecret',
      };
      await http.post(
        Uri.parse(_pushApiUrl),
        headers: headers,
        body: jsonEncode({
          'fcmToken': fcmToken,
          'title': title,
          'message': message,
          if (data != null) 'data': data,
        }),
      );
    } catch (e) {
      debugPrint('Push notification failed: $e');
    }
  }

  static Future<void> _sendWebPush({
    required String recipientUid,
    required String notificationId,
  }) async {
    try {
      final token = await _auth.currentUser?.getIdToken();
      if (token == null) return;
      final response = await http
          .post(
            Uri.parse(_pushApiUrl),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode({
              'channel': 'web',
              'recipientUid': recipientUid,
              'notificationId': notificationId,
            }),
          )
          .timeout(const Duration(seconds: 5));
      if (response.statusCode >= 400) {
        debugPrint('Web push request failed (${response.statusCode})');
      }
    } catch (_) {
      debugPrint('Web push request failed');
    }
  }

  // --- Auth State ---

  static User? get currentUser => _auth.currentUser;
  static bool get isLoggedIn =>
      _auth.currentUser != null && !_auth.currentUser!.isAnonymous;
  static Stream<User?> get authStateChanges => _auth.authStateChanges();

  // --- Email/Password Auth ---

  static Future<UserCredential> registerWithEmail({
    required String email,
    required String password,
    required String username,
    required String displayName,
  }) async {
    // Check username availability first
    final usernameDoc = await _db
        .collection('usernames')
        .doc(username.toLowerCase())
        .get();
    if (usernameDoc.exists) {
      throw Exception('Username already taken');
    }

    // Check if currently anonymous - link instead of creating new
    final current = _auth.currentUser;
    UserCredential cred;
    if (current != null && current.isAnonymous) {
      final credential = EmailAuthProvider.credential(
        email: email,
        password: password,
      );
      cred = await current.linkWithCredential(credential);
    } else {
      cred = await _auth.createUserWithEmailAndPassword(
        email: email,
        password: password,
      );
    }

    final uid = cred.user!.uid;

    // Reserve username
    await _db.collection('usernames').doc(username.toLowerCase()).set({
      'uid': uid,
    });

    // Create user profile
    await _db.collection('users').doc(uid).set({
      'username': username.toLowerCase(),
      'displayName': displayName,
      'displayNameLower': displayName.toLowerCase(),
      'email': email,
      'emailLower': email.toLowerCase(),
      'phone': null,
      'fcmToken': await _getFcmToken(),
      'createdAt': FieldValue.serverTimestamp(),
    });

    return cred;
  }

  static Future<UserCredential> loginWithEmail({
    required String email,
    required String password,
  }) async {
    final cred = await _auth.signInWithEmailAndPassword(
      email: email,
      password: password,
    );
    final uid = cred.user!.uid;
    // Only update token & backfill if profile already exists
    // (avoid creating a bare doc that tricks hasProfile)
    final doc = await _db.collection('users').doc(uid).get();
    if (doc.exists && doc.data()?.containsKey('username') == true) {
      await _updateFcmToken(uid);
      await _backfillSearchFields(uid);
    }
    return cred;
  }

  static Future<void> _backfillSearchFields(String uid) async {
    try {
      final doc = await _db.collection('users').doc(uid).get();
      if (!doc.exists) return;
      final data = doc.data()!;
      final updates = <String, dynamic>{};
      if (data['emailLower'] == null && data['email'] != null) {
        updates['emailLower'] = (data['email'] as String).toLowerCase();
      }
      if (data['displayNameLower'] == null && data['displayName'] != null) {
        updates['displayNameLower'] = (data['displayName'] as String)
            .toLowerCase();
      }
      if (updates.isNotEmpty) {
        await _db.collection('users').doc(uid).update(updates);
      }
    } catch (_) {}
  }

  // --- Phone Auth ---

  static Future<void> sendPhoneVerification({
    required String phoneNumber,
    required void Function(String verificationId) onCodeSent,
    required void Function(String error) onError,
    required void Function(PhoneAuthCredential credential) onAutoVerified,
  }) async {
    await _auth.verifyPhoneNumber(
      phoneNumber: phoneNumber,
      verificationCompleted: onAutoVerified,
      verificationFailed: (e) => onError(e.message ?? 'Verification failed'),
      codeSent: (verificationId, _) => onCodeSent(verificationId),
      codeAutoRetrievalTimeout: (_) {},
      timeout: const Duration(seconds: 60),
    );
  }

  static Future<UserCredential> verifyPhoneCode({
    required String verificationId,
    required String smsCode,
  }) async {
    final credential = PhoneAuthProvider.credential(
      verificationId: verificationId,
      smsCode: smsCode,
    );

    final current = _auth.currentUser;
    UserCredential cred;
    if (current != null && current.isAnonymous) {
      cred = await current.linkWithCredential(credential);
    } else {
      cred = await _auth.signInWithCredential(credential);
    }

    await _updateFcmToken(cred.user!.uid);
    return cred;
  }

  static Future<void> setupProfile({
    required String username,
    required String displayName,
    String? email,
    String? phone,
  }) async {
    final uid = _auth.currentUser!.uid;

    final usernameDoc = await _db
        .collection('usernames')
        .doc(username.toLowerCase())
        .get();
    if (usernameDoc.exists) {
      throw Exception('Username already taken');
    }

    await _db.collection('usernames').doc(username.toLowerCase()).set({
      'uid': uid,
    });

    await _db.collection('users').doc(uid).set({
      'username': username.toLowerCase(),
      'displayName': displayName,
      'displayNameLower': displayName.toLowerCase(),
      'email': email,
      'emailLower': email?.toLowerCase(),
      'phone': phone,
      'fcmToken': await _getFcmToken(),
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  // --- User Profile ---

  static Future<UserProfile?> getProfile(String uid) async {
    final doc = await _db.collection('users').doc(uid).get();
    if (!doc.exists) return null;
    return UserProfile.fromMap(uid, doc.data()!);
  }

  static Future<UserProfile?> getMyProfile() async {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) return null;
    return getProfile(user.uid);
  }

  static Future<bool> hasProfile() async {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) return false;
    final doc = await _db.collection('users').doc(user.uid).get();
    if (!doc.exists) return false;
    final data = doc.data();
    // A doc with only fcmToken (from _updateFcmToken) is not a complete profile
    return data != null &&
        data.containsKey('username') &&
        data.containsKey('email');
  }

  // --- Search Users ---

  static Future<List<UserProfile>> searchUsers(String query) async {
    final q = query.trim();
    if (q.isEmpty) return [];

    final qLower = q.toLowerCase();
    final results = <UserProfile>[];
    final seen = <String>{};
    final myUid = _auth.currentUser?.uid;

    void addResult(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
      if (doc.id != myUid && !seen.contains(doc.id)) {
        seen.add(doc.id);
        results.add(UserProfile.fromMap(doc.id, doc.data()));
      }
    }

    try {
      // Search by username prefix (usernames are stored lowercase)
      final usernameSnap = await _db
          .collection('users')
          .where('username', isGreaterThanOrEqualTo: qLower)
          .where('username', isLessThanOrEqualTo: '$qLower\uf8ff')
          .limit(10)
          .get();
      for (final doc in usernameSnap.docs) {
        addResult(doc);
      }

      // Search by email (case-insensitive via emailLower field)
      if (q.contains('@')) {
        final emailSnap = await _db
            .collection('users')
            .where('emailLower', isEqualTo: qLower)
            .limit(5)
            .get();
        for (final doc in emailSnap.docs) {
          addResult(doc);
        }
        // Also try original email field in case emailLower doesn't exist yet
        if (emailSnap.docs.isEmpty) {
          final emailOrigSnap = await _db
              .collection('users')
              .where('email', isEqualTo: q)
              .limit(5)
              .get();
          for (final doc in emailOrigSnap.docs) {
            addResult(doc);
          }
        }
      }

      // Search by phone (exact match)
      if (q.startsWith('+')) {
        final phoneSnap = await _db
            .collection('users')
            .where('phone', isEqualTo: q)
            .limit(5)
            .get();
        for (final doc in phoneSnap.docs) {
          addResult(doc);
        }
      }

      // Search by display name prefix (case-insensitive)
      if (!q.contains('@') && !q.startsWith('+')) {
        final nameSnap = await _db
            .collection('users')
            .where('displayNameLower', isGreaterThanOrEqualTo: qLower)
            .where('displayNameLower', isLessThanOrEqualTo: '$qLower\uf8ff')
            .limit(10)
            .get();
        for (final doc in nameSnap.docs) {
          addResult(doc);
        }
      }
    } catch (e) {
      debugPrint('Search error: $e');
    }

    return results;
  }

  // --- Friends ---

  static Future<void> sendFriendRequest(String toUid) async {
    final myUid = _auth.currentUser!.uid;
    final myProfile = await getProfile(myUid);
    if (myProfile == null) throw Exception('Set up your profile first');

    // Check if already friends
    final existing = await _db
        .collection('friends')
        .doc(myUid)
        .collection('list')
        .doc(toUid)
        .get();
    if (existing.exists) throw Exception('Already friends');

    // Check if request already pending
    final pendingSnap = await _db
        .collection('friend_requests')
        .where('fromUid', isEqualTo: myUid)
        .where('toUid', isEqualTo: toUid)
        .where('status', isEqualTo: 'pending')
        .limit(1)
        .get();
    if (pendingSnap.docs.isNotEmpty) throw Exception('Request already sent');

    // Create friend request
    await _db.collection('friend_requests').add({
      'fromUid': myUid,
      'fromUsername': myProfile.username,
      'fromDisplayName': myProfile.displayName,
      'toUid': toUid,
      'status': 'pending',
      'timestamp': FieldValue.serverTimestamp(),
    });

    // Create notification for target user
    final notifRef = await _db
        .collection('notifications')
        .doc(toUid)
        .collection('items')
        .add({
          'type': 'friend_request',
          'fromUid': myUid,
          'fromUsername': myProfile.username,
          'message': '${myProfile.displayName} sent you a friend request',
          'read': false,
          'timestamp': FieldValue.serverTimestamp(),
        });

    final webPush = _sendWebPush(
      recipientUid: toUid,
      notificationId: notifRef.id,
    );
    final toProfile = await getProfile(toUid);
    final toToken = toProfile?.fcmToken;
    if (toToken != null && toToken.isNotEmpty) {
      await _sendPushNotification(
        fcmToken: toToken,
        title: 'Friend Request',
        message: '${myProfile.displayName} sent you a friend request',
        data: {'type': 'friend_request'},
      );
    }
    await webPush;
  }

  static Future<void> acceptFriendRequest(FriendRequest request) async {
    final myUid = _auth.currentUser!.uid;
    final myProfile = await getProfile(myUid);
    final fromProfile = await getProfile(request.fromUid);

    // Update request status
    await _db.collection('friend_requests').doc(request.id).update({
      'status': 'accepted',
    });

    // Add to both users' friend lists
    final batch = _db.batch();
    batch.set(
      _db
          .collection('friends')
          .doc(myUid)
          .collection('list')
          .doc(request.fromUid),
      {
        'username': fromProfile?.username ?? '',
        'displayName': fromProfile?.displayName ?? '',
        'addedAt': FieldValue.serverTimestamp(),
      },
    );
    batch.set(
      _db
          .collection('friends')
          .doc(request.fromUid)
          .collection('list')
          .doc(myUid),
      {
        'username': myProfile?.username ?? '',
        'displayName': myProfile?.displayName ?? '',
        'addedAt': FieldValue.serverTimestamp(),
      },
    );
    await batch.commit();
  }

  static Future<void> rejectFriendRequest(FriendRequest request) async {
    await _db.collection('friend_requests').doc(request.id).update({
      'status': 'rejected',
    });
  }

  static Future<List<FriendRequest>> getPendingRequests() async {
    final myUid = _auth.currentUser?.uid;
    if (myUid == null) return [];

    final snap = await _db
        .collection('friend_requests')
        .where('toUid', isEqualTo: myUid)
        .where('status', isEqualTo: 'pending')
        .orderBy('timestamp', descending: true)
        .get();

    return snap.docs.map((d) => FriendRequest.fromDoc(d)).toList();
  }

  static Future<List<UserProfile>> getFriends() async {
    final myUid = _auth.currentUser?.uid;
    if (myUid == null) return [];

    final snap = await _db
        .collection('friends')
        .doc(myUid)
        .collection('list')
        .get();

    final friends = <UserProfile>[];
    for (final doc in snap.docs) {
      final profile = await getProfile(doc.id);
      if (profile != null) friends.add(profile);
    }
    return friends;
  }

  static Future<void> removeFriend(String friendUid) async {
    final myUid = _auth.currentUser!.uid;
    await _db
        .collection('friends')
        .doc(myUid)
        .collection('list')
        .doc(friendUid)
        .delete();
    await _db
        .collection('friends')
        .doc(friendUid)
        .collection('list')
        .doc(myUid)
        .delete();
  }

  // --- Transfer to Friend ---

  static Future<String> createTransferRequest({
    required String toUid,
    required String sid,
    required String secret,
    required List<Map<String, dynamic>> files,
  }) async {
    final myUid = _auth.currentUser!.uid;
    final myProfile = await getProfile(myUid);
    if (myProfile == null) throw Exception('Set up your profile first');

    final totalSize = files.fold<int>(
      0,
      (s, f) => s + (f['size'] as int? ?? 0),
    );

    // Create notification for the recipient
    final notifRef = await _db
        .collection('notifications')
        .doc(toUid)
        .collection('items')
        .add({
          'type': 'transfer_request',
          'fromUid': myUid,
          'fromUsername': myProfile.username,
          'message': 'A new file transfer request is waiting for you.',
          'data': {
            'sid': sid,
            'secret': secret,
            'files': files,
            'totalSize': totalSize,
          },
          'read': false,
          'timestamp': FieldValue.serverTimestamp(),
        });

    final webPush = _sendWebPush(
      recipientUid: toUid,
      notificationId: notifRef.id,
    );
    final recipientProfile = await getProfile(toUid);
    final recipientToken = recipientProfile?.fcmToken;
    if (recipientToken != null && recipientToken.isNotEmpty) {
      final msg =
          '${myProfile.displayName} shared ${files.length} file${files.length == 1 ? "" : "s"}. Open FileBeam to review.';
      await _sendPushNotification(
        fcmToken: recipientToken,
        title: 'File Transfer Request',
        message: msg,
        data: {'type': 'transfer_request', 'sid': sid, 'secret': secret},
      );
    }

    await webPush;
    return notifRef.id;
  }

  // --- Notifications ---

  static Stream<QuerySnapshot<Map<String, dynamic>>> notificationStream() {
    final myUid = _auth.currentUser?.uid;
    if (myUid == null) {
      return const Stream.empty();
    }
    // Only filter by read==false, no orderBy to avoid needing a composite index
    return _db
        .collection('notifications')
        .doc(myUid)
        .collection('items')
        .where('read', isEqualTo: false)
        .snapshots();
  }

  static Future<void> markNotificationRead(String notifId) async {
    final myUid = _auth.currentUser?.uid;
    if (myUid == null) return;
    await _db
        .collection('notifications')
        .doc(myUid)
        .collection('items')
        .doc(notifId)
        .update({'read': true});
  }

  // --- FCM ---

  static Future<String?> _getFcmToken() async {
    try {
      // ignore: deprecated_member_use
      return await FirebaseMessaging.instance.getToken();
    } catch (_) {
      return null;
    }
  }

  static Future<void> _updateFcmToken(String uid) async {
    final token = await _getFcmToken();
    if (token != null) {
      await _db.collection('users').doc(uid).set({
        'fcmToken': token,
      }, SetOptions(merge: true));
    }
  }

  static Future<void> refreshFcmToken() async {
    final user = _auth.currentUser;
    if (user != null && !user.isAnonymous) {
      // Only update if profile exists (has username), avoid creating bare docs
      final doc = await _db.collection('users').doc(user.uid).get();
      if (doc.exists && doc.data()?.containsKey('username') == true) {
        await _updateFcmToken(user.uid);
      }
    }
  }

  // --- Logout ---

  static Future<void> logout() async {
    await _auth.signOut();
    // Sign in anonymously again for basic functionality
    await _auth.signInAnonymously();
  }
}
