import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/equipment_service.dart';
import '../../../core/services/equipment_service_task_service.dart';
import '../../../models/equipment.dart';
import '../../../models/equipment_service.dart';
import '../../../shared/widgets/app_scaffold.dart';
import 'service_common.dart';
import 'service_format.dart';
import '../../../shared/widgets/app_selection.dart';

/// owner-only: a unit's service plan. Drag to reorder, switch tasks on and
/// off, tap one to edit, add new ones, or copy the whole plan to another unit.
class ServicePlanEditorPage extends StatefulWidget {
  const ServicePlanEditorPage({
    required this.role,
    this.authToken,
    required this.equipmentId,
    required this.unitNumber,
    super.key,
  });

  final String role;
  final String? authToken;
  final String equipmentId;
  final int unitNumber;

  @override
  State<ServicePlanEditorPage> createState() => _ServicePlanEditorPageState();
}

class _ServicePlanEditorPageState extends State<ServicePlanEditorPage> {
  /// the order shown while a reorder is being saved
  List<String>? _localOrder;

  Future<void> _edit(ServiceTask? task, List<ServiceTask> unitTasks) async {
    final maxOrder =
        unitTasks.fold<int>(0, (m, t) => t.sortOrder > m ? t.sortOrder : m);
    await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (_) => ServiceTaskEditorPage(
          task: task ??
              ServiceTask(
                id: '',
                equipmentId: widget.equipmentId,
                unitNumber: widget.unitNumber,
                name: '',
                sortOrder: maxOrder + 10,
              ),
          isNew: task == null,
        ),
      ),
    );
  }

  Future<void> _reorder(List<ServiceTask> tasks, int oldIndex, int newIndex) async {
    if (newIndex > oldIndex) newIndex -= 1;
    final ids = tasks.map((t) => t.id).toList();
    final moved = ids.removeAt(oldIndex);
    ids.insert(newIndex, moved);
    setState(() => _localOrder = ids);
    try {
      await EquipmentServiceTaskService.reorder(ids);
    } catch (e) {
      if (mounted) serviceSnack(context, serviceErrorText(e));
    } finally {
      if (mounted) setState(() => _localOrder = null);
    }
  }

  Future<void> _copy(EquipmentItem current) async {
    final items = await EquipmentService.watchAll().first;
    if (!mounted) return;
    final target = await showAppDialog<({String id, int unit})>(
      context: context,
      builder: (_) => _CopyDialog(
        items: items.where((i) => i.isEquipment).toList(),
        fromId: widget.equipmentId,
        fromUnit: widget.unitNumber,
      ),
    );
    if (target == null || !mounted) return;
    try {
      final n = await EquipmentServiceTaskService.copyPlan(
        fromEquipmentId: widget.equipmentId,
        fromUnit: widget.unitNumber,
        toEquipmentId: target.id,
        toUnit: target.unit,
      );
      if (mounted) serviceSnack(context, 'Copied $n ${n == 1 ? 'task' : 'tasks'}');
    } catch (e) {
      if (mounted) serviceSnack(context, serviceErrorText(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: 'Service plan',
      role: widget.role,
      authToken: widget.authToken,
      selectedRoute: AppRouter.equipmentCatalog,
      body: widget.role != 'owner'
          ? const Center(child: Text('Only the owner can edit the plan.'))
          : StreamBuilder<EquipmentItem?>(
              stream: EquipmentService.watchOne(widget.equipmentId),
              builder: (context, itemSnap) {
                final item = itemSnap.data;
                return StreamBuilder<List<ServiceTask>>(
                  stream: EquipmentServiceTaskService.watchForEquipment(
                      widget.equipmentId),
                  builder: (context, snap) {
                    if (snap.hasError) {
                      return Center(child: Text('Failed to load: ${snap.error}'));
                    }
                    if (!snap.hasData || item == null) {
                      return const Center(child: CircularProgressIndicator());
                    }
                    var tasks = snap.data!
                        .where((t) => t.unitNumber == widget.unitNumber)
                        .toList();
                    final order = _localOrder;
                    if (order != null) {
                      final byId = {for (final t in tasks) t.id: t};
                      tasks = [
                        for (final id in order)
                          if (byId[id] != null) byId[id]!,
                      ];
                    }
                    final name = item.units.length > 1
                        ? '${item.name} #${widget.unitNumber}'
                        : item.name;
                    return Column(
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(name,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleLarge),
                              ),
                              OutlinedButton.icon(
                                onPressed:
                                    tasks.isEmpty ? null : () => _copy(item),
                                icon: const Icon(Icons.copy_all_outlined),
                                label: const Text('Copy plan to…'),
                              ),
                            ],
                          ),
                        ),
                        Expanded(
                          child: tasks.isEmpty
                              ? const Center(
                                  child: Text('No tasks yet. Add the first one.'))
                              : ReorderableListView.builder(
                                  padding:
                                      const EdgeInsets.fromLTRB(16, 0, 16, 96),
                                  buildDefaultDragHandles: false,
                                  itemCount: tasks.length,
                                  onReorder: (a, b) => _reorder(tasks, a, b),
                                  itemBuilder: (context, i) {
                                    final t = tasks[i];
                                    return Card(
                                      key: ValueKey(t.id),
                                      margin: const EdgeInsets.only(bottom: 8),
                                      child: InkWell(
                                        borderRadius: BorderRadius.circular(12),
                                        onTap: () => _edit(t, tasks),
                                        child: ConstrainedBox(
                                          constraints: const BoxConstraints(
                                              minHeight: 64),
                                          child: Row(
                                            children: [
                                              ReorderableDragStartListener(
                                                index: i,
                                                child: const Padding(
                                                  padding: EdgeInsets.all(16),
                                                  child: Icon(Icons.drag_handle),
                                                ),
                                              ),
                                              Expanded(
                                                child: Padding(
                                                  padding:
                                                      const EdgeInsets.symmetric(
                                                          vertical: 8),
                                                  child: Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment.start,
                                                    children: [
                                                      Text(t.name,
                                                          style: TextStyle(
                                                              fontWeight:
                                                                  FontWeight.w700,
                                                              color: t.active
                                                                  ? null
                                                                  : Colors.grey)),
                                                      Text(
                                                          '${ServiceTaskType.label(t.type)} · ${serviceIntervalText(t)}${t.byDealer ? ' · Dealer' : ''}',
                                                          style: TextStyle(
                                                              fontSize: 12,
                                                              color: Colors
                                                                  .grey.shade700)),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                              Switch(
                                                value: t.active,
                                                onChanged: (v) async {
                                                  try {
                                                    await EquipmentServiceTaskService
                                                        .setActive(t.id, v);
                                                  } catch (e) {
                                                    if (context.mounted) {
                                                      serviceSnack(context,
                                                          serviceErrorText(e));
                                                    }
                                                  }
                                                },
                                              ),
                                              const SizedBox(width: 4),
                                            ],
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                ),
                        ),
                        SafeArea(
                          top: false,
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: SizedBox(
                              width: double.infinity,
                              child: FilledButton.icon(
                                style: FilledButton.styleFrom(
                                    minimumSize: const Size(0, 56)),
                                onPressed: () => _edit(null, tasks),
                                icon: const Icon(Icons.add),
                                label: const Text('Add task'),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                );
              },
            ),
    );
  }
}

class _CopyDialog extends StatefulWidget {
  const _CopyDialog(
      {required this.items, required this.fromId, required this.fromUnit});

  final List<EquipmentItem> items;
  final String fromId;
  final int fromUnit;

  @override
  State<_CopyDialog> createState() => _CopyDialogState();
}

class _CopyDialogState extends State<_CopyDialog> {
  String? _itemId;
  int? _unit;

  EquipmentItem? get _item {
    for (final i in widget.items) {
      if (i.id == _itemId) return i;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final units = (_item?.units ?? const <EquipmentUnit>[])
        .where((u) => !(_item!.id == widget.fromId && u.unitNumber == widget.fromUnit))
        .toList();
    return AlertDialog(
      title: const Text('Copy plan to…'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButtonFormField<String>(
            initialValue: _itemId,
            isExpanded: true,
            decoration: const InputDecoration(
                labelText: 'Equipment', border: OutlineInputBorder()),
            items: [
              for (final i in widget.items)
                DropdownMenuItem(value: i.id, child: Text(i.name)),
            ],
            onChanged: (v) => setState(() {
              _itemId = v;
              _unit = null;
            }),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<int>(
            key: ValueKey(_itemId),
            initialValue: _unit,
            decoration: const InputDecoration(
                labelText: 'Unit', border: OutlineInputBorder()),
            items: [
              for (final u in units)
                DropdownMenuItem(
                    value: u.unitNumber, child: Text('Unit #${u.unitNumber}')),
            ],
            onChanged: (v) => setState(() => _unit = v),
          ),
          const SizedBox(height: 8),
          Text('Tasks the unit already has are skipped.',
              style: TextStyle(color: Colors.grey.shade700, fontSize: 12)),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(
          onPressed: _itemId == null || _unit == null
              ? null
              : () => Navigator.pop(context, (id: _itemId!, unit: _unit!)),
          child: const Text('Copy'),
        ),
      ],
    );
  }
}

// --- task editor ---------------------------------------------------------------

class _PartRowControllers {
  _PartRowControllers([ServicePart? part])
      : name = TextEditingController(text: part?.name),
        number = TextEditingController(text: part?.number),
        qty = TextEditingController(
            text: part?.quantity == null ? '' : '${part!.quantity}'),
        kit = TextEditingController(text: part?.kitNumber),
        onlyIfWorn = part?.onlyIfWorn ?? false;

  final TextEditingController name;
  final TextEditingController number;
  final TextEditingController qty;
  final TextEditingController kit;
  bool onlyIfWorn;

  void dispose() {
    name.dispose();
    number.dispose();
    qty.dispose();
    kit.dispose();
  }
}

/// add or edit one task in a plan (owner only)
class ServiceTaskEditorPage extends StatefulWidget {
  const ServiceTaskEditorPage({required this.task, required this.isNew, super.key});

  final ServiceTask task;
  final bool isNew;

  @override
  State<ServiceTaskEditorPage> createState() => _ServiceTaskEditorPageState();
}

class _ServiceTaskEditorPageState extends State<ServiceTaskEditorPage> {
  late final _name = TextEditingController(text: widget.task.name);
  late final _howTo = TextEditingController(text: widget.task.howTo);
  late final _intervalHours = TextEditingController(
      text: widget.task.intervalHours == null ? '' : '${widget.task.intervalHours}');
  late final _intervalDays = TextEditingController(
      text: widget.task.intervalDays == null ? '' : '${widget.task.intervalDays}');
  late final _firstDue = TextEditingController(
      text: widget.task.firstDueHours == null ? '' : '${widget.task.firstDueHours}');
  late String _type = widget.task.type;
  late String _doneBy = widget.task.doneBy;
  late bool _pause = widget.task.pauseOffSeason;
  late final List<_PartRowControllers> _parts =
      widget.task.parts.map((p) => _PartRowControllers(p)).toList();
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    for (final c in [_name, _howTo, _intervalHours, _intervalDays, _firstDue]) {
      c.dispose();
    }
    for (final p in _parts) {
      p.dispose();
    }
    super.dispose();
  }

  double? _num(TextEditingController c, String label) {
    final t = c.text.trim();
    if (t.isEmpty) return null;
    final v = double.tryParse(t);
    if (v == null) throw FormatException('Check $label.');
    return v;
  }

  Future<void> _save() async {
    ServiceTask task;
    try {
      final days = _num(_intervalDays, 'the day interval');
      if (days != null && days != days.roundToDouble()) {
        throw const FormatException('The day interval must be a whole number.');
      }
      task = ServiceTask(
        id: widget.task.id,
        equipmentId: widget.task.equipmentId,
        unitNumber: widget.task.unitNumber,
        name: _name.text.trim(),
        howTo: _howTo.text.trim(),
        sortOrder: widget.task.sortOrder,
        active: widget.task.active,
        type: _type,
        intervalHours: _num(_intervalHours, 'the hour interval'),
        intervalDays: days?.round(),
        firstDueHours: _num(_firstDue, 'the first-due hours'),
        doneBy: _doneBy,
        pauseOffSeason: _pause,
        parts: [
          for (final p in _parts)
            if (p.name.text.trim().isNotEmpty ||
                p.number.text.trim().isNotEmpty)
              ServicePart(
                name: p.name.text.trim(),
                number: p.number.text.trim(),
                quantity: _num(p.qty, 'a part quantity'),
                kitNumber: p.kit.text.trim(),
                onlyIfWorn: p.onlyIfWorn,
              ),
        ],
        createdAt: widget.task.createdAt,
      );
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    final problem = EquipmentServiceTaskService.validate(task);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await EquipmentServiceTaskService.save(task);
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

  Widget _numField(TextEditingController c, String label, {bool decimal = true}) =>
      TextField(
        controller: c,
        keyboardType: TextInputType.numberWithOptions(decimal: decimal),
        inputFormatters: [
          FilteringTextInputFormatter.allow(RegExp(decimal ? r'[0-9.]' : r'[0-9]'))
        ],
        decoration: InputDecoration(
            labelText: label, border: const OutlineInputBorder()),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.isNew ? 'Add task' : 'Edit task'),
        actions: [
          TextButton(
              onPressed: _saving ? null : _save, child: const Text('Save')),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                TextField(
                  controller: _name,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(
                      labelText: 'Task name', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 16),
                SegmentedButton<String>(
                  segments: [
                    for (final t in ServiceTaskType.all)
                      ButtonSegment(
                          value: t, label: Text(ServiceTaskType.label(t))),
                  ],
                  selected: {_type},
                  onSelectionChanged: (s) => setState(() => _type = s.first),
                ),
                const SizedBox(height: 16),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: ServiceDoneBy.us, label: Text('We do it')),
                    ButtonSegment(
                        value: ServiceDoneBy.dealer, label: Text('Dealer')),
                  ],
                  selected: {_doneBy},
                  onSelectionChanged: (s) => setState(() => _doneBy = s.first),
                ),
                const SizedBox(height: 16),
                Row(
                  children: [
                    Expanded(child: _numField(_intervalHours, 'Every (hours)')),
                    const SizedBox(width: 12),
                    Expanded(
                        child: _numField(_intervalDays, 'Every (days)',
                            decimal: false)),
                  ],
                ),
                const SizedBox(height: 12),
                _numField(_firstDue, 'First due at (hours, optional)'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Pause days off-season'),
                  subtitle: const Text(
                      'The day interval stops counting outside the season.'),
                  value: _pause,
                  onChanged: (v) => setState(() => _pause = v),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _howTo,
                  minLines: 4,
                  maxLines: 12,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(
                    labelText: 'How to',
                    alignLabelWithHint: true,
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 20),
                Text('Parts', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(height: 8),
                for (var i = 0; i < _parts.length; i++) _partRow(i),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: () =>
                      setState(() => _parts.add(_PartRowControllers())),
                  icon: const Icon(Icons.add),
                  label: const Text('Add part'),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(_error!,
                        style: TextStyle(color: Colors.red.shade700)),
                  ),
                const SizedBox(height: 16),
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size(0, 56)),
                  onPressed: _saving ? null : _save,
                  child: _saving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Text('Save task'),
                ),
                const SizedBox(height: 24),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _partRow(int i) {
    final p = _parts[i];
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: p.name,
                    decoration: const InputDecoration(
                        labelText: 'Part name',
                        isDense: true,
                        border: OutlineInputBorder()),
                  ),
                ),
                IconButton(
                  tooltip: 'Remove part',
                  onPressed: () => setState(() => _parts.removeAt(i)),
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: p.number,
                    decoration: const InputDecoration(
                        labelText: 'Part #',
                        isDense: true,
                        border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: p.qty,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                        labelText: 'Qty',
                        isDense: true,
                        border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: p.kit,
                    decoration: const InputDecoration(
                        labelText: 'Kit #',
                        isDense: true,
                        border: OutlineInputBorder()),
                  ),
                ),
              ],
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Only if worn'),
              value: p.onlyIfWorn,
              onChanged: (v) => setState(() => p.onlyIfWorn = v ?? false),
            ),
          ],
        ),
      ),
    );
  }
}
