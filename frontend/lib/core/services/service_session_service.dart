import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/equipment_service.dart';
import '../../models/service_due.dart';
import 'equipment_meter_service.dart';
import 'service_record_service.dart';
import 'shared_snapshots.dart';

/// service checklists in progress (`service_sessions/{equipmentId}_{unit}`):
/// one open session per unit, saved on every tap so closing the app loses
/// nothing. [ServiceRecordService.finishSession] turns one into a record.
class ServiceSessionService {
  ServiceSessionService._();

  static final CollectionReference<Map<String, dynamic>> _collection =
      FirebaseFirestore.instance.collection('service_sessions');

  static DocumentReference<Map<String, dynamic>> _ref(
          String equipmentId, int unitNumber) =>
      _collection.doc(ServiceSession.docId(equipmentId, unitNumber));

  /// the unit's open session, or null
  static Stream<ServiceSession?> watch(String equipmentId, int unitNumber) {
    return _ref(equipmentId, unitNumber).sharedSnapshots().map(
        (doc) => doc.exists ? ServiceSession.fromMap(doc.data()!) : null);
  }

  static Future<ServiceSession?> fetch(String equipmentId, int unitNumber) async {
    final doc = await _ref(equipmentId, unitNumber).get();
    return doc.exists ? ServiceSession.fromMap(doc.data()!) : null;
  }

  /// every open session (to show "in progress" on the overview)
  static Stream<List<ServiceSession>> watchAll() {
    return _collection.sharedSnapshots().map((snap) =>
        snap.docs.map((d) => ServiceSession.fromMap(d.data())).toList());
  }

  /// the tasks a session starts with. "What's due": overdue and due soon.
  /// "Full baseline": every active task. Both in urgency, then plan, order.
  static List<ServiceTask> tasksFor(String mode, ServiceUnitDue due) {
    return [
      for (final (task, taskDue) in due.tasks)
        if (mode == ServiceSessionMode.baseline || taskDue.isDue) task,
    ];
  }

  /// start a session. Refuses if one is already open (resume it instead) or
  /// there are no tasks. [hours] is checked like any meter reading (crew
  /// can't enter less than the meter shows); it's saved to the meter when
  /// the session finishes.
  static Future<ServiceSession> start({
    required String equipmentId,
    required int unitNumber,
    required String mode,
    required List<ServiceTask> tasks,
    double? hours,
    bool correction = false,
    required String role,
    required String actorId,
    required String actorName,
  }) async {
    if (tasks.isEmpty) {
      throw Exception(mode == ServiceSessionMode.due
          ? 'Nothing is due. Start a full baseline instead.'
          : 'This unit has no active tasks yet.');
    }
    if (hours != null) {
      final meter = await EquipmentMeterService.fetch(equipmentId, unitNumber);
      final error = validateMeterReading(
        previousHours: meter?.hours,
        newHours: hours,
        isOwner: role == 'owner',
        correction: correction,
      );
      if (error != null) throw Exception(error);
    }
    final now = DateTime.now();
    final session = ServiceSession(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      mode: mode,
      hours: hours,
      tasks: [
        for (final t in tasks)
          ServiceTaskResult(taskId: t.id, taskName: t.name),
      ],
      startedAt: now,
      updatedAt: now,
      startedByRole: role,
      startedById: actorId,
      startedByName: actorName,
      recordId: ServiceRecordService.newServiceRecordId(),
    );
    final ref = _ref(equipmentId, unitNumber);
    await FirebaseFirestore.instance.runTransaction((tx) async {
      final existing = await tx.get(ref);
      if (existing.exists) {
        throw Exception('A service is already in progress on this unit.');
      }
      tx.set(ref, {...session.toMap(), 'correction': correction});
    });
    return session;
  }

  /// save one task's result, note or photos (a transaction, so two phones
  /// checking different tasks don't overwrite each other)
  static Future<void> saveTask({
    required String equipmentId,
    required int unitNumber,
    required ServiceTaskResult result,
  }) async {
    final ref = _ref(equipmentId, unitNumber);
    await FirebaseFirestore.instance.runTransaction((tx) async {
      final doc = await tx.get(ref);
      if (!doc.exists) throw Exception('This service session has ended.');
      final session = ServiceSession.fromMap(doc.data()!);
      final tasks = [
        for (final t in session.tasks)
          t.taskId == result.taskId ? result : t,
      ];
      tx.update(ref, {
        'tasks': tasks.map((t) => t.toMap()).toList(),
        'updatedAt': DateTime.now(),
      });
    });
  }

  /// save the session's overall notes
  static Future<void> saveNotes({
    required String equipmentId,
    required int unitNumber,
    required String notes,
  }) =>
      _ref(equipmentId, unitNumber)
          .update({'notes': notes.trim(), 'updatedAt': DateTime.now()});

  /// throw a session away without writing a record
  static Future<void> discard(String equipmentId, int unitNumber) =>
      _ref(equipmentId, unitNumber).delete();
}
