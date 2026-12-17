import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/app_notification.dart';
import 'shared_snapshots.dart';

/// manages in-app notifications (reminders, alerts) for owner/client/employee recipients
class NotificationService {
  NotificationService._();

  static final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  static final CollectionReference<Map<String, dynamic>> _collection =
      _firestore.collection('notifications');

  // one live unread-count listener per recipient for the whole app session
  static final Map<String, _UnreadCounter> _unread = {};

  /// unread count for the top-bar bell. The bell is on every page, and a
  /// listener per page re-read every notification ever sent on each page
  /// change (the Firebase project is on the free plan, 50k reads a day). So
  /// this listens once, to unread ones only, and every bell shares it.
  static int? latestUnreadCount(String recipientRole, String recipientId) =>
      _unread['$recipientRole/$recipientId']?.latest;

  static Stream<int> watchUnreadCount(String recipientRole, String recipientId) {
    final key = '$recipientRole/$recipientId';
    final counter = _unread.putIfAbsent(key, () {
      final c = _UnreadCounter();
      c.subscription = _collection
          .where('recipientRole', isEqualTo: recipientRole)
          .where('recipientId', isEqualTo: recipientId)
          .where('isRead', isEqualTo: false)
          .sharedSnapshots()
          .listen((snapshot) {
        c.latest = snapshot.docs.length;
        c.controller.add(c.latest!);
      }, onError: (Object _) {
        // e.g. signed out: drop it so the next sign-in starts fresh
        c.subscription?.cancel();
        _unread.remove(key);
      });
      return c;
    });
    return counter.controller.stream;
  }

  /// stream all notifications for one recipient, newest first
  static Stream<List<AppNotification>> watchForRecipient(String recipientRole, String recipientId) {
    return _collection
        .where('recipientRole', isEqualTo: recipientRole)
        .where('recipientId', isEqualTo: recipientId)
        .sharedSnapshots()
        .map((snapshot) {
      final notifications =
          snapshot.docs.map((doc) => AppNotification.fromMap({...doc.data(), 'id': doc.id})).toList();
      notifications.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return notifications;
    });
  }

  static Future<void> create({
    required String recipientRole,
    required String recipientId,
    required String type,
    required String title,
    required String body,
    String? relatedId,
  }) async {
    final doc = _collection.doc();
    final notification = AppNotification(
      id: doc.id,
      recipientRole: recipientRole,
      recipientId: recipientId,
      type: type,
      title: title,
      body: body,
      relatedId: relatedId,
      createdAt: DateTime.now(),
    );
    await doc.set(notification.toMap());
  }

  static Future<void> markRead(String id) async {
    await _collection.doc(id).set({'isRead': true}, SetOptions(merge: true));
  }

  static Future<void> markAllRead(String recipientRole, String recipientId) async {
    final snapshot = await _collection
        .where('recipientRole', isEqualTo: recipientRole)
        .where('recipientId', isEqualTo: recipientId)
        .where('isRead', isEqualTo: false)
        .get();
    if (snapshot.docs.isEmpty) return;

    final batch = _firestore.batch();
    for (final doc in snapshot.docs) {
      batch.set(doc.reference, {'isRead': true}, SetOptions(merge: true));
    }
    await batch.commit();
  }
}

class _UnreadCounter {
  final StreamController<int> controller = StreamController<int>.broadcast();
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? subscription;
  int? latest;
}
