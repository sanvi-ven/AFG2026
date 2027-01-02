import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/services/equipment_meter_service.dart';
import '../../../core/services/equipment_service.dart';
import '../../../core/services/equipment_service_task_service.dart';
import '../../../core/services/owner_settings_service.dart';
import '../../../core/services/service_record_service.dart';
import '../../../core/services/service_session_service.dart';
import '../../../core/state/employee_session.dart';
import '../../../models/equipment.dart';
import '../../../models/equipment_service.dart';
import '../../../models/service_due.dart';
import '../../../models/service_record.dart';
import '../../../shared/widgets/app_selection.dart';

/// shared pieces of the equipment service screens: who's acting, the combined
/// data stream, status colours, and the hours / details dialogs.

/// who is acting, the same way `equipment_detail_page.dart` works it out
({String role, String id, String name}) serviceActor(String role) {
  if (role == 'owner') return (role: 'owner', id: 'owner', name: 'Owner');
  final profile = EmployeeSession.profile.value;
  if (profile != null) {
    return (role: 'employee', id: profile.employeeId, name: profile.fullName);
  }
  return (role: 'employee', id: 'unknown', name: 'Unknown');
}

String serviceErrorText(Object error) =>
    error.toString().replaceFirst('Exception: ', '');

void serviceSnack(BuildContext context, String message) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message)));
}

Color serviceStatusColor(String status) => switch (status) {
      ServiceDueStatus.overdue => Colors.red.shade700,
      ServiceDueStatus.dueSoon => Colors.orange.shade800,
      ServiceDueStatus.needsBaseline => Colors.indigo,
      ServiceDueStatus.ok => Colors.green.shade700,
      _ => Colors.grey.shade600,
    };

String serviceResultLabel(String? result) =>
    result == null ? 'Not checked' : ServiceResult.label(result);

Color serviceResultColor(String? result) => switch (result) {
      ServiceResult.done => Colors.green.shade700,
      ServiceResult.inspectedOk => Colors.teal.shade700,
      ServiceResult.needsAttention => Colors.red.shade700,
      _ => Colors.grey,
    };

/// a small coloured pill
class ServicePill extends StatelessWidget {
  const ServicePill({required this.label, required this.color, this.icon, super.key});

