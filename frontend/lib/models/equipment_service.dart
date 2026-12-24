import 'package:cloud_firestore/cloud_firestore.dart';

/// Equipment service tracking (added 2026-12-24): a maintenance plan of
/// [ServiceTask]s per equipment unit, an hour meter per unit
/// ([EquipmentMeter] + an immutable [MeterReading] log), an in-progress
/// checklist ([ServiceSession]) and a shopping list ([PartToBuy]). What's due
/// is never stored: it's worked out by `service_due.dart` from the plan, the
/// unit's service records and the meter.

DateTime? _readNullableDate(dynamic value) {
  if (value == null) return null;
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  return null;
}

DateTime _readDate(dynamic value) => _readNullableDate(value) ?? DateTime.now();

double? _readNum(dynamic value) => (value as num?)?.toDouble();

int? _readInt(dynamic value) => (value as num?)?.toInt();

String _readStr(dynamic value) => (value as String? ?? '').trim();

/// `service`: do the work. `inspect`: look and log it. `baseline_only`: only
/// part of a full baseline, never comes due on its own.
class ServiceTaskType {
  static const service = 'service';
  static const inspect = 'inspect';
  static const baselineOnly = 'baseline_only';
  static const all = [service, inspect, baselineOnly];
  static String label(String type) => switch (type) {
        inspect => 'Inspect',
        baselineOnly => 'Baseline only',
        _ => 'Service',
      };
}

/// who does a task: the crew (`us`) or a dealer.
class ServiceDoneBy {
  static const us = 'us';
  static const dealer = 'dealer';
}

/// a unit's meter: `hours` or `none` (stored on [EquipmentUnit.meterType]).
class MeterType {
  static const hours = 'hours';
  static const none = 'none';
}

/// one part a task uses. [kitNumber] is the kit it comes in, when it does;
/// [onlyIfWorn] means it's only bought or fitted if the old one is worn.
class ServicePart {
  const ServicePart({
    required this.name,
    this.number = '',
    this.quantity,
    this.kitNumber = '',
    this.onlyIfWorn = false,
  });

  final String name;
  final String number;
  final double? quantity;
  final String kitNumber;
  final bool onlyIfWorn;

  factory ServicePart.fromMap(Map<String, dynamic> map) => ServicePart(
        name: _readStr(map['name']),
        number: _readStr(map['number']),
        quantity: _readNum(map['quantity']),
        kitNumber: _readStr(map['kitNumber']),
        onlyIfWorn: map['onlyIfWorn'] as bool? ?? false,
      );

  Map<String, dynamic> toMap() => {
        'name': name,
        'number': number,
        'quantity': quantity,
        'kitNumber': kitNumber,
        'onlyIfWorn': onlyIfWorn,
      };
}

/// one job in a unit's maintenance plan (`equipment_service_tasks`). An
/// interval in hours, in days, or both (whichever comes first). With neither,
/// the task never comes due on its own once it's been done.
class ServiceTask {
  const ServiceTask({
    required this.id,
    required this.equipmentId,
    required this.unitNumber,
    required this.name,
    this.howTo = '',
    this.sortOrder = 0,
    this.active = true,
    this.type = ServiceTaskType.service,
    this.intervalHours,
    this.intervalDays,
    this.firstDueHours,
    this.doneBy = ServiceDoneBy.us,
    this.pauseOffSeason = false,
    this.parts = const [],
    this.createdAt,
    this.updatedAt,
  });

  final String id;
  final String equipmentId;
  final int unitNumber;
  final String name;
  final String howTo;
  final int sortOrder;
  final bool active;
  final String type;
  final double? intervalHours;
  final int? intervalDays;

  /// for a job due at a set total (e.g. valve lash at 500 hours) before it has
  /// ever been logged
  final double? firstDueHours;
  final String doneBy;

  /// the day interval pauses outside the season (the hour interval doesn't)
  final bool pauseOffSeason;
  final List<ServicePart> parts;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  bool get isBaselineOnly => type == ServiceTaskType.baselineOnly;
  bool get byDealer => doneBy == ServiceDoneBy.dealer;

