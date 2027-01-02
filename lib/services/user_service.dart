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
  final DateTime createdAt;

  UserProfile({
    required this.uid,
    required this.username,
    required this.displayName,
    required this.createdAt,
  });

  factory UserProfile.fromMap(String uid, Map<String, dynamic> data) {
    return UserProfile(
      uid: uid,
      username: data['username'] as String? ?? '',
      displayName: data['displayName'] as String? ?? '',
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
  static Future<void> _dispatchNotification({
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
              'channel': 'all',
              'recipientUid': recipientUid,
              'notificationId': notificationId,
            }),
          )
          .timeout(const Duration(seconds: 5));
      if (response.statusCode >= 400) {
        debugPrint('Push delivery request failed (${response.statusCode})');
      }
    } catch (_) {
      debugPrint('Push delivery request failed');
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

    await setupProfile(
      username: username,
      displayName: displayName,
      email: email,
    );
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
    _refreshTokenInBackground(uid);
    return cred;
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

    _refreshTokenInBackground(cred.user!.uid);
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

    final display = {
      'username': username.toLowerCase(),
      'displayName': displayName,
      'displayNameLower': displayName.toLowerCase(),
      'createdAt': FieldValue.serverTimestamp(),
    };
    final batch = _db.batch();
    batch.set(usernameDoc.reference, {'uid': uid});
    batch.set(_db.collection('user_directory').doc(uid), display);
    batch.set(_db.collection('users').doc(uid), {
      ...display,
      'email': email,
      'phone': phone,
    }, SetOptions(merge: true));
    await batch.commit();
    _refreshTokenInBackground(uid);
  }

  // --- User Profile ---

  static Future<UserProfile?> getProfile(String uid) async {
    final doc = await _db
        .collection(uid == _auth.currentUser?.uid ? 'users' : 'user_directory')
        .doc(uid)
        .get();
    final data = doc.data();
    if (data == null || data['username'] is! String) return null;
    return UserProfile.fromMap(uid, data);
  }

  static Future<UserProfile?> getMyProfile() async {
    final user = _auth.currentUser;
    if (user == null || user.isAnonymous) return null;
    return getProfile(user.uid);
  }

  static Future<bool> hasProfile() async => await getMyProfile() != null;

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
          .collection('user_directory')
          .where('username', isGreaterThanOrEqualTo: qLower)
          .where('username', isLessThanOrEqualTo: '$qLower\uf8ff')
          .limit(10)
          .get();
      for (final doc in usernameSnap.docs) {
        addResult(doc);
      }

      if (results.length < 10) {
        final nameSnap = await _db
            .collection('user_directory')
            .where('displayNameLower', isGreaterThanOrEqualTo: qLower)
            .where('displayNameLower', isLessThanOrEqualTo: '$qLower\uf8ff')
            .limit(10 - results.length)
            .get();
        for (final doc in nameSnap.docs) {
          addResult(doc);
        }
      }
    } catch (_) {
      debugPrint('User directory search failed');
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

    final requestRef = _db.collection('friend_requests').doc();
    final notifRef = _db
        .collection('notifications')
        .doc(toUid)
        .collection('items')
        .doc();
    final batch = _db.batch();
    batch.set(requestRef, {
      'fromUid': myUid,
      'fromUsername': myProfile.username,
      'fromDisplayName': myProfile.displayName,
      'toUid': toUid,
      'status': 'pending',
      'timestamp': FieldValue.serverTimestamp(),
    });
    batch.set(notifRef, {
      'type': 'friend_request',
      'fromUid': myUid,
      'fromUsername': myProfile.username,
      'friendRequestId': requestRef.id,
      'message': '${myProfile.displayName} sent you a friend request',
      'read': false,
      'timestamp': FieldValue.serverTimestamp(),
    });
    await batch.commit();
    await _dispatchNotification(
      recipientUid: toUid,
      notificationId: notifRef.id,
    );
  }

  static Future<void> acceptFriendRequest(FriendRequest request) async {
    final myUid = _auth.currentUser!.uid;
    final myProfile = await getProfile(myUid);
    final fromProfile = await getProfile(request.fromUid);

    final batch = _db.batch();
    batch.update(_db.collection('friend_requests').doc(request.id), {
      'status': 'accepted',
    });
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
        'requestId': request.id,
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
        'requestId': request.id,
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
      UserProfile? profile;
      try {
        profile = await getProfile(doc.id);
      } on FirebaseException catch (error) {
        if (error.code != 'permission-denied') rethrow;
        // The owner's friend entry can still be read on older rulesets.
      }
      final saved = UserProfile.fromMap(doc.id, doc.data());
      friends.add(
        profile ??
            UserProfile(
              uid: saved.uid,
              username: saved.username,
              displayName: saved.displayName.isNotEmpty
                  ? saved.displayName
                  : saved.username.isNotEmpty
                  ? saved.username
                  : 'Friend',
              createdAt: saved.createdAt,
            ),
      );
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

    await _dispatchNotification(
      recipientUid: toUid,
      notificationId: notifRef.id,
    );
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

  static void _refreshTokenInBackground(String uid) {
    _updateFcmToken(uid).catchError((Object _) {
      debugPrint('Push registration could not be refreshed');
    });
  }

  static Future<void> _updateFcmToken(String uid) async {
    final token = await _getFcmToken();
    if (token == null || _auth.currentUser?.uid != uid) return;
    final ref = _db.collection('users').doc(uid);
    await _db.runTransaction((tx) async {
      final data = (await tx.get(ref)).data();
      if (data?['username'] is String &&
          data?['fcmToken'] != token &&
          _auth.currentUser?.uid == uid) {
        tx.update(ref, {'fcmToken': token});
      }
    });
  }

  static Future<void> refreshFcmToken() async {
    final user = _auth.currentUser;
    if (user != null && !user.isAnonymous) _refreshTokenInBackground(user.uid);
  }

  // --- Logout ---

  static Future<void> logout() async {
    final user = _auth.currentUser;
    if (user != null && !user.isAnonymous) {
      try {
        final token = await _getFcmToken();
        if (token != null) {
          final ref = _db.collection('users').doc(user.uid);
          try {
            await _db
                .runTransaction((tx) async {
                  if ((await tx.get(ref)).data()?['fcmToken'] == token) {
                    tx.update(ref, {'fcmToken': FieldValue.delete()});
                  }
                })
                .timeout(const Duration(seconds: 3));
          } finally {
            // Native registrations still use the FCM token from getToken.
            // ignore: deprecated_member_use
            await FirebaseMessaging.instance.deleteToken().timeout(
              const Duration(seconds: 3),
            );
          }
        }
      } catch (_) {
        debugPrint('Push registration cleanup could not be confirmed');
      }
    }
    await _auth.signOut();
    // Sign in anonymously again for basic functionality
    await _auth.signInAnonymously();
  }
}
