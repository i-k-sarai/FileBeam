/// Firestore-based signaling for WebRTC session management.
///
/// Data model:
///   sessions/{sid}: senderUid, receiverUid, status, offer, answer, createdAt, expiresAt
///   sessions/{sid}/candidates/{id}: from, uid, data
library;

import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'firebase_service.dart';

typedef SessionStatus = String;

class SessionDoc {
  final String senderUid;
  final String? receiverUid;
  final String status;
  final Map<String, dynamic>? offer;
  final Map<String, dynamic>? answer;
  final Timestamp? createdAt;
  final Timestamp expiresAt;

  SessionDoc({
    required this.senderUid,
    this.receiverUid,
    required this.status,
    this.offer,
    this.answer,
    this.createdAt,
    required this.expiresAt,
  });

  factory SessionDoc.fromMap(Map<String, dynamic> data) {
    return SessionDoc(
      senderUid: data['senderUid'] as String,
      receiverUid: data['receiverUid'] as String?,
      status: data['status'] as String,
      offer: data['offer'] as Map<String, dynamic>?,
      answer: data['answer'] as Map<String, dynamic>?,
      createdAt: data['createdAt'] as Timestamp?,
      expiresAt: data['expiresAt'] as Timestamp,
    );
  }
}

class CandidateDoc {
  final String from;
  final String uid;
  final Map<String, dynamic> data;

  CandidateDoc({required this.from, required this.uid, required this.data});
}

// --- Session CRUD ---

Future<void> createSession(String sid, String senderUid) async {
  final db = FirebaseService.db;
  final ref = db.collection('sessions').doc(sid);

  final now = Timestamp.now();
  final expiresAt =
      Timestamp.fromMillisecondsSinceEpoch(now.millisecondsSinceEpoch + 15 * 60 * 1000);

  await ref.set({
    'senderUid': senderUid,
    'receiverUid': null,
    'status': 'waiting',
    'offer': null,
    'answer': null,
    'createdAt': FieldValue.serverTimestamp(),
    'expiresAt': expiresAt,
  });
}

Future<SessionDoc?> getSession(String sid) async {
  final db = FirebaseService.db;
  final snap = await db.collection('sessions').doc(sid).get();
  if (!snap.exists) return null;
  return SessionDoc.fromMap(snap.data()!);
}

Future<SessionDoc> claimSession(String sid, String receiverUid) async {
  final db = FirebaseService.db;
  final ref = db.collection('sessions').doc(sid);

  return db.runTransaction((tx) async {
    final snap = await tx.get(ref);
    if (!snap.exists) throw Exception('Session not found');

    final data = snap.data()!;
    if (data['receiverUid'] != null) throw Exception('Session already claimed');
    if (data['status'] != 'waiting') throw Exception('Session not in waiting state');

    final expiresAt = data['expiresAt'] as Timestamp;
    if (expiresAt.millisecondsSinceEpoch < DateTime.now().millisecondsSinceEpoch) {
      throw Exception('Session expired');
    }

    tx.update(ref, {
      'receiverUid': receiverUid,
      'status': 'joined',
    });

    return SessionDoc(
      senderUid: data['senderUid'] as String,
      receiverUid: receiverUid,
      status: 'joined',
      offer: data['offer'] as Map<String, dynamic>?,
      answer: data['answer'] as Map<String, dynamic>?,
      createdAt: data['createdAt'] as Timestamp?,
      expiresAt: expiresAt,
    );
  });
}

Future<void> updateSessionOffer(String sid, Map<String, dynamic> offer) async {
  final db = FirebaseService.db;
  await db.collection('sessions').doc(sid).update({'offer': offer});
}

Future<void> updateSessionAnswer(String sid, Map<String, dynamic> answer) async {
  final db = FirebaseService.db;
  await db.collection('sessions').doc(sid).update({'answer': answer});
}

Future<void> updateSessionStatus(String sid, String status) async {
  final db = FirebaseService.db;
  await db.collection('sessions').doc(sid).update({'status': status});
}

// --- Candidate Management ---

Future<void> addCandidate(
  String sid,
  String from,
  String uid,
  Map<String, dynamic> candidate,
) async {
  final db = FirebaseService.db;
  await db.collection('sessions').doc(sid).collection('candidates').add({
    'from': from,
    'uid': uid,
    'data': candidate,
  });
}

StreamSubscription<DocumentSnapshot<Map<String, dynamic>>> onSessionChange(
  String sid,
  void Function(SessionDoc?) callback,
  {void Function(Object error, StackTrace stackTrace)? onError}
) {
  final db = FirebaseService.db;
  return db.collection('sessions').doc(sid).snapshots().listen((snap) {
    if (!snap.exists) {
      callback(null);
      return;
    }
    callback(SessionDoc.fromMap(snap.data()!));
  }, onError: onError);
}

StreamSubscription<QuerySnapshot<Map<String, dynamic>>> onCandidates(
  String sid,
  void Function(CandidateDoc) callback,
  {void Function(Object error, StackTrace stackTrace)? onError}
) {
  final db = FirebaseService.db;
  return db
      .collection('sessions')
      .doc(sid)
      .collection('candidates')
      .snapshots()
      .listen((snap) {
    for (final change in snap.docChanges) {
      if (change.type == DocumentChangeType.added) {
        final data = change.doc.data()!;
        callback(CandidateDoc(
          from: data['from'] as String,
          uid: data['uid'] as String,
          data: data['data'] as Map<String, dynamic>,
        ));
      }
    }
  }, onError: onError);
}

// --- Cleanup ---

Future<void> deleteSession(String sid) async {
  final db = FirebaseService.db;
  final sessionRef = db.collection('sessions').doc(sid);

  final candidatesSnap = await sessionRef.collection('candidates').get();
  for (final doc in candidatesSnap.docs) {
    await doc.reference.delete();
  }
  await sessionRef.delete();
}

// --- Diagnostics ---

Future<void> recordConnectionStats({
  required String candidateType,
  required String ipVersion,
  required bool success,
}) async {
  final db = FirebaseService.db;
  await db.collection('connectionStats').add({
    'candidateType': candidateType,
    'ipVersion': ipVersion,
    'success': success,
    'timestamp': FieldValue.serverTimestamp(),
  });
}
