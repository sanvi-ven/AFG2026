import 'package:cloud_firestore/cloud_firestore.dart';

import 'equipment_service.dart';

/// a top-level record of one service/maintenance event on a specific Equipment
/// unit (oil change, blade swap, etc.). Unbounded history + cross-equipment
/// queries mean this is a top-level Firestore collection (matching TimeEntry /
/// BrokenReport), not embedded on the parent doc.
///
/// The "next service due" can be entered two ways ([ServiceDueMode]): an
/// explicit calendar date, or an interval in days from the serviced date.
/// Whichever way it's entered, [nextServiceDueDate] is always computed and
/// stored at write time — that's the single field the due-soon check compares
/// against "now".
class ServiceRecord {
  const ServiceRecord({
    required this.id,
    required this.equipmentId,
    required this.unitNumber,
    required this.servicedDate,
    required this.note,
    required this.nextServiceMode,
    this.nextServiceExplicitDate,
    this.nextServiceIntervalDays,
    this.nextServiceDueDate,
    required this.recordedByRole,
    required this.recordedById,
    required this.recordedByName,
    required this.createdAt,
    this.meterHours,
    this.taskResults = const [],
    this.partsUsed = const [],
    this.cost,
    this.photoUrls = const [],
    this.sessionId = '',
    this.brokenReportIds = const [],
  });

  final String id;
  final String equipmentId;
  final int unitNumber;
  final DateTime servicedDate;
  final String note;

  /// [ServiceDueMode.explicitDate] or [ServiceDueMode.intervalDays]
  final String nextServiceMode;

  /// set iff [nextServiceMode] == [ServiceDueMode.explicitDate]
  final DateTime? nextServiceExplicitDate;

  /// set iff [nextServiceMode] == [ServiceDueMode.intervalDays]
  final int? nextServiceIntervalDays;

  /// computed + stored at write time — the date the unit is next due by days.
  /// Null on a service-plan record when nothing is due by date
  /// ([ServiceDueMode.plan]).
  final DateTime? nextServiceDueDate;

  /// 'owner' or 'employee' — who logged the service
  final String recordedByRole;
  final String recordedById;
  final String recordedByName;
  final DateTime createdAt;

  // service sessions (added 2026-12-24). Older one-line records leave these
  // empty. Last-done values for plan tasks come from [taskResults].
  final double? meterHours;
  final List<ServiceTaskResult> taskResults;
  final List<ServicePartUsed> partsUsed;

  /// owner-only: crew can't write a cost (enforced in firestore.rules)
  final double? cost;
  final List<String> photoUrls;
  final String sessionId;
  final List<String> brokenReportIds;

  /// this record reduced to what the due logic needs
  ({DateTime date, double? hours, Map<String, String> results}) get forDue => (
        date: servicedDate,
        hours: meterHours,
        results: {
          for (final r in taskResults)
            if (r.result != null) r.taskId: r.result!,
        },
      );

  /// create a service record from firestore map data
  factory ServiceRecord.fromMap(Map<String, dynamic> map) {
    DateTime readDate(dynamic value) {
      if (value is Timestamp) return value.toDate();
      if (value is String) return DateTime.tryParse(value) ?? DateTime.now();
      return DateTime.now();
    }

    DateTime? readNullableDate(dynamic value) {
      if (value == null) return null;
      if (value is Timestamp) return value.toDate();
      if (value is String) return DateTime.tryParse(value);
      return null;
    }

    return ServiceRecord(
      id: (map['id'] as String? ?? '').trim(),
      equipmentId: (map['equipmentId'] as String? ?? '').trim(),
      unitNumber: (map['unitNumber'] as num?)?.toInt() ?? 0,
      servicedDate: readDate(map['servicedDate']),
      note: (map['note'] as String? ?? '').trim(),
      nextServiceMode:
          (map['nextServiceMode'] as String? ?? ServiceDueMode.intervalDays)
              .trim(),
      nextServiceExplicitDate: readNullableDate(map['nextServiceExplicitDate']),
      nextServiceIntervalDays:
          (map['nextServiceIntervalDays'] as num?)?.toInt(),
      nextServiceDueDate: readNullableDate(map['nextServiceDueDate']),
      recordedByRole: (map['recordedByRole'] as String? ?? '').trim(),
      recordedById: (map['recordedById'] as String? ?? '').trim(),
      recordedByName: (map['recordedByName'] as String? ?? '').trim(),
      createdAt: readDate(map['createdAt']),
      meterHours: (map['meterHours'] as num?)?.toDouble(),
      taskResults: (map['taskResults'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(ServiceTaskResult.fromMap)
          .toList(),
      partsUsed: (map['partsUsed'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(ServicePartUsed.fromMap)
          .toList(),
      cost: (map['cost'] as num?)?.toDouble(),
      photoUrls: (map['photoUrls'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toList(),
      sessionId: (map['sessionId'] as String? ?? '').trim(),
      brokenReportIds: (map['brokenReportIds'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toList(),
    );
  }

  /// convert this service record to a firestore map for storage
  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'equipmentId': equipmentId,
      'unitNumber': unitNumber,
      'servicedDate': servicedDate,
      'note': note,
      'nextServiceMode': nextServiceMode,
      'nextServiceExplicitDate': nextServiceExplicitDate,
      'nextServiceIntervalDays': nextServiceIntervalDays,
      'nextServiceDueDate': nextServiceDueDate,
      'recordedByRole': recordedByRole,
      'recordedById': recordedById,
      'recordedByName': recordedByName,
      'createdAt': createdAt,
      'meterHours': meterHours,
      'taskResults': taskResults.map((r) => r.toMap()).toList(),
      'partsUsed': partsUsed.map((p) => p.toMap()).toList(),
      'cost': cost,
      'photoUrls': photoUrls,
      'sessionId': sessionId,
      'brokenReportIds': brokenReportIds,
    };
  }
}

/// plain string constants for how the next service date was entered, matching
/// this codebase's RequestStatus/EquipmentUnitStatus convention.
class ServiceDueMode {
  static const explicitDate = 'explicitDate';
  static const intervalDays = 'intervalDays';

  /// a service-session record: what's next comes from the unit's plan
  static const plan = 'plan';
}
