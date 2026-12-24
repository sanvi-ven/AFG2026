import 'dart:math' as math;

import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/equipment.dart';
import '../../models/service_due.dart';
import 'equipment_meter_service.dart';
import 'equipment_service_task_service.dart';
import 'owner_settings_service.dart';
import 'service_record_service.dart';
import 'shared_snapshots.dart';

/// manages the equipment catalog — durable Equipment items (numbered units)
/// and consumable Supply items. Follows this codebase's static-service +
/// direct-Firestore convention (see RequestService). Catalog CRUD + photos
/// only in this phase; unit/reservation/service methods arrive in later phases.
class EquipmentService {
  EquipmentService._();

  static final CollectionReference<Map<String, dynamic>> _collection =
      FirebaseFirestore.instance.collection('equipment');

  /// mint a doc id up front so photos can be uploaded to a stable storage path
  /// (equipment_photos/{id}/) before the equipment document itself exists
  static String newEquipmentId() => _collection.doc().id;

  /// stream all catalog items, sorted by name (client-side). Archived items are
  /// hidden unless [includeArchived] is set.
  static Stream<List<EquipmentItem>> watchAll({bool includeArchived = false}) {
    return _collection.sharedSnapshots().map((snapshot) {
      final items = snapshot.docs
          .map((doc) => EquipmentItem.fromMap({...doc.data(), 'id': doc.id}))
          .where((item) => includeArchived || !item.isArchived)
          .toList();
      items.sort(
          (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      return items;
    });
  }

  /// stream a single catalog item, or null if the doc doesn't exist
  static Stream<EquipmentItem?> watchOne(String id) {
    return _collection.doc(id).sharedSnapshots().map((doc) {
      if (!doc.exists) return null;
      return EquipmentItem.fromMap({...?doc.data(), 'id': doc.id});
    });
  }

  /// one-time fetch of a single catalog item, or null if it doesn't exist.
  /// Used where a fresh read is needed instead of trusting a possibly-stale
  /// value already in hand (e.g. re-checking unit statuses right before a
  /// reservation is booked).
  static Future<EquipmentItem?> fetchOnce(String id) async {
    final doc = await _collection.doc(id).get();
    if (!doc.exists) return null;
    return EquipmentItem.fromMap({...?doc.data(), 'id': doc.id});
  }

  /// create a catalog item. For Equipment, builds [quantity] units numbered
  /// 1..quantity all starting active; Supply has no units.
  static Future<void> createEquipment({
    required String id,
    required String name,
    required String type,
    List<String> photoUrls = const [],
    int quantity = 1,
    String unitOfMeasure = '',
    int? lowStockThreshold,
    int? defaultServiceIntervalDays,
  }) async {
    final now = DateTime.now();
    final units = type == EquipmentType.equipment
        ? <EquipmentUnit>[
            for (var i = 1; i <= quantity; i++)
              EquipmentUnit(
                unitNumber: i,
                status: EquipmentUnitStatus.active,
                serviceIntervalDays: defaultServiceIntervalDays,
              ),
          ]
        : const <EquipmentUnit>[];

    final item = EquipmentItem(
      id: id,
      type: type,
      name: name.trim(),
      photoUrls: photoUrls,
      quantity: quantity,
      unitOfMeasure: unitOfMeasure.trim(),
      lowStockThreshold: type == EquipmentType.supply ? lowStockThreshold : null,
      defaultServiceIntervalDays:
          type == EquipmentType.equipment ? defaultServiceIntervalDays : null,
      units: units,
      createdAt: now,
      updatedAt: now,
    );
    await _collection.doc(id).set(item.toMap());
  }

  /// merge-write catalog fields (plus updatedAt). Does NOT touch
  /// quantity/units — unit-count adjustment is a dedicated Phase 2 method.
  ///
  /// [name]/[photoUrls] are skipped when null (defensive, though the only
  /// caller — the equipment form — always supplies both). [unitOfMeasure],
  /// [lowStockThreshold], and [defaultServiceIntervalDays] are ALWAYS written
  /// (including null), since the form always knows the item's type and
  /// intends the type-inapplicable field to be cleared and the type-relevant
  /// field to reflect exactly what the user entered — otherwise a user
  /// blanking a threshold/interval field could never actually clear it.
  static Future<void> updateCatalogFields({
    required String id,
    String? name,
    List<String>? photoUrls,
    String? unitOfMeasure,
    int? lowStockThreshold,
    int? defaultServiceIntervalDays,
  }) async {
    final data = <String, dynamic>{
      'updatedAt': DateTime.now(),
      'unitOfMeasure': unitOfMeasure?.trim() ?? '',
      'lowStockThreshold': lowStockThreshold,
      'defaultServiceIntervalDays': defaultServiceIntervalDays,
    };
    if (name != null) data['name'] = name.trim();
    if (photoUrls != null) data['photoUrls'] = photoUrls;
    await _collection.doc(id).set(data, SetOptions(merge: true));
  }

  /// soft delete — dependents (reservations/records) reference equipmentId
  static Future<void> archiveEquipment(String id) async {
    await _collection.doc(id).set(
      {'isArchived': true, 'updatedAt': DateTime.now()},
      SetOptions(merge: true),
    );
  }

  static Future<void> restoreEquipment(String id) async {
    await _collection.doc(id).set(
      {'isArchived': false, 'updatedAt': DateTime.now()},
      SetOptions(merge: true),
    );
  }

  static Future<void> setLowStockManualFlag({
    required String id,
    required bool flagged,
  }) async {
    final data = <String, dynamic>{
      'lowStockManualFlag': flagged,
      'updatedAt': DateTime.now(),
    };
    // if this change leaves the item NOT low, clear any prior low-stock
    // notified stamp so a future low-stock episode notifies again (Phase 4).
    final doc = await _collection.doc(id).get();
    if (doc.exists) {
      final item = EquipmentItem.fromMap({...?doc.data(), 'id': doc.id});
      final wouldBeLow = flagged ||
          (item.lowStockThreshold != null &&
              item.quantity <= item.lowStockThreshold!);
      if (!wouldBeLow) data['lowStockNotifiedAt'] = null;
    }
    await _collection.doc(id).set(data, SetOptions(merge: true));
  }

  // --- Phase 2: per-unit status + count adjustment ---------------------------

  /// flip a single unit's [status] (and, per the contract below, its
  /// [currentBrokenReportId]), then write the whole units list back via merge.
  ///
  /// currentBrokenReportId contract (keyed off [status] since the parameter
  /// can't distinguish "omitted" from "explicit null"):
  ///  - [EquipmentUnitStatus.broken]: pass the new report id; it is set.
  ///  - [EquipmentUnitStatus.active]: pass null; it is cleared to null.
  ///  - [EquipmentUnitStatus.inRepair]: the existing report id is preserved
  ///    (the parameter is ignored).
  static Future<void> setUnitStatus({
    required String equipmentId,
    required int unitNumber,
    required String status,
    String? currentBrokenReportId,
  }) async {
    final doc = await _collection.doc(equipmentId).get();
    if (!doc.exists) {
      throw Exception('Equipment $equipmentId no longer exists.');
    }
    final item = EquipmentItem.fromMap({...?doc.data(), 'id': doc.id});

    final index = item.units.indexWhere((u) => u.unitNumber == unitNumber);
    if (index < 0) {
      throw Exception('Unit #$unitNumber does not exist on this item.');
    }

    final existing = item.units[index];
    // inRepair keeps the current report id; broken/active use the parameter.
    final resolvedReportId = status == EquipmentUnitStatus.inRepair
        ? existing.currentBrokenReportId
        : currentBrokenReportId;

    final updatedUnits = List<EquipmentUnit>.from(item.units);
    updatedUnits[index] = existing.copyWith(
      status: status,
      currentBrokenReportId: resolvedReportId,
    );

    await _collection.doc(equipmentId).set(
      {
        'units': updatedUnits.map((u) => u.toMap()).toList(),
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
  }

  /// grow or shrink an Equipment item's unit count. Growing appends new active
  /// units numbered `(currentMax + 1)..newQuantity`. Shrinking removes the
  /// HIGHEST-numbered units down to `newQuantity + 1`, but only if every
  /// removed unit is [EquipmentUnitStatus.active] (broken/inRepair units must
  /// be resolved first). Reservation-awareness is deferred to Phase 3.
  ///
  /// Throws if called on a Supply, if newQuantity < 1, or if a to-be-removed
  /// unit is not active.
  static Future<void> adjustEquipmentUnitCount({
    required String equipmentId,
    required int newQuantity,
  }) async {
    if (newQuantity < 1) {
      throw Exception('Equipment must have at least 1 unit.');
    }

    final doc = await _collection.doc(equipmentId).get();
    if (!doc.exists) {
      throw Exception('Equipment $equipmentId no longer exists.');
    }
    final item = EquipmentItem.fromMap({...?doc.data(), 'id': doc.id});

    if (item.type != EquipmentType.equipment) {
      throw Exception('Only Equipment items have adjustable units.');
    }

    final units = List<EquipmentUnit>.from(item.units);
    final currentCount = units.length;

    if (newQuantity > currentCount) {
      final currentMax = units.fold<int>(
          0, (max, u) => u.unitNumber > max ? u.unitNumber : max);
      for (var n = currentMax + 1; units.length < newQuantity; n++) {
        units.add(EquipmentUnit(
          unitNumber: n,
          status: EquipmentUnitStatus.active,
          serviceIntervalDays: item.defaultServiceIntervalDays,
        ));
      }
    } else if (newQuantity < currentCount) {
      // remove the highest-numbered units; guard that each is active.
      units.sort((a, b) => a.unitNumber.compareTo(b.unitNumber));
      final toRemove = units.sublist(newQuantity);
      for (final unit in toRemove) {
        if (unit.status != EquipmentUnitStatus.active) {
          throw Exception(
              'Cannot remove unit #${unit.unitNumber} — it is currently '
              'broken/in repair. Fix or resolve it first.');
        }
      }
      units.removeRange(newQuantity, units.length);
    }

    await _collection.doc(equipmentId).set(
      {
        'units': units.map((u) => u.toMap()).toList(),
        'quantity': newQuantity,
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
  }

  /// restock/consume a Supply item's on-hand quantity by [delta] (may be
  /// negative). Floors at 0. Read-then-write since we need the current value.
  static Future<void> adjustSupplyQuantity({
    required String equipmentId,
    required int delta,
  }) async {
    final doc = await _collection.doc(equipmentId).get();
    if (!doc.exists) {
      throw Exception('Equipment $equipmentId no longer exists.');
    }
    final data = doc.data();
    if (data?['type'] != EquipmentType.supply) {
      throw Exception('Only Supply items can be restocked this way.');
    }
    final currentQuantity = (data?['quantity'] as num?)?.toInt() ?? 0;
    final newQuantity = math.max(0, currentQuantity + delta);

    final write = <String, dynamic>{
      'quantity': newQuantity,
      'updatedAt': DateTime.now(),
    };
    // if the restock leaves the item NOT low, clear any prior low-stock
    // notified stamp so a future low-stock episode notifies again (Phase 4).
    final threshold = (data?['lowStockThreshold'] as num?)?.toInt();
    final manualFlag = data?['lowStockManualFlag'] as bool? ?? false;
    final wouldBeLow =
        manualFlag || (threshold != null && newQuantity <= threshold);
    if (!wouldBeLow) write['lowStockNotifiedAt'] = null;

    await _collection.doc(equipmentId).set(write, SetOptions(merge: true));
  }

  // --- Phase 4: per-unit service info + due/snooze/notified stamps -----------

  /// shared read-modify-write for a single embedded unit: reads the parent doc,
  /// finds the unit by number, replaces it with [update]'s result, and writes
  /// the whole units list back via merge (this codebase does not use
  /// FieldValue array ops). Mirrors [setUnitStatus]'s pattern.
  static Future<void> _updateUnit({
    required String equipmentId,
    required int unitNumber,
    required EquipmentUnit Function(EquipmentUnit existing) update,
  }) async {
    final doc = await _collection.doc(equipmentId).get();
    if (!doc.exists) {
      throw Exception('Equipment $equipmentId no longer exists.');
    }
    final item = EquipmentItem.fromMap({...?doc.data(), 'id': doc.id});

    final index = item.units.indexWhere((u) => u.unitNumber == unitNumber);
    if (index < 0) {
      throw Exception('Unit #$unitNumber does not exist on this item.');
    }

    final updatedUnits = List<EquipmentUnit>.from(item.units);
    updatedUnits[index] = update(item.units[index]);

    await _collection.doc(equipmentId).set(
      {
        'units': updatedUnits.map((u) => u.toMap()).toList(),
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
  }

  /// stamp a unit's service fields after a service record is logged. Sets
  /// [lastServiceDate] and [nextServiceDueDate]. [serviceIntervalDays] is
  /// written only when non-null (service logged by interval); when null the
  /// unit's existing interval is left untouched (an explicit one-off next date
  /// shouldn't wipe a recurring interval). When [clearSnooze] is true, also
  /// nulls out serviceDueSnoozedUntil + serviceDueNotifiedAt so a fresh service
  /// resets any prior due/snooze/notified state.
  static Future<void> updateUnitServiceInfo({
    required String equipmentId,
    required int unitNumber,
    required DateTime lastServiceDate,
    required DateTime nextServiceDueDate,
    int? serviceIntervalDays,
    bool clearSnooze = true,
  }) async {
    await _updateUnit(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      update: (existing) => existing.copyWith(
        lastServiceDate: lastServiceDate,
        nextServiceDueDate: nextServiceDueDate,
        serviceIntervalDays:
            serviceIntervalDays ?? existing.serviceIntervalDays,
        serviceDueSnoozedUntil:
            clearSnooze ? null : existing.serviceDueSnoozedUntil,
        serviceDueNotifiedAt:
            clearSnooze ? null : existing.serviceDueNotifiedAt,
      ),
    );
  }

  /// save a unit's service details (make, model, serials, meter type).
  /// Each field is written only when given.
  static Future<void> updateUnitDetails({
    required String equipmentId,
    required int unitNumber,
    String? make,
    String? modelName,
    String? modelNumber,
    String? serialNumber,
    String? engineModel,
    String? engineSpec,
    String? engineSerial,
    String? meterType,
  }) async {
    if (meterType != null && meterType != 'hours' && meterType != 'none') {
      throw Exception('Meter type must be hours or none.');
    }
    await _updateUnit(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      update: (existing) => existing.copyWith(
        make: make?.trim(),
        modelName: modelName?.trim(),
        modelNumber: modelNumber?.trim(),
        serialNumber: serialNumber?.trim(),
        engineModel: engineModel?.trim(),
        engineSpec: engineSpec?.trim(),
        engineSerial: engineSerial?.trim(),
        meterType: meterType,
      ),
    );
  }

  /// restamp a unit's legacy `lastServiceDate` / `nextServiceDueDate` from
  /// its service plan, so everything that reads them (the unit chip, the MCP
  /// tools) stays right. Clears the "notified" stamp once nothing is due, so
  /// the owner is told again the next time it comes due. Does nothing for a
  /// unit with no plan (those keep the old one-line service flow).
  static Future<void> syncUnitServiceDates({
    required String equipmentId,
    required int unitNumber,
  }) async {
    final tasks = (await EquipmentServiceTaskService.fetchForEquipment(equipmentId))
        .where((t) => t.unitNumber == unitNumber)
        .toList();
    if (tasks.isEmpty) return;
    final item = await fetchOnce(equipmentId);
    if (item == null) return;
    final unit = item.units.where((u) => u.unitNumber == unitNumber);
    if (unit.isEmpty) return;
    final records = await ServiceRecordService.fetchForEquipment(equipmentId);
    final meter = await EquipmentMeterService.fetch(equipmentId, unitNumber);
    final season = (await OwnerSettingsService.fetch()).serviceSeason;
    final due = EquipmentServiceTaskService.evaluateUnit(
      unit: unit.first,
      tasks: tasks,
      records: records,
      meter: meter,
      season: season,
    );
    final isDue = due.status == ServiceDueStatus.overdue ||
        due.status == ServiceDueStatus.dueSoon;
    await _updateUnit(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      update: (existing) => existing.copyWith(
        lastServiceDate: due.lastServiceDate ?? existing.lastServiceDate,
        nextServiceDueDate: due.nextServiceDueDate,
        serviceDueNotifiedAt: isDue ? existing.serviceDueNotifiedAt : null,
      ),
    );
  }

  /// snooze a unit's service-due alert until [until]. Clears serviceDueNotifiedAt
  /// so it can notify again once the snooze passes.
  static Future<void> snoozeUnitServiceDue({
    required String equipmentId,
    required int unitNumber,
    required DateTime until,
  }) async {
    await _updateUnit(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      update: (existing) => existing.copyWith(
        serviceDueSnoozedUntil: until,
        serviceDueNotifiedAt: null,
      ),
    );
  }

  /// stamp a unit's serviceDueNotifiedAt to now — used by the reminder scan to
  /// dedupe so a service-due alert doesn't refire on every dashboard load.
  static Future<void> stampUnitServiceDueNotified({
    required String equipmentId,
    required int unitNumber,
  }) async {
    await _updateUnit(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      update: (existing) =>
          existing.copyWith(serviceDueNotifiedAt: DateTime.now()),
    );
  }

  /// stamp an item's lowStockNotifiedAt to now — used by the reminder scan to
  /// dedupe low-stock alerts (cleared again by restock / manual-flag changes
  /// that leave the item no longer low).
  static Future<void> stampLowStockNotified(String equipmentId) async {
    await _collection.doc(equipmentId).set(
      {'lowStockNotifiedAt': DateTime.now(), 'updatedAt': DateTime.now()},
      SetOptions(merge: true),
    );
  }

  /// pure helper mirroring [EquipmentItem.isLowStock]; used by the Phase 4
  /// reminder scan so callers don't reach into the model directly.
  static bool computeIsLowStock(EquipmentItem item) => item.isLowStock;

  /// pure client-side filter + sort for the catalog list. Supports a
  /// case-insensitive name query, an optional type filter, and name/quantity
  /// sorts. Status filters (broken/needsService/lowStock) arrive in later
  /// phases; the signature is intentionally extensible.
  static List<EquipmentItem> filterAndSort({
    required List<EquipmentItem> items,
    String query = '',
    String? typeFilter,
    required String sortBy,
  }) {
    final trimmedQuery = query.trim().toLowerCase();
    var result = items.where((item) {
      final matchesQuery = trimmedQuery.isEmpty ||
          item.name.toLowerCase().contains(trimmedQuery);
      final matchesType = typeFilter == null || item.type == typeFilter;
      return matchesQuery && matchesType;
    }).toList();

    switch (sortBy) {
      case 'nameDesc':
        result.sort(
            (a, b) => b.name.toLowerCase().compareTo(a.name.toLowerCase()));
        break;
      case 'quantity':
        result.sort((a, b) => b.quantity.compareTo(a.quantity));
        break;
      case 'nameAsc':
      default:
        result.sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        break;
    }
    return result;
  }
}
