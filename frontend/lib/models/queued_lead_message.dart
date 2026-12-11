import 'package:cloud_firestore/cloud_firestore.dart';

/// a message to a lead that Claude wrote and Anchor will send unless the
/// owner cancels it (backend lead_outbox_service.py, collection lead_outbox)
class QueuedLeadMessage {
  const QueuedLeadMessage({
    required this.id,
    required this.requestId,
    required this.leadName,
    required this.channel,
    required this.kind,
    required this.body,
    required this.subject,
    required this.note,
    required this.status,
    required this.queuedAt,
    required this.sendAt,
    required this.editedByOwner,
  });

  final String id;
  final String requestId;
  final String leadName;
  final String channel; // text | email
  final String kind; // first_contact | follow_up | reply
  final String body;
  final String subject;
  final String note;
  final String status;
  final DateTime queuedAt;
  final DateTime sendAt;
  final bool editedByOwner;

  bool get isEmail => channel == 'email';

  String get kindLabel => switch (kind) {
        'first_contact' => 'First reply',
        'follow_up' => 'Follow-up',
        _ => 'Reply',
      };

  static DateTime _date(dynamic value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value) ?? DateTime.now();
    return DateTime.now();
  }

  factory QueuedLeadMessage.fromMap(Map<String, dynamic> map) =>
      QueuedLeadMessage(
        id: map['id'] as String? ?? '',
        requestId: map['requestId'] as String? ?? '',
        leadName: map['leadName'] as String? ?? '',
        channel: map['channel'] as String? ?? 'text',
        kind: map['kind'] as String? ?? 'reply',
        body: map['body'] as String? ?? '',
        subject: map['subject'] as String? ?? '',
        note: map['note'] as String? ?? '',
        status: map['status'] as String? ?? 'queued',
        queuedAt: _date(map['queuedAt']),
        sendAt: _date(map['sendAt']),
        editedByOwner: map['editedByOwner'] as bool? ?? false,
      );
}