  final String label;
  final Color color;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: color),
            const SizedBox(width: 4),
          ],
          Text(label,
              style: TextStyle(
                  fontSize: 12, color: color, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}

class ServiceStatusBadge extends StatelessWidget {
  const ServiceStatusBadge(this.status, {super.key});

  final String status;

  @override
  Widget build(BuildContext context) =>
      ServicePill(label: ServiceDueStatus.label(status), color: serviceStatusColor(status));
}

/// everything the service screens read, in one place
class ServiceData {
  const ServiceData({
    required this.items,
    required this.tasks,
    required this.records,
    required this.meters,
    required this.sessions,
    required this.season,
  });

  final List<EquipmentItem> items;
  final List<ServiceTask> tasks;
  final List<ServiceRecord> records;
  final Map<String, EquipmentMeter> meters;
  final List<ServiceSession> sessions;
  final ServiceSeason season;

  EquipmentMeter? meterFor(String equipmentId, int unit) =>
      meters[EquipmentMeter.docId(equipmentId, unit)];

  ServiceSession? sessionFor(String equipmentId, int unit) {
    for (final s in sessions) {
      if (s.equipmentId == equipmentId && s.unitNumber == unit) return s;
    }
    return null;
  }

  bool isTracked(EquipmentItem item, EquipmentUnit unit) =>
      EquipmentServiceTaskService.isTracked(unit, tasks, item.id);

  ServiceUnitDue evaluate(EquipmentItem item, EquipmentUnit unit) {
    return EquipmentServiceTaskService.evaluateUnit(
      unit: unit,
      tasks: tasks.where((t) => t.equipmentId == item.id).toList(),
      records: records.where((r) => r.equipmentId == item.id).toList(),
      meter: meterFor(item.id, unit.unitNumber),
      season: season,
    );
  }
}

/// subscribes to the five service streams (all shared, so cheap) and the
/// season, and builds once every one has answered.
class ServiceDataBuilder extends StatefulWidget {
  const ServiceDataBuilder({required this.builder, super.key});

  final Widget Function(BuildContext context, ServiceData data) builder;

  @override
  State<ServiceDataBuilder> createState() => _ServiceDataBuilderState();
}

class _ServiceDataBuilderState extends State<ServiceDataBuilder> {
  final _subs = <StreamSubscription<dynamic>>[];
  List<EquipmentItem>? _items;
  List<ServiceTask>? _tasks;
  List<ServiceRecord>? _records;
  Map<String, EquipmentMeter>? _meters;
  List<ServiceSession>? _sessions;
  ServiceSeason? _season;
  Object? _error;

  @override
  void initState() {
    super.initState();
    void listen<T>(Stream<T> stream, void Function(T) set) {
      _subs.add(stream.listen(
        (value) {
          if (mounted) setState(() => set(value));
        },
        onError: (Object e) {
          if (mounted) setState(() => _error = e);
        },
      ));
    }

    listen(EquipmentService.watchAll(), (v) => _items = v);
    listen(EquipmentServiceTaskService.watchAll(), (v) => _tasks = v);
    listen(ServiceRecordService.watchAll(), (v) => _records = v);
    listen(EquipmentMeterService.watchAll(), (v) => _meters = v);
    listen(ServiceSessionService.watchAll(), (v) => _sessions = v);
    OwnerSettingsService.fetch().then((s) {
      if (mounted) setState(() => _season = s.serviceSeason);
    }).catchError((_) {
      if (mounted) setState(() => _season = const ServiceSeason());
    });
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) {
      return Center(child: Text('Failed to load: ${serviceErrorText(_error!)}'));
    }
    if (_items == null ||
        _tasks == null ||
        _records == null ||
        _meters == null ||
        _sessions == null ||
        _season == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return widget.builder(
      context,
      ServiceData(
        items: _items!,
        tasks: _tasks!,
        records: _records!,
        meters: _meters!,
        sessions: _sessions!,
        season: _season!,
      ),
    );
  }
}

/// parse and check an hour reading. Returns null (after showing the error via
/// [onError]) when it can't be used. A lower value from the owner asks "is
/// this a correction?" first.
Future<({double hours, bool correction})?> checkHoursEntry(
  BuildContext context, {
  required String text,
  required double? previousHours,
  required bool isOwner,
  required void Function(String message) onError,
}) async {
  final hours = double.tryParse(text.trim().replaceAll(',', ''));
  if (hours == null) {
    onError('Enter the hours on the meter.');
    return null;
  }
  var correction = false;
  if (isOwner && previousHours != null && hours < previousHours) {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Lower than the last reading'),
        content: Text(
            "That's lower than the last reading (${formatServiceHours(previousHours)}). "
            'Is this a correction?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('No')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Yes, correct it')),
        ],
      ),
    );
    if (ok != true) return null;
    correction = true;
  }
  final error = validateMeterReading(
    previousHours: previousHours,
    newHours: hours,
    isOwner: isOwner,
    correction: correction,
  );
  if (error != null) {
    onError(error);
    return null;
  }
  return (hours: hours, correction: correction);
}

/// the "Update hours" dialog: number keypad, saves a meter reading. Returns
/// true when saved.
Future<bool> showUpdateHoursDialog(
  BuildContext context, {
  required String equipmentId,
  required int unitNumber,
  required String role,
  required double? previousHours,
}) async {
  final saved = await showAppDialog<bool>(
    context: context,
    builder: (_) => _UpdateHoursDialog(
      equipmentId: equipmentId,
      unitNumber: unitNumber,
      role: role,
      previousHours: previousHours,
    ),
  );
  return saved == true;
}

class _UpdateHoursDialog extends StatefulWidget {
  const _UpdateHoursDialog({
    required this.equipmentId,
    required this.unitNumber,
    required this.role,
    required this.previousHours,
  });

  final String equipmentId;
  final int unitNumber;
  final String role;
  final double? previousHours;

  @override
  State<_UpdateHoursDialog> createState() => _UpdateHoursDialogState();
}

class _UpdateHoursDialogState extends State<_UpdateHoursDialog> {
  final _controller = TextEditingController();
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() => _error = null);
    final result = await checkHoursEntry(
      context,
      text: _controller.text,
      previousHours: widget.previousHours,
      isOwner: widget.role == 'owner',
      onError: (m) => setState(() => _error = m),
    );
    if (result == null || !mounted) return;
    final actor = serviceActor(widget.role);
    setState(() => _saving = true);
    try {
      await EquipmentMeterService.updateUnitHours(
        equipmentId: widget.equipmentId,
        unitNumber: widget.unitNumber,
        hours: result.hours,
        correction: result.correction,
        role: actor.role,
        actorId: actor.id,
        actorName: actor.name,
      );
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = serviceErrorText(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Update hours'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.previousHours != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                  'Last reading: ${formatServiceHours(widget.previousHours!)}'),
            ),
          TextField(
            controller: _controller,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))],
            style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w600),
            decoration: InputDecoration(
              labelText: 'Hours on the meter',
              border: const OutlineInputBorder(),
              errorText: _error,
              errorMaxLines: 3,
            ),
            onSubmitted: (_) => _save(),
          ),
        ],
      ),
      actions: [
        TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context, false),
            child: const Text('Cancel')),
        FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(96, 52)),
            onPressed: _saving ? null : _save,
            child: _saving
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2))
                : const Text('Save')),
      ],
    );
  }
}

