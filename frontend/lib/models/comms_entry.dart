import 'package:cloud_firestore/cloud_firestore.dart';

/// one text, call or email with a lead or client, copied into Anchor's
/// log (comms_log). Written only by the backend; the conversation itself
/// happens on the real platform (Quo for texts/calls, info@ for email).
class CommsEntry {
  const CommsEntry({
    required this.id,
    required this.channel,
    required this.direction,
    required this.body,
    required this.at,
    this.subject = '',
    this.sentBy = '',
    this.kind = '',
  });

  final String id;

  /// 'text', 'email' or 'call'
  final String channel;

  /// 'inbound' (from the lead/client) or 'outbound'
  final String direction;
  final String body;
  final DateTime at;
  final String subject;

  /// outbound only: 'anchor' (automatic first reply), 'claude', 'owner'
  final String sentBy;

  /// 'first_contact', 'follow_up', 'reply', 'message' or 'call'
  final String kind;

  bool get isInbound => direction == 'inbound';

  String get senderLabel => isInbound
      ? 'Them'
      : switch (sentBy) {
          'anchor' => 'Anchor (automatic)',
          'claude' => 'Claude',
          'owner' => 'You',
          _ => 'Us',
        };

  factory CommsEntry.fromMap(Map<String, dynamic> map) {
    final at = map['at'];
    return CommsEntry(
      id: (map['id'] as String? ?? '').trim(),
      channel: (map['channel'] as String? ?? 'text').trim(),
      direction: (map['direction'] as String? ?? 'inbound').trim(),
      body: (map['body'] as String? ?? '').trim(),
      at: at is Timestamp ? at.toDate() : DateTime.tryParse('$at') ?? DateTime.now(),
      subject: (map['subject'] as String? ?? '').trim(),
      sentBy: (map['sentBy'] as String? ?? '').trim(),
      kind: (map['kind'] as String? ?? '').trim(),
    );
  }
}