  factory ServiceTask.fromMap(Map<String, dynamic> map) => ServiceTask(
        id: _readStr(map['id']),
        equipmentId: _readStr(map['equipmentId']),
        unitNumber: _readInt(map['unitNumber']) ?? 1,
        name: _readStr(map['name']),
        howTo: (map['howTo'] as String? ?? '').trim(),
        sortOrder: _readInt(map['sortOrder']) ?? 0,
        active: map['active'] as bool? ?? true,
        type: ServiceTaskType.all.contains(map['type'])
            ? map['type'] as String
            : ServiceTaskType.service,
        intervalHours: _readNum(map['intervalHours']),
        intervalDays: _readInt(map['intervalDays']),
        firstDueHours: _readNum(map['firstDueHours']),
        doneBy: map['doneBy'] == ServiceDoneBy.dealer
            ? ServiceDoneBy.dealer
            : ServiceDoneBy.us,
        pauseOffSeason: map['pauseOffSeason'] as bool? ?? false,
        parts: (map['parts'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(ServicePart.fromMap)
            .toList(),
        createdAt: _readNullableDate(map['createdAt']),
        updatedAt: _readNullableDate(map['updatedAt']),
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'equipmentId': equipmentId,
        'unitNumber': unitNumber,
        'name': name,
        'howTo': howTo,
        'sortOrder': sortOrder,
        'active': active,
        'type': type,
        'intervalHours': intervalHours,
        'intervalDays': intervalDays,
        'firstDueHours': firstDueHours,
        'doneBy': doneBy,
        'pauseOffSeason': pauseOffSeason,
        'parts': parts.map((p) => p.toMap()).toList(),
        'createdAt': createdAt,
        'updatedAt': updatedAt,
      };

  ServiceTask copyWith({
    String? id,
    String? equipmentId,
    int? unitNumber,
    int? sortOrder,
    bool? active,
  }) =>
      ServiceTask(
        id: id ?? this.id,
        equipmentId: equipmentId ?? this.equipmentId,
        unitNumber: unitNumber ?? this.unitNumber,
        name: name,
        howTo: howTo,
        sortOrder: sortOrder ?? this.sortOrder,
        active: active ?? this.active,
        type: type,
        intervalHours: intervalHours,
        intervalDays: intervalDays,
        firstDueHours: firstDueHours,
        doneBy: doneBy,
        pauseOffSeason: pauseOffSeason,
        parts: parts,
        createdAt: createdAt,
        updatedAt: updatedAt,
      );
}

/// a unit's current hour meter (`equipment_meters/{equipmentId}_{unit}`).
/// Kept off the equipment doc so `firestore.rules` can stop crew lowering it.
class EquipmentMeter {
  const EquipmentMeter({
    required this.equipmentId,
    required this.unitNumber,
    required this.hours,
    required this.updatedAt,
    this.updatedByRole = '',
    this.updatedById = '',
    this.updatedByName = '',
    this.readingId = '',
  });

  final String equipmentId;
  final int unitNumber;
  final double hours;
  final DateTime updatedAt;
  final String updatedByRole;
  final String updatedById;
  final String updatedByName;

  /// the `meter_readings` doc written with this value
  final String readingId;

  static String docId(String equipmentId, int unitNumber) =>
      '${equipmentId}_$unitNumber';

  factory EquipmentMeter.fromMap(Map<String, dynamic> map) => EquipmentMeter(
        equipmentId: _readStr(map['equipmentId']),
        unitNumber: _readInt(map['unitNumber']) ?? 1,
        hours: _readNum(map['hours']) ?? 0,
        updatedAt: _readDate(map['updatedAt']),
        updatedByRole: _readStr(map['updatedByRole']),
        updatedById: _readStr(map['updatedById']),
        updatedByName: _readStr(map['updatedByName']),
        readingId: _readStr(map['readingId']),
      );

  Map<String, dynamic> toMap() => {
        'equipmentId': equipmentId,
        'unitNumber': unitNumber,
        'hours': hours,
        'updatedAt': updatedAt,
        'updatedByRole': updatedByRole,
        'updatedById': updatedById,
        'updatedByName': updatedByName,
        'readingId': readingId,
      };
}

/// one hour-meter reading (`meter_readings`), never edited or deleted.
class MeterReading {
  const MeterReading({
    required this.id,
    required this.equipmentId,
    required this.unitNumber,
    required this.hours,
    this.previousHours,
    this.correction = false,
    required this.at,
    required this.recordedByRole,
    required this.recordedById,
    required this.recordedByName,
  });

  final String id;
  final String equipmentId;
  final int unitNumber;
  final double hours;
  final double? previousHours;

  /// the owner confirmed a lower reading is a correction
  final bool correction;
  final DateTime at;
  final String recordedByRole;
  final String recordedById;
  final String recordedByName;

  factory MeterReading.fromMap(Map<String, dynamic> map) => MeterReading(
        id: _readStr(map['id']),
        equipmentId: _readStr(map['equipmentId']),
        unitNumber: _readInt(map['unitNumber']) ?? 1,
        hours: _readNum(map['hours']) ?? 0,
        previousHours: _readNum(map['previousHours']),
        correction: map['correction'] as bool? ?? false,
        at: _readDate(map['at']),
        recordedByRole: _readStr(map['recordedByRole']),
        recordedById: _readStr(map['recordedById']),
        recordedByName: _readStr(map['recordedByName']),
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'equipmentId': equipmentId,
        'unitNumber': unitNumber,
        'hours': hours,
        'previousHours': previousHours,
        'correction': correction,
        'at': at,
        'recordedByRole': recordedByRole,
        'recordedById': recordedById,
        'recordedByName': recordedByName,
      };
}

/// a task's result in a service session or record.
class ServiceResult {
  static const done = 'done';
  static const inspectedOk = 'inspected_ok';
  static const needsAttention = 'needs_attention';
  static const all = [done, inspectedOk, needsAttention];

  /// results that count as the task having been done (reset its clock)
  static const resets = [done, inspectedOk];

  static String label(String result) => switch (result) {
        inspectedOk => 'Inspected OK',
        needsAttention => 'Needs attention',
        _ => 'Done',
      };
}

/// one task's result on a service record or in a session. In a session,
/// [result] is null until the task is checked.
class ServiceTaskResult {
  const ServiceTaskResult({
    required this.taskId,
    required this.taskName,
    this.result,
    this.note = '',
    this.photoUrls = const [],
  });

  final String taskId;
  final String taskName;
  final String? result;
  final String note;
  final List<String> photoUrls;

  bool get isChecked => result != null;

  factory ServiceTaskResult.fromMap(Map<String, dynamic> map) =>
      ServiceTaskResult(
        taskId: _readStr(map['taskId']),
        taskName: _readStr(map['taskName']),
        result: ServiceResult.all.contains(map['result'])
            ? map['result'] as String
            : null,
        note: (map['note'] as String? ?? '').trim(),
        photoUrls: (map['photoUrls'] as List<dynamic>? ?? const [])
            .whereType<String>()
            .toList(),
      );

  Map<String, dynamic> toMap() => {
        'taskId': taskId,
        'taskName': taskName,
        'result': result,
        'note': note,
        'photoUrls': photoUrls,
      };

  ServiceTaskResult copyWith({
    Object? result = _keep,
    String? note,
    List<String>? photoUrls,
  }) =>
      ServiceTaskResult(
        taskId: taskId,
        taskName: taskName,
        result: identical(result, _keep) ? this.result : result as String?,
        note: note ?? this.note,
        photoUrls: photoUrls ?? this.photoUrls,
      );
}

const Object _keep = Object();

/// how a session started: what's due, or every active task.
class ServiceSessionMode {
  static const due = 'due';
  static const baseline = 'baseline';
}

/// a service checklist in progress (`service_sessions/{equipmentId}_{unit}`),
/// saved on every tap so closing the app loses nothing. Finishing turns it
/// into one service record and deletes it.
class ServiceSession {
  const ServiceSession({
    required this.equipmentId,
    required this.unitNumber,
    required this.mode,
    this.hours,
    required this.tasks,
    this.notes = '',
    required this.startedAt,
    required this.updatedAt,
    required this.startedByRole,
    required this.startedById,
    required this.startedByName,
    required this.recordId,
    this.correction = false,
  });

  final String equipmentId;
  final int unitNumber;
  final String mode;

  /// the owner confirmed [hours] is a correction below the meter
  final bool correction;

  /// the meter reading entered at the start (null for a unit with no meter)
  final double? hours;

  /// every task in the checklist, in order; unchecked ones have no result
  final List<ServiceTaskResult> tasks;
  final String notes;
  final DateTime startedAt;
  final DateTime updatedAt;
  final String startedByRole;
  final String startedById;
  final String startedByName;

  /// the service record id this session will become (minted at start so
  /// photos and broken reports can point at it)
  final String recordId;

  static String docId(String equipmentId, int unitNumber) =>
      '${equipmentId}_$unitNumber';

  int get checkedCount => tasks.where((t) => t.isChecked).length;

  factory ServiceSession.fromMap(Map<String, dynamic> map) => ServiceSession(
        equipmentId: _readStr(map['equipmentId']),
        unitNumber: _readInt(map['unitNumber']) ?? 1,
        mode: map['mode'] == ServiceSessionMode.baseline
            ? ServiceSessionMode.baseline
            : ServiceSessionMode.due,
        hours: _readNum(map['hours']),
        tasks: (map['tasks'] as List<dynamic>? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(ServiceTaskResult.fromMap)
            .toList(),
        notes: (map['notes'] as String? ?? '').trim(),
        startedAt: _readDate(map['startedAt']),
        updatedAt: _readDate(map['updatedAt']),
        startedByRole: _readStr(map['startedByRole']),
        startedById: _readStr(map['startedById']),
        startedByName: _readStr(map['startedByName']),
        recordId: _readStr(map['recordId']),
        correction: map['correction'] as bool? ?? false,
      );

  Map<String, dynamic> toMap() => {
        'equipmentId': equipmentId,
        'unitNumber': unitNumber,
        'mode': mode,
        'hours': hours,
        'tasks': tasks.map((t) => t.toMap()).toList(),
        'notes': notes,
        'startedAt': startedAt,
        'updatedAt': updatedAt,
        'startedByRole': startedByRole,
        'startedById': startedById,
        'startedByName': startedByName,
        'recordId': recordId,
        'correction': correction,
      };
}

/// a part used on a service record (no prices: those are owner-only).
class ServicePartUsed {
  const ServicePartUsed({required this.name, this.number = '', this.quantity});

  final String name;
  final String number;
  final double? quantity;

  factory ServicePartUsed.fromMap(Map<String, dynamic> map) => ServicePartUsed(
        name: _readStr(map['name']),
        number: _readStr(map['number']),
        quantity: _readNum(map['quantity']),
      );

  Map<String, dynamic> toMap() =>
      {'name': name, 'number': number, 'quantity': quantity};
}

/// status of an entry on the parts list.
class PartStatus {
  static const buy = 'buy';
  static const onlyIfWorn = 'only_if_worn';
  static const ordered = 'ordered';
  static const haveIt = 'have_it';
  static const all = [buy, onlyIfWorn, ordered, haveIt];
  static String label(String status) => switch (status) {
        onlyIfWorn => 'Only if worn',
        ordered => 'Ordered',
        haveIt => 'Have it',
        _ => 'Buy',
      };
}

/// one line on the parts list (`parts_to_buy`, owner-only since it has prices).
class PartToBuy {
  const PartToBuy({
    required this.id,
    required this.name,
    this.number = '',
    this.quantity,
    this.price,
    this.vendor = '',
    this.equipmentIds = const [],
    this.status = PartStatus.buy,
    this.note = '',
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String name;
  final String number;
  final double? quantity;

  /// price per one (the line total is price × quantity)
  final double? price;
  final String vendor;
  final List<String> equipmentIds;
  final String status;
  final String note;
  final DateTime createdAt;
  final DateTime updatedAt;

  double get lineTotal => (price ?? 0) * (quantity ?? 1);

  factory PartToBuy.fromMap(Map<String, dynamic> map) => PartToBuy(
        id: _readStr(map['id']),
        name: _readStr(map['name']),
        number: _readStr(map['number']),
        quantity: _readNum(map['quantity']),
        price: _readNum(map['price']),
        vendor: _readStr(map['vendor']),
        equipmentIds: (map['equipmentIds'] as List<dynamic>? ?? const [])
            .whereType<String>()
            .toList(),
        status: PartStatus.all.contains(map['status'])
            ? map['status'] as String
            : PartStatus.buy,
        note: (map['note'] as String? ?? '').trim(),
        createdAt: _readDate(map['createdAt']),
        updatedAt: _readDate(map['updatedAt']),
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'name': name,
        'number': number,
        'quantity': quantity,
        'price': price,
        'vendor': vendor,
        'equipmentIds': equipmentIds,
        'status': status,
        'note': note,
        'createdAt': createdAt,
        'updatedAt': updatedAt,
      };
}

/// the mowing season, as month/day. Set in Owner Settings; Mar 15 – Dec 15
/// by default.
class ServiceSeason {
  const ServiceSeason({
    this.startMonth = 3,
    this.startDay = 15,
    this.endMonth = 12,
    this.endDay = 15,
  });

  final int startMonth;
  final int startDay;
  final int endMonth;
  final int endDay;

  static const defaultStart = '03-15';
  static const defaultEnd = '12-15';

  /// parse "MM-DD" strings, falling back to the defaults
  factory ServiceSeason.parse(String? start, String? end) {
    (int, int)? md(String? s) {
      final m = RegExp(r'^(\d{1,2})-(\d{1,2})$').firstMatch((s ?? '').trim());
      if (m == null) return null;
      final month = int.parse(m.group(1)!), day = int.parse(m.group(2)!);
      if (month < 1 || month > 12 || day < 1 || day > 31) return null;
      return (month, day);
    }

    final a = md(start) ?? (3, 15);
    final b = md(end) ?? (12, 15);
    return ServiceSeason(
        startMonth: a.$1, startDay: a.$2, endMonth: b.$1, endDay: b.$2);
  }

  String get startText =>
      '${startMonth.toString().padLeft(2, '0')}-${startDay.toString().padLeft(2, '0')}';
  String get endText =>
      '${endMonth.toString().padLeft(2, '0')}-${endDay.toString().padLeft(2, '0')}';

  /// whether [day] (a calendar date) falls in the season, ends included. A
  /// season that wraps the new year (start after end) is handled too.
  bool contains(DateTime day) {
    final v = day.month * 100 + day.day;
    final s = startMonth * 100 + startDay;
    final e = endMonth * 100 + endDay;
    return s <= e ? (v >= s && v <= e) : (v >= s || v <= e);
  }
}
