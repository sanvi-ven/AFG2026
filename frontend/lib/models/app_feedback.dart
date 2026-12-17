import 'package:cloud_firestore/cloud_firestore.dart';

/// one piece of "what held you back" feedback about the app, from the owner,
/// an employee or a client (`app_feedback` collection; anyone signed in can
/// file one as themselves, only the owner reads them).
class AppFeedback {
  const AppFeedback({
    required this.id,
    required this.role,
    required this.authorId,
    required this.authorName,
    required this.text,
    required this.area,
    required this.status,
    required this.createdAt,
  });

  final String id;

  /// owner | employee | client
  final String role;

  /// 'owner', or the employee's/client's profile id
  final String authorId;
  final String authorName;
  final String text;

  /// the page they were on when they sent it (prefilled, editable)
  final String area;

  /// new | done
  final String status;
  final DateTime createdAt;

  bool get isDone => status == 'done';

  factory AppFeedback.fromMap(String id, Map<String, dynamic> map) {
    final created = map['createdAt'];
    return AppFeedback(
      id: id,
      role: (map['role'] as String? ?? '').trim(),
      authorId: (map['authorId'] as String? ?? '').trim(),
      authorName: (map['authorName'] as String? ?? '').trim(),
      text: (map['text'] as String? ?? '').trim(),
      area: (map['area'] as String? ?? '').trim(),
      status: (map['status'] as String? ?? 'new').trim(),
      createdAt: created is Timestamp ? created.toDate() : DateTime.now(),
    );
  }
}
