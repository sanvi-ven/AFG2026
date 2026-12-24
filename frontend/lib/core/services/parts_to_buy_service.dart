import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/equipment_service.dart';
import 'shared_snapshots.dart';

/// the parts list (`parts_to_buy`). Owner only: it has prices.
class PartsToBuyService {
  PartsToBuyService._();

  static final CollectionReference<Map<String, dynamic>> _collection =
      FirebaseFirestore.instance.collection('parts_to_buy');

  static String newId() => _collection.doc().id;

  /// every part, by name
  static Stream<List<PartToBuy>> watchAll() {
    return _collection.sharedSnapshots().map((snap) {
      final rows = snap.docs
          .map((d) => PartToBuy.fromMap({...d.data(), 'id': d.id}))
          .toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      return rows;
    });
  }

  /// create or replace a part (the id is kept; createdAt too when known)
  static Future<void> save(PartToBuy part) async {
    final id = part.id.isEmpty ? newId() : part.id;
    await _collection.doc(id).set({
      ...part.toMap(),
      'id': id,
      'updatedAt': DateTime.now(),
    });
  }

  static Future<void> setStatus(String id, String status) async {
    if (!PartStatus.all.contains(status)) {
      throw Exception('Unknown part status "$status".');
    }
    await _collection
        .doc(id)
        .update({'status': status, 'updatedAt': DateTime.now()});
  }

  static Future<void> delete(String id) => _collection.doc(id).delete();

  /// the running total of everything still to buy (price × quantity)
  static double buyTotal(Iterable<PartToBuy> parts) => parts
      .where((p) => p.status == PartStatus.buy)
      .fold(0.0, (total, p) => total + p.lineTotal);
}
