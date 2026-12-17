import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/comms_entry.dart';
import 'shared_snapshots.dart';

/// read-only view of the conversation log (owner only in firestore.rules).
/// Entries are written by the backend from Quo, the info@ Gmail log, and
/// Anchor's own sends; the app never writes here.
class CommsLogService {
  CommsLogService._();

  static final _collection = FirebaseFirestore.instance.collection('comms_log');

  /// equality-only query + client-side sort, so no composite index is needed
  static Stream<List<CommsEntry>> _watch(String field, String id) {
    return _collection.where(field, isEqualTo: id).sharedSnapshots().map((snapshot) {
      final entries = snapshot.docs
          .map((doc) => CommsEntry.fromMap({...doc.data(), 'id': doc.id}))
          .toList()
        ..sort((a, b) => a.at.compareTo(b.at));
      return entries;
    });
  }

  static Stream<List<CommsEntry>> watchForRequest(String requestId) => _watch('requestId', requestId);

  static Stream<List<CommsEntry>> watchForClient(String clientId) => _watch('clientId', clientId);
}
