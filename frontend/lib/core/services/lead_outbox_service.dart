import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/queued_lead_message.dart';
import 'shared_snapshots.dart';

/// the owner's side of the lead send queue. The backend creates and sends
/// these (lead_outbox_service.py); the owner can only cancel, edit, or move
/// up a message that is still queued (firestore.rules enforces both).
class LeadOutboxService {
  LeadOutboxService._();

  static final _collection =
      FirebaseFirestore.instance.collection('lead_outbox');

  static Stream<List<QueuedLeadMessage>> watchQueued() {
    return _collection
        .where('status', isEqualTo: 'queued')
        .sharedSnapshots()
        .map((snapshot) {
      return snapshot.docs
          .map((d) => QueuedLeadMessage.fromMap({...d.data(), 'id': d.id}))
          .toList()
        ..sort((a, b) => a.sendAt.compareTo(b.sendAt));
    });
  }

  static Future<void> cancel(String id) => _collection.doc(id).update({
        'status': 'cancelled',
        'cancelledBy': 'owner',
        'cancelledAt': FieldValue.serverTimestamp(),
      });

  /// goes out on the sender's next run (every 5 minutes, 8am–8pm)
  static Future<void> sendNow(String id) =>
      _collection.doc(id).update({'sendAt': Timestamp.now()});

  static Future<void> edit(String id,
          {required String body, String? subject}) =>
      _collection.doc(id).update({
        'body': body.trim(),
        if (subject != null) 'subject': subject.trim(),
        'editedByOwner': true,
      });
}
