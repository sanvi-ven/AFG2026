import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/owner_settings.dart';

/// manages owner company settings and branding stored in firestore
class OwnerSettingsService {
  OwnerSettingsService._();

  static const String _docId = 'default';
  static final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  static final CollectionReference<Map<String, dynamic>> _collection =
      _firestore.collection('owner_settings');

  /// fetch the current owner settings from firestore
  /// the cash discount to stamp on an estimate or invoice being created now
  /// (null when it's off, or settings can't be read)
  static Future<double?> cashDiscountNow() async {
    try {
      final pct = (await fetch()).cashDiscountPercent;
      return pct != null && pct > 0 && pct < 50 ? pct : null;
    } catch (_) {
      return null;
    }
  }

  /// whether new invoices go to clients by themselves (off if settings can't
  /// be read)
  static Future<bool> autoSendInvoicesNow() async {
    try {
      return (await fetch()).autoSendInvoices;
    } catch (_) {
      return false;
    }
  }

  static Future<OwnerSettings> fetch() async {
    final snapshot = await _collection.doc(_docId).get();
    final data = snapshot.data();
    if (data == null) {
      return OwnerSettings.empty();
    }
    return OwnerSettings.fromMap(data);
  }

  /// save owner settings to firestore
  static Future<OwnerSettings> save(OwnerSettings settings) async {
    final payload = settings.toMap()
      ..addAll({'updated_at': FieldValue.serverTimestamp()});

    await _collection.doc(_docId).set(payload, SetOptions(merge: true));
    return fetch();
  }
}