/// text controllers for a unit's service details, shared by the details
/// dialog and the equipment form's "Service details" section
class UnitDetailsControllers {
  UnitDetailsControllers([EquipmentUnit? unit])
      : make = TextEditingController(text: unit?.make),
        modelName = TextEditingController(text: unit?.modelName),
        modelNumber = TextEditingController(text: unit?.modelNumber),
        serialNumber = TextEditingController(text: unit?.serialNumber),
        engineModel = TextEditingController(text: unit?.engineModel),
        engineSpec = TextEditingController(text: unit?.engineSpec),
        engineSerial = TextEditingController(text: unit?.engineSerial),
        meterType = ValueNotifier(unit?.meterType ?? MeterType.none);

  final TextEditingController make;
  final TextEditingController modelName;
  final TextEditingController modelNumber;
  final TextEditingController serialNumber;
  final TextEditingController engineModel;
  final TextEditingController engineSpec;
  final TextEditingController engineSerial;
  final ValueNotifier<String> meterType;

  /// a string that changes when anything is edited (to tell if there's
  /// anything to save)
  String get signature => [
        make.text,
        modelName.text,
        modelNumber.text,
        serialNumber.text,
        engineModel.text,
        engineSpec.text,
        engineSerial.text,
        meterType.value,
      ].join('\u0001');

  void dispose() {
    for (final c in [
      make,
      modelName,
      modelNumber,
      serialNumber,
      engineModel,
      engineSpec,
      engineSerial,
    ]) {
      c.dispose();
    }
    meterType.dispose();
  }

  Future<void> save(String equipmentId, int unitNumber) =>
      EquipmentService.updateUnitDetails(
        equipmentId: equipmentId,
        unitNumber: unitNumber,
        make: make.text,
        modelName: modelName.text,
        modelNumber: modelNumber.text,
        serialNumber: serialNumber.text,
        engineModel: engineModel.text,
        engineSpec: engineSpec.text,
        engineSerial: engineSerial.text,
        meterType: meterType.value,
      );
}

/// the detail fields plus the meter-type toggle
class UnitDetailsFields extends StatelessWidget {
  const UnitDetailsFields({required this.controllers, super.key});

  final UnitDetailsControllers controllers;

  Widget _field(TextEditingController c, String label) => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: c,
          textCapitalization: TextCapitalization.words,
          decoration: InputDecoration(
              labelText: label, border: const OutlineInputBorder()),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder<String>(
          valueListenable: controllers.meterType,
          builder: (context, value, _) => Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: SegmentedButton<String>(
              segments: const [
                ButtonSegment(
                    value: MeterType.hours,
                    icon: Icon(Icons.timer_outlined),
                    label: Text('Hour meter')),
                ButtonSegment(value: MeterType.none, label: Text('No meter')),
              ],
              selected: {value},
              onSelectionChanged: (s) => controllers.meterType.value = s.first,
            ),
          ),
        ),
        _field(controllers.make, 'Make'),
        _field(controllers.modelName, 'Model'),
        _field(controllers.modelNumber, 'Model number'),
        _field(controllers.serialNumber, 'Serial number'),
        _field(controllers.engineModel, 'Engine'),
        _field(controllers.engineSpec, 'Engine spec'),
        _field(controllers.engineSerial, 'Engine serial'),
      ],
    );
  }
}

/// the "Edit details" dialog for one unit. Returns true when saved.
Future<bool> showUnitDetailsDialog(
  BuildContext context, {
  required String equipmentId,
  required EquipmentUnit unit,
}) async {
  final controllers = UnitDetailsControllers(unit);
  var saving = false;
  final saved = await showAppDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        title: Text('Unit #${unit.unitNumber} details'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: UnitDetailsFields(controllers: controllers),
          ),
        ),
        actions: [
          TextButton(
              onPressed: saving ? null : () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(96, 52)),
            onPressed: saving
                ? null
                : () async {
                    setState(() => saving = true);
                    try {
                      await controllers.save(equipmentId, unit.unitNumber);
                      if (ctx.mounted) Navigator.pop(ctx, true);
                    } catch (e) {
                      setState(() => saving = false);
                      if (ctx.mounted) serviceSnack(ctx, serviceErrorText(e));
                    }
                  },
            child: const Text('Save'),
          ),
        ],
      ),
    ),
  );
  // controllers are left for GC: disposing while the dialog animates out throws
  return saved == true;
}
