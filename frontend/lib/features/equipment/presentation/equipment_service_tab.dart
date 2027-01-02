import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/equipment_meter_service.dart';
import '../../../models/equipment.dart';
import '../../../models/equipment_service.dart';
import '../../../models/service_due.dart';
import '../../../models/service_record.dart';
import 'service_common.dart';
import 'service_format.dart';
import '../../../shared/widgets/app_selection.dart';

/// the Service tab on the equipment detail page: details, hours, start a
/// service, what's due, and the unit's service history.
class EquipmentServiceTab extends StatefulWidget {
  const EquipmentServiceTab({
    required this.item,
    required this.role,
    this.authToken,
    this.initialUnit,
    super.key,
  });

  final EquipmentItem item;
  final String role;
  final String? authToken;
  final int? initialUnit;

  @override
  State<EquipmentServiceTab> createState() => _EquipmentServiceTabState();
}

class _EquipmentServiceTabState extends State<EquipmentServiceTab> {
  int? _unitNumber;

  bool get _isOwner => widget.role == 'owner';

  @override
  Widget build(BuildContext context) {
    return ServiceDataBuilder(builder: _build);
  }

  Widget _build(BuildContext context, ServiceData data) {
    final item = widget.item;
    final units = List<EquipmentUnit>.from(item.units)
      ..sort((a, b) => a.unitNumber.compareTo(b.unitNumber));
    if (units.isEmpty) return const Center(child: Text('No units.'));
    final tracked = units.where((u) => data.isTracked(item, u)).toList();
    final choices = tracked.isEmpty ? units : tracked;
    final selected = choices.firstWhere(
      (u) => u.unitNumber == (_unitNumber ?? widget.initialUnit),
      orElse: () => choices.first,
    );
    final due = data.evaluate(item, selected);
    final meter = data.meterFor(item.id, selected.unitNumber);
    final session = data.sessionFor(item.id, selected.unitNumber);

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (units.length > 1) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final u in units)
                ChoiceChip(
                  label: Text('Unit #${u.unitNumber}'),
                  selected: u.unitNumber == selected.unitNumber,
                  onSelected: (_) => setState(() => _unitNumber = u.unitNumber),
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        Row(
          children: [
            ServiceStatusBadge(due.status),
            if (session != null) ...[
              const SizedBox(width: 8),
              ServicePill(
                  label: 'In progress',
                  color: Colors.blue.shade700,
                  icon: Icons.play_circle_outline),
            ],
          ],
        ),
        const SizedBox(height: 12),
        _detailsCard(context, selected),
        if (selected.hasHourMeter) ...[
          const SizedBox(height: 12),
          _hoursCard(context, selected, meter, due),
        ],
        const SizedBox(height: 16),
        _startButton(context, selected, due, session),
        const SizedBox(height: 20),
        _tasksSection(context, due),
        if (_isOwner) ...[
          const SizedBox(height: 8),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 52)),
            onPressed: () => Navigator.pushNamed(
              context,
              AppRouter.servicePlanEditor,
              arguments: {
                'role': widget.role,
                'authToken': widget.authToken,
                'equipmentId': item.id,
                'unitNumber': selected.unitNumber,
              },
            ),
            icon: const Icon(Icons.edit_note_outlined),
            label: const Text('Edit plan'),
          ),
        ],
        const SizedBox(height: 24),
        _history(context, data, selected),
      ],
    );
  }

  // --- details ---------------------------------------------------------------

  Widget _detailsCard(BuildContext context, EquipmentUnit unit) {
    final rows = <(String, String)>[
      ('Make', unit.make),
      ('Model', unit.modelName),
      ('Model #', unit.modelNumber),
      ('Serial #', unit.serialNumber),
      ('Engine', unit.engineModel),
      ('Engine spec', unit.engineSpec),
      ('Engine serial #', unit.engineSerial),
    ].where((r) => r.$2.isNotEmpty).toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Details', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            if (rows.isEmpty)
              Text('No details yet.',
                  style: TextStyle(color: Colors.grey.shade600))
            else
              for (final r in rows)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                          width: 110,
                          child: Text(r.$1,
                              style: TextStyle(color: Colors.grey.shade700))),
                      Expanded(child: Text(r.$2)),
                    ],
                  ),
                ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
              onPressed: () => showUnitDetailsDialog(context,
                  equipmentId: widget.item.id, unit: unit),
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: const Text('Edit details'),
            ),
          ],
        ),
      ),
    );
  }

  // --- hours -----------------------------------------------------------------

  Widget _hoursCard(BuildContext context, EquipmentUnit unit,
      EquipmentMeter? meter, ServiceUnitDue due) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Hours', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            Text(
              meter == null ? 'No hours yet' : formatServiceHours(meter.hours),
              style: Theme.of(context)
                  .textTheme
                  .headlineMedium
                  ?.copyWith(fontWeight: FontWeight.w700),
            ),
            if (meter != null)
              Text(
                'Updated ${serviceAgoText(meter.updatedAt)}'
                '${meter.updatedByName.isEmpty ? '' : ' by ${meter.updatedByName}'}',
                style: TextStyle(color: Colors.grey.shade700),
              ),
            if (due.hoursStale) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.orange.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    Icon(Icons.update, color: Colors.orange.shade800),
                    const SizedBox(width: 8),
                    const Expanded(
                        child: Text('The hours are out of date. Update hours.')),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size(0, 56)),
                onPressed: () => showUpdateHoursDialog(
                  context,
                  equipmentId: widget.item.id,
                  unitNumber: unit.unitNumber,
                  role: widget.role,
                  previousHours: meter?.hours,
                ),
                icon: const Icon(Icons.timer_outlined),
                label: const Text('Update hours',
                    style: TextStyle(fontSize: 16)),
              ),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('Reading history'),
              children: [
                StreamBuilder<List<MeterReading>>(
                  stream: EquipmentMeterService.watchReadings(
                      widget.item.id, unit.unitNumber),
                  builder: (context, snap) {
                    final readings = snap.data ?? const <MeterReading>[];
                    if (readings.isEmpty) {
                      return const Padding(
                        padding: EdgeInsets.only(bottom: 12),
                        child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text('No readings yet.')),
                      );
                    }
                    final fmt = DateFormat('MMM d, yyyy');
                    return Column(
                      children: [
                        for (final r in readings.take(30))
                          ListTile(
                            dense: true,
                            contentPadding: EdgeInsets.zero,
                            title: Text(formatServiceHours(r.hours) +
                                (r.correction ? ' (correction)' : '')),
                            subtitle: Text(
                                '${fmt.format(r.at)} by ${r.recordedByName.isEmpty ? 'Unknown' : r.recordedByName}'),
                          ),
                      ],
                    );
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  // --- start / resume --------------------------------------------------------

  Widget _startButton(BuildContext context, EquipmentUnit unit,
      ServiceUnitDue due, ServiceSession? session) {
    if (session == null && due.tasks.isEmpty) {
      return Card(
        color: Colors.grey.shade100,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Text(_isOwner
              ? 'No service plan yet. Use "Edit plan" to add tasks.'
              : 'No service plan yet. Ask the owner to add tasks.'),
        ),
      );
    }
    final label = session == null
        ? 'Start service'
        : 'Resume service (${session.checkedCount} of ${session.tasks.length})';
    return SizedBox(
      width: double.infinity,
      child: FilledButton.icon(
        style: FilledButton.styleFrom(
            minimumSize: const Size(0, 64),
            textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
        onPressed: () => Navigator.pushNamed(
          context,
          AppRouter.serviceSession,
          arguments: {
            'role': widget.role,
            'authToken': widget.authToken,
            'equipmentId': widget.item.id,
            'unitNumber': unit.unitNumber,
          },
        ),
        icon: Icon(session == null ? Icons.build_outlined : Icons.play_arrow),
        label: Text(label),
      ),
    );
  }

  // --- tasks -----------------------------------------------------------------

  Widget _tasksSection(BuildContext context, ServiceUnitDue due) {
    if (due.tasks.isEmpty) return const SizedBox.shrink();
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Service plan', style: textTheme.titleMedium),
        for (final status in ServiceDueStatus.order) ...[
          if (due.tasks.any((t) => t.$2.status == status)) ...[
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 6),
              child: Row(
                children: [
                  ServiceStatusBadge(status),
                  const SizedBox(width: 8),
                  Text('${due.countOf(status)}',
                      style: TextStyle(color: Colors.grey.shade700)),
                ],
              ),
            ),
            for (final (task, taskDue) in due.tasks.where((t) => t.$2.status == status))
              _TaskTile(
                task: task,
                due: taskDue,
                onTap: () => _showTask(context, task, taskDue),
              ),
          ],
        ],
      ],
    );
  }

  void _showTask(BuildContext context, ServiceTask task, ServiceTaskDue due) {
    showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.85),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: ServiceTaskInfo(task: task, due: due),
          ),
        ),
      ),
    );
  }

  // --- history ---------------------------------------------------------------

  Widget _history(BuildContext context, ServiceData data, EquipmentUnit unit) {
    final records = data.records
        .where((r) =>
            r.equipmentId == widget.item.id && r.unitNumber == unit.unitNumber)
        .toList()
      ..sort((a, b) => b.servicedDate.compareTo(a.servicedDate));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('History', style: Theme.of(context).textTheme.titleMedium),
        const SizedBox(height: 8),
        if (records.isEmpty)
          const Text('No service logged yet.')
        else
          for (final r in records)
            _RecordCard(record: r, isOwner: _isOwner, onProblemTap: () {
              DefaultTabController.maybeOf(context)?.animateTo(0);
            }),
      ],
    );
  }
}

