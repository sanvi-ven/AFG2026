import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/app_feedback.dart';
import '../../models/app_notification.dart';
import '../state/client_session.dart';
import '../state/employee_session.dart';
import 'notification_service.dart';
import 'shared_snapshots.dart';

/// "what held you back" feedback (see AppFeedback). Rules pin the author to
/// the signed-in user, so one person can't file feedback as someone else.
class FeedbackService {
  FeedbackService._();

  static final _collection = FirebaseFirestore.instance.collection('app_feedback');

  static ({String id, String name}) _author(String role) {
    if (role == 'owner') return (id: 'owner', name: 'Owner');
    if (role == 'employee') {
      final p = EmployeeSession.profile.value;
      return (id: p?.employeeId ?? '', name: p?.fullName ?? 'Employee');
    }
    final p = ClientSession.profile.value;
    return (id: p?.signupId ?? '', name: p?.fullName ?? 'Client');
  }

  static Future<void> submit({
    required String role,
    required String text,
    required String area,
  }) async {
    final author = _author(role);
    if (author.id.isEmpty) {
      throw Exception('Sign in again to send feedback.');
    }
    final doc = _collection.doc();
    await doc.set({
      'id': doc.id,
      'role': role,
      'authorId': author.id,
      'authorName': author.name,
      'text': text.trim(),
      'area': area.trim(),
      'status': 'new',
      'createdAt': FieldValue.serverTimestamp(),
    });
    if (role != 'owner') {
      // best effort: the feedback itself is already saved
      try {
        final preview = text.trim().length > 140
            ? '${text.trim().substring(0, 140)}...'
            : text.trim();
        await NotificationService.create(
          recipientRole: 'owner',
          recipientId: ownerNotificationRecipientId,
          type: NotificationType.appFeedback,
          title: 'App feedback from ${author.name} ($role)',
          body: preview,
          relatedId: doc.id,
        );
      } catch (_) {}
    }
  }

  /// owner: everything, newest first
  static Stream<List<AppFeedback>> watchAll() {
    return _collection.sharedSnapshots().map((snapshot) {
      final items = snapshot.docs
          .map((doc) => AppFeedback.fromMap(doc.id, doc.data()))
          .toList();
      items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return items;
    });
  }

  static Future<void> setDone(String id, bool done) =>
      _collection.doc(id).update({'status': done ? 'done' : 'new'});

  static Future<void> delete(String id) => _collection.doc(id).delete();
}
