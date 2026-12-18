/// Firebase initialization, anonymous auth, and Firestore access.
library;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

import 'firebase_options.dart';

class FirebaseService {
  static bool _initialized = false;
  static FirebaseFirestore? _db;
  static FirebaseAuth? _auth;

  static Future<void> initialize() async {
    if (_initialized) return;
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
    _db = FirebaseFirestore.instance;
    _auth = FirebaseAuth.instance;
    // Always ensure an authenticated user so Firestore rules pass.
    // If no existing session (first launch or after logout), sign in anonymously.
    if (_auth!.currentUser == null) {
      await _auth!.signInAnonymously();
    }
    _initialized = true;
  }

  static FirebaseFirestore get db {
    if (_db == null) throw StateError('Firebase not initialized');
    return _db!;
  }

  static FirebaseAuth get auth {
    if (_auth == null) throw StateError('Firebase not initialized');
    return _auth!;
  }

  static Future<String> ensureAnonymousAuth() async {
    await initialize();
    final currentUser = auth.currentUser;
    if (currentUser != null) return currentUser.uid;
    final cred = await auth.signInAnonymously();
    return cred.user!.uid;
  }
}