/// how-to, parts and timing for one task (used in the tab's bottom sheet and
/// the session checklist)
class ServiceTaskInfo extends StatelessWidget {
  const ServiceTaskInfo({required this.task, this.due, super.key});

  final ServiceTask task;
  final ServiceTaskDue? due;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(task.name, style: textTheme.titleLarge),
        const SizedBox(height: 6),
        Text(serviceIntervalText(task)),
        if (due != null) ...[
          Text('Next: ${serviceNextText(due!)}'),
          Text(serviceLastDoneText(due!.lastDone)),
        ],
        if (task.byDealer) ...[
          const SizedBox(height: 6),
          const Align(
            alignment: Alignment.centerLeft,
            child: ServicePill(
                label: 'Dealer does this',
                color: Colors.deepPurple,
                icon: Icons.storefront_outlined),
          ),
        ],
        const SizedBox(height: 12),
        Text('How to', style: textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(task.howTo.isEmpty ? 'No instructions yet.' : task.howTo),
        if (task.parts.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text('Parts', style: textTheme.titleSmall),
          const SizedBox(height: 4),
          for (final p in task.parts)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(_partText(p)),
            ),
        ],
      ],
    );
  }
}

String _partText(ServicePart p) {
  final bits = <String>[
    p.name,
    if (p.number.isNotEmpty) '#${p.number}',
    if (p.quantity != null)
      'qty ${p.quantity == p.quantity!.roundToDouble() ? p.quantity!.toStringAsFixed(0) : p.quantity}',
    if (p.kitNumber.isNotEmpty) 'kit ${p.kitNumber}',
    if (p.onlyIfWorn) 'only if worn',
  ];
  return bits.join(' · ');
}

