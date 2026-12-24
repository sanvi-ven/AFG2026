import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/equipment_service.dart';
import '../../models/service_record.dart';
import 'broken_report_service.dart';
import 'equipment_meter_service.dart';
import 'equipment_service.dart';
import 'service_session_service.dart';
import 'shared_snapshots.dart';

/// manages service/maintenance records for Equipment units. Follows this
/// codebase's static-service + direct-Firestore convention. Writing a record
/// also stamps the parent unit's service fields (delegated to
/// [EquipmentService.updateUnitServiceInfo]) so the due-soon check has a single
/// place to look.
class ServiceRecordService {
  ServiceRecordService._();

  static final CollectionReference<Map<String, dynamic>> _collection =
      FirebaseFirestore.instance.collection('service_records');

  static String newServiceRecordId() => _collection.doc().id;

  /// all service records for one equipment item, newest first (sorted
  /// client-side to avoid a composite index, matching the other services).
  static Stream<List<ServiceRecord>> watchForEquipment(String equipmentId) {
    return _collection
        .where('equipmentId', isEqualTo: equipmentId)
        .sharedSnapshots()
        .map((snapshot) {
      final records = snapshot.docs
          .map((doc) => ServiceRecord.fromMap({...doc.data(), 'id': doc.id}))
          .toList();
      records.sort((a, b) => b.servicedDate.compareTo(a.servicedDate));
      return records;
    });
  }

  /// every service record (the overview needs them all to work out what's
  /// due; a small, slow-growing collection, shared across pages)
  static Stream<List<ServiceRecord>> watchAll() {
    return _collection.sharedSnapshots().map((snapshot) => snapshot.docs
        .map((doc) => ServiceRecord.fromMap({...doc.data(), 'id': doc.id}))
        .toList());
  }

  static Future<List<ServiceRecord>> fetchForEquipment(String equipmentId) async {
    final snap =
        await _collection.where('equipmentId', isEqualTo: equipmentId).get();
    return snap.docs
        .map((doc) => ServiceRecord.fromMap({...doc.data(), 'id': doc.id}))
        .toList();
  }

  /// finish a service session: writes ONE record with every checked task,
  /// files a broken report for each task marked needs attention (or adds it to
  /// the unit's open report), saves the session's hours to the meter, deletes
  /// the session and restamps the unit's service dates. Unchecked tasks are
  /// left out, so they stay due.
  ///
  /// [cost] is only saved for the owner (crew can't write costs).
  static Future<ServiceRecord> finishSession({
    required String equipmentId,
    required int unitNumber,
    required String role,
    required String actorId,
    required String actorName,
    List<ServicePartUsed> partsUsed = const [],
    double? cost,
    List<String> photoUrls = const [],
  }) async {
    final session = await ServiceSessionService.fetch(equipmentId, unitNumber);
    if (session == null) throw Exception('This service session has ended.');
    final checked = session.tasks.where((t) => t.isChecked).toList();
    if (checked.isEmpty) {
      throw Exception('Check off at least one task before finishing.');
    }

    final brokenIds = <String>[];
    for (final t in checked
        .where((t) => t.result == ServiceResult.needsAttention)) {
      final id = await BrokenReportService.flagFromService(
        equipmentId: equipmentId,
        unitNumber: unitNumber,
        serviceRecordId: session.recordId,
        serviceTaskId: t.taskId,
        note: t.note.isEmpty
            ? 'Found in service: ${t.taskName}'
            : 'Found in service: ${t.taskName}. ${t.note}',
        employeeId: actorId,
        employeeName: actorName,
      );
      if (!brokenIds.contains(id)) brokenIds.add(id);
    }

    final now = DateTime.now();
    final record = ServiceRecord(
      id: session.recordId,
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      servicedDate: now,
      note: session.notes,
      nextServiceMode: ServiceDueMode.plan,
      recordedByRole: role,
      recordedById: actorId,
      recordedByName: actorName,
      createdAt: now,
      meterHours: session.hours,
      taskResults: checked,
      partsUsed: partsUsed,
      cost: role == 'owner' ? cost : null,
      photoUrls: photoUrls,
      sessionId: ServiceSession.docId(equipmentId, unitNumber),
      brokenReportIds: brokenIds,
    );
    // a retried finish (the app died after this write last time) finds the
    // record already there: crew can't overwrite a record, so skip the write
    // and carry on with the steps that didn't run
    final recordRef = _collection.doc(record.id);
    if (!(await recordRef.get()).exists) {
      await recordRef.set(record.toMap());
    }

    // the hours entered at the start go on the meter, unless someone has
    // entered a newer, higher reading since. An owner's confirmed correction
    // (a lower reading) goes on as a correction.
    final hours = session.hours;
    if (hours != null) {
      final meter = await EquipmentMeterService.fetch(equipmentId, unitNumber);
      final correcting = session.correction &&
          role == 'owner' &&
          meter != null &&
          hours < meter.hours;
      if (meter == null || hours > meter.hours || correcting) {
        await EquipmentMeterService.updateUnitHours(
          equipmentId: equipmentId,
          unitNumber: unitNumber,
          hours: hours,
          correction: correcting,
          role: role,
          actorId: actorId,
          actorName: actorName,
          syncDates: false,
        );
      }
    }

    // restamp before deleting the session, so a crash in between leaves the
    // session to retry rather than stale dates
    await EquipmentService.syncUnitServiceDates(
        equipmentId: equipmentId, unitNumber: unitNumber);
    await ServiceSessionService.discard(equipmentId, unitNumber);
    return record;
  }

