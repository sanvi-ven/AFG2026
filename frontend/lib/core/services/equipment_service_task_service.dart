import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/equipment.dart';
import '../../models/equipment_service.dart';
import '../../models/service_due.dart';
import '../../models/service_record.dart';
import 'shared_snapshots.dart';

/// the maintenance plan: one `equipment_service_tasks` doc per task per unit.
/// Staff read; only the owner writes (firestore.rules).
class EquipmentServiceTaskService {
  EquipmentServiceTaskService._();

  static final CollectionReference<Map<String, dynamic>> _collection =
      FirebaseFirestore.instance.collection('equipment_service_tasks');

  static String newTaskId() => _collection.doc().id;

  /// every task on every unit (a few dozen docs), shared across pages. Sorted
  /// by sortOrder.
  static Stream<List<ServiceTask>> watchAll() {
    return _collection.sharedSnapshots().map(_sorted);
  }

  /// one item's tasks, all units
  static Stream<List<ServiceTask>> watchForEquipment(String equipmentId) {
    return _collection
        .where('equipmentId', isEqualTo: equipmentId)
        .sharedSnapshots()
        .map(_sorted);
  }

  static Future<List<ServiceTask>> fetchForEquipment(String equipmentId) async {
    final snap =
        await _collection.where('equipmentId', isEqualTo: equipmentId).get();
    return _sorted(snap);
  }

  static List<ServiceTask> _sorted(QuerySnapshot<Map<String, dynamic>> snap) {
    final rows = snap.docs
        .map((d) => ServiceTask.fromMap({...d.data(), 'id': d.id}))
        .toList()
      ..sort((a, b) {
        final byUnit = a.unitNumber.compareTo(b.unitNumber);
        return byUnit != 0 ? byUnit : a.sortOrder.compareTo(b.sortOrder);
      });
    return rows;
  }

  /// check a task the way the app and the MCP tool both do. Returns an error
  /// message or null.
  static String? validate(ServiceTask task) {
    if (task.name.trim().isEmpty) return 'Give the task a name.';
    if (task.intervalHours != null && task.intervalHours! <= 0) {
      return 'The hour interval must be more than 0.';
    }
    if (task.intervalDays != null && task.intervalDays! <= 0) {
      return 'The day interval must be more than 0.';
    }
    if (task.firstDueHours != null && task.firstDueHours! <= 0) {
      return 'First-due hours must be more than 0.';
    }
    for (final p in task.parts) {
      if (p.name.trim().isEmpty) return 'Every part needs a name.';
      if (p.quantity != null && p.quantity! <= 0) {
        return 'Part quantities must be more than 0.';
      }
    }
    return null;
  }

  /// create or replace a task (owner)
  static Future<void> save(ServiceTask task) async {
    final error = validate(task);
    if (error != null) throw Exception(error);
    final id = task.id.isEmpty ? newTaskId() : task.id;
    final now = DateTime.now();
    await _collection.doc(id).set({
      ...task.toMap(),
      'id': id,
      'name': task.name.trim(),
      'createdAt': task.createdAt ?? now,
      'updatedAt': now,
    });
  }

  static Future<void> setActive(String taskId, bool active) =>
      _collection.doc(taskId).update({'active': active, 'updatedAt': DateTime.now()});

  /// save a new order: [orderedIds] top to bottom
  static Future<void> reorder(List<String> orderedIds) async {
    final batch = FirebaseFirestore.instance.batch();
    final now = DateTime.now();
    for (var i = 0; i < orderedIds.length; i++) {
      batch.update(_collection.doc(orderedIds[i]),
          {'sortOrder': (i + 1) * 10, 'updatedAt': now});
    }
    await batch.commit();
  }

  /// copy a unit's plan onto another unit (same or another item). Tasks the
  /// target already has (same name) are skipped. Copies start with no
  /// history. Returns how many were copied.
  static Future<int> copyPlan({
    required String fromEquipmentId,
    required int fromUnit,
    required String toEquipmentId,
    required int toUnit,
  }) async {
    if (fromEquipmentId == toEquipmentId && fromUnit == toUnit) {
      throw Exception('Pick a different unit to copy to.');
    }
    final source = (await fetchForEquipment(fromEquipmentId))
        .where((t) => t.unitNumber == fromUnit)
        .toList();
    final target = (await fetchForEquipment(toEquipmentId))
        .where((t) => t.unitNumber == toUnit)
        .toList();
    final have = target.map((t) => t.name.toLowerCase()).toSet();
    var order = target.fold<int>(0, (m, t) => t.sortOrder > m ? t.sortOrder : m);
    final batch = FirebaseFirestore.instance.batch();
    final now = DateTime.now();
    var copied = 0;
    for (final t in source) {
      if (have.contains(t.name.toLowerCase())) continue;
      order += 10;
      final id = newTaskId();
      batch.set(_collection.doc(id), {
        ...t.copyWith(
                id: id,
                equipmentId: toEquipmentId,
                unitNumber: toUnit,
                sortOrder: order)
            .toMap(),
        'createdAt': now,
        'updatedAt': now,
      });
      copied++;
    }
    if (copied > 0) await batch.commit();
    return copied;
  }

  /// what's due on one unit, from its tasks, records and meter. The single
  /// entry point screens and the reminder check use.
  static ServiceUnitDue evaluateUnit({
    required EquipmentUnit unit,
    required List<ServiceTask> tasks,
    required List<ServiceRecord> records,
    required EquipmentMeter? meter,
    required ServiceSeason season,
    DateTime? today,
  }) {
    final unitTasks = tasks.where((t) => t.unitNumber == unit.unitNumber).toList();
    final unitRecords =
        records.where((r) => r.unitNumber == unit.unitNumber).toList();
    final forDue = unitRecords.map((r) => r.forDue).toList();
    DateTime? lastRecord;
    for (final r in unitRecords) {
      if (lastRecord == null || r.servicedDate.isAfter(lastRecord)) {
        lastRecord = r.servicedDate;
      }
    }
    return evaluateServiceUnit(
      tasks: unitTasks,
      lastDoneByTask: {
        for (final t in unitTasks) t.id: lastServiceDone(t.id, forDue),
      },
      hasHourMeter: unit.hasHourMeter,
      currentHours: meter?.hours,
      hoursUpdatedAt: meter?.updatedAt,
      today: today ?? DateTime.now(),
      season: season,
      lastRecordDate: lastRecord,
    );
  }

  /// whether a unit shows on the service screens: it has an hour meter or at
  /// least one task
  static bool isTracked(EquipmentUnit unit, Iterable<ServiceTask> allTasks,
          String equipmentId) =>
      unit.hasHourMeter ||
      allTasks.any(
          (t) => t.equipmentId == equipmentId && t.unitNumber == unit.unitNumber);
}