/// one part line, shared with the session checklist
String servicePartText(ServicePart p) => _partText(p);

class _TaskTile extends StatelessWidget {
  const _TaskTile({required this.task, required this.due, required this.onTap});

  final ServiceTask task;
  final ServiceTaskDue due;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final grey = Colors.grey.shade700;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(task.name,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700, fontSize: 15)),
                    ),
                    if (task.byDealer)
                      const ServicePill(
                          label: 'Dealer', color: Colors.deepPurple),
                    if (due.paused) ...[
                      const SizedBox(width: 6),
                      ServicePill(
                          label: 'Paused for winter',
                          color: Colors.blueGrey.shade600),
                    ],
                  ],
                ),
                const SizedBox(height: 4),
                Text(serviceIntervalText(task), style: TextStyle(color: grey)),
                Text('Next: ${serviceNextText(due)}'),
                Text(serviceLastDoneText(due.lastDone),
                    style: TextStyle(color: grey, fontSize: 12)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RecordCard extends StatelessWidget {
  const _RecordCard({
    required this.record,
    required this.isOwner,
    required this.onProblemTap,
  });

  final ServiceRecord record;
  final bool isOwner;
  final VoidCallback onProblemTap;

  @override
  Widget build(BuildContext context) {
    final fmt = DateFormat('MMM d, yyyy');
    final bodySmall = Theme.of(context)
        .textTheme
        .bodySmall
        ?.copyWith(color: Colors.grey.shade700);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(fmt.format(record.servicedDate),
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
                if (record.meterHours != null)
                  Text(formatServiceHours(record.meterHours!),
                      style: const TextStyle(fontWeight: FontWeight.w600)),
              ],
            ),
            Text(
                'by ${record.recordedByName.isEmpty ? 'Unknown' : record.recordedByName}',
                style: bodySmall),
            if (record.taskResults.isNotEmpty) ...[
              const SizedBox(height: 8),
              for (final t in record.taskResults)
                Padding(
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          t.note.isEmpty ? t.taskName : '${t.taskName}: ${t.note}',
                        ),
                      ),
                      const SizedBox(width: 8),
                      ServicePill(
                          label: serviceResultLabel(t.result),
                          color: serviceResultColor(t.result)),
                    ],
                  ),
                ),
            ],
            if (record.note.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(record.note),
            ],
            if (record.nextServiceDueDate != null &&
                record.nextServiceMode != ServiceDueMode.plan)
              Text('Next due: ${fmt.format(record.nextServiceDueDate!)}',
                  style: bodySmall),
            if (isOwner && record.cost != null)
              Text('Cost: \$${record.cost!.toStringAsFixed(2)}',
                  style: bodySmall),
            if (record.photoUrls.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final url in record.photoUrls)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: Image.network(url,
                          width: 64,
                          height: 64,
                          fit: BoxFit.cover,
                          errorBuilder: (_, __, ___) => Container(
                              width: 64,
                              height: 64,
                              color: Colors.grey.shade200,
                              child: const Icon(Icons.broken_image_outlined))),
                    ),
                ],
              ),
            ],
            if (record.brokenReportIds.isNotEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: onProblemTap,
                  icon: Icon(Icons.report_problem_outlined,
                      size: 18, color: Colors.red.shade700),
                  label: Text('Problem reported',
                      style: TextStyle(color: Colors.red.shade700)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
