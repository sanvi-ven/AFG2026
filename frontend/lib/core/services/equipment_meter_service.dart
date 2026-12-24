import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/equipment_service.dart';
import '../../models/service_due.dart';
import 'equipment_service.dart';
import 'shared_snapshots.dart';

/// hour meters (`equipment_meters`, one doc per unit) and their reading log
/// (`meter_readings`). Every hours update writes both in one batch; the rules
/// stop crew from lowering a meter, and only the owner can record a
/// correction.
class EquipmentMeterService {
  EquipmentMeterService._();

  static final FirebaseFirestore _db = FirebaseFirestore.instance;
  static final CollectionReference<Map<String, dynamic>> _meters =
      _db.collection('equipment_meters');
  static final CollectionReference<Map<String, dynamic>> _readings =
      _db.collection('meter_readings');

  /// every unit's meter, keyed by [EquipmentMeter.docId]. A handful of docs,
  /// shared across pages.
  static Stream<Map<String, EquipmentMeter>> watchAll() {
    return _meters.sharedSnapshots().map((snap) => {
          for (final doc in snap.docs)
            doc.id: EquipmentMeter.fromMap(doc.data()),
        });
  }

  static Stream<EquipmentMeter?> watchFor(String equipmentId, int unitNumber) {
    return _meters
        .doc(EquipmentMeter.docId(equipmentId, unitNumber))
        .sharedSnapshots()
        .map((doc) => doc.exists ? EquipmentMeter.fromMap(doc.data()!) : null);
  }

  static Future<EquipmentMeter?> fetch(String equipmentId, int unitNumber) async {
    final doc =
        await _meters.doc(EquipmentMeter.docId(equipmentId, unitNumber)).get();
    return doc.exists ? EquipmentMeter.fromMap(doc.data()!) : null;
  }

  /// a unit's readings, newest first
  static Stream<List<MeterReading>> watchReadings(
      String equipmentId, int unitNumber) {
    return _readings
        .where('equipmentId', isEqualTo: equipmentId)
        .sharedSnapshots()
        .map((snap) {
      final rows = snap.docs
          .map((d) => MeterReading.fromMap({...d.data(), 'id': d.id}))
          .where((r) => r.unitNumber == unitNumber)
          .toList()
        ..sort((a, b) => b.at.compareTo(a.at));
      return rows;
    });
  }

  /// record a new reading and set the unit's meter. Throws with a readable
  /// message if [validateMeterReading] refuses it (crew can't go lower; the
  /// owner must pass [correction] to go lower).
  ///
  /// [role] is 'owner' or 'employee'; [actorId] is 'owner' for the owner,
  /// else the employee's profile id (the rules pin it).
  static Future<MeterReading> updateUnitHours({
    required String equipmentId,
    required int unitNumber,
    required double hours,
    bool correction = false,
    required String role,
    required String actorId,
    required String actorName,
    bool syncDates = true,
  }) async {
    final previous = await fetch(equipmentId, unitNumber);
    final error = validateMeterReading(
      previousHours: previous?.hours,
      newHours: hours,
      isOwner: role == 'owner',
      correction: correction,
    );
    if (error != null) throw Exception(error);

    final now = DateTime.now();
    final readingRef = _readings.doc();
    final reading = MeterReading(
      id: readingRef.id,
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      hours: hours,
      previousHours: previous?.hours,
      correction: previous != null && hours < previous.hours && correction,
      at: now,
      recordedByRole: role,
      recordedById: actorId,
      recordedByName: actorName,
    );
    final meter = EquipmentMeter(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      hours: hours,
      updatedAt: now,
      updatedByRole: role,
      updatedById: actorId,
      updatedByName: actorName,
      readingId: readingRef.id,
    );
    final batch = _db.batch()
      ..set(readingRef, reading.toMap())
      ..set(_meters.doc(EquipmentMeter.docId(equipmentId, unitNumber)),
          meter.toMap());
    await batch.commit();

    // a new hour count can change what's due; keep the unit's legacy
    // next-service date in step (best effort, never fails the reading).
    // finishSession passes syncDates: false and syncs once itself.
    if (syncDates) {
      try {
        await EquipmentService.syncUnitServiceDates(
            equipmentId: equipmentId, unitNumber: unitNumber);
      } catch (_) {}
    }
    return reading;
  }

  /// the current meter, as hours (null when never entered)
  static double? hoursOf(EquipmentMeter? meter) => meter?.hours;

  /// "630 h" or "No hours yet"
  static String label(EquipmentMeter? meter) =>
      meter == null ? 'No hours yet' : formatServiceHours(meter.hours);
}