  /// log a service event on a unit. Computes [ServiceRecord.nextServiceDueDate]
  /// from the chosen mode, writes the record, then stamps the unit's service
  /// fields via [EquipmentService.updateUnitServiceInfo] (which also resets any
  /// prior due/snooze/notified state).
  ///
  /// Throws if the companion argument for the chosen [mode] is missing
  /// ([intervalDays] for intervalDays, [explicitNextDate] for explicitDate).
  static Future<void> logService({
    required String equipmentId,
    required int unitNumber,
    required DateTime servicedDate,
    required String note,
    required String mode,
    DateTime? explicitNextDate,
    int? intervalDays,
    required String recordedByRole,
    required String recordedById,
    required String recordedByName,
  }) async {
    final DateTime nextServiceDueDate;
    if (mode == ServiceDueMode.intervalDays) {
      if (intervalDays == null) {
        throw Exception(
            'An interval in days is required when logging service by interval.');
      }
      nextServiceDueDate = servicedDate.add(Duration(days: intervalDays));
    } else if (mode == ServiceDueMode.explicitDate) {
      if (explicitNextDate == null) {
        throw Exception(
            'A next-service date is required when logging service by date.');
      }
      nextServiceDueDate = explicitNextDate;
    } else {
      throw Exception('Unknown service-due mode "$mode".');
    }

    final id = newServiceRecordId();
    final record = ServiceRecord(
      id: id,
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      servicedDate: servicedDate,
      note: note.trim(),
      nextServiceMode: mode,
      nextServiceExplicitDate:
          mode == ServiceDueMode.explicitDate ? explicitNextDate : null,
      nextServiceIntervalDays:
          mode == ServiceDueMode.intervalDays ? intervalDays : null,
      nextServiceDueDate: nextServiceDueDate,
      recordedByRole: recordedByRole,
      recordedById: recordedById,
      recordedByName: recordedByName,
      createdAt: DateTime.now(),
    );
    await _collection.doc(id).set(record.toMap());

    await EquipmentService.updateUnitServiceInfo(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      lastServiceDate: servicedDate,
      nextServiceDueDate: nextServiceDueDate,
      // only persist a recurring interval on the unit when service was logged
      // by interval; an explicit one-off date leaves the interval untouched.
      serviceIntervalDays:
          mode == ServiceDueMode.intervalDays ? intervalDays : null,
      clearSnooze: true,
    );
  }
}
