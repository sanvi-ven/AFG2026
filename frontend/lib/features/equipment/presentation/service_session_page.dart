import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/equipment_service.dart';
import '../../../core/services/equipment_service_task_service.dart';
import '../../../core/services/job_photo_upload_service.dart';
import '../../../core/services/service_record_service.dart';
import '../../../core/services/service_session_service.dart';
import '../../../models/equipment.dart';
import '../../../models/equipment_service.dart';
import '../../../models/service_due.dart';
import '../../../shared/widgets/app_scaffold.dart';
import 'equipment_service_tab.dart';
import 'service_common.dart';
import '../../../shared/widgets/app_selection.dart';

/// the service checklist for one unit: start (what's due or a full
/// baseline, plus hours), then tick tasks off. Everything saves as you go, so
/// closing the app loses nothing.
class ServiceSessionPage extends StatefulWidget {
  const ServiceSessionPage({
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
  State<ServiceSessionPage> createState() => _ServiceSessionPageState();
}

class _ServiceSessionPageState extends State<ServiceSessionPage> {
  bool _finishing = false;

  bool get _isOwner => widget.role == 'owner';

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: 'Service',
      role: widget.role,
      authToken: widget.authToken,
      selectedRoute: AppRouter.equipmentCatalog,
      body: StreamBuilder<EquipmentItem?>(
        stream: EquipmentService.watchOne(widget.equipmentId),
        builder: (context, itemSnap) {
          if (itemSnap.hasError) {
            return Center(child: Text('Failed to load: ${itemSnap.error}'));
          }
          if (!itemSnap.hasData && itemSnap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final item = itemSnap.data;
          if (item == null) {
            return const Center(child: Text('This item no longer exists.'));
          }
          final unit = item.units.cast<EquipmentUnit?>().firstWhere(
              (u) => u!.unitNumber == widget.unitNumber,
              orElse: () => null);
          if (unit == null) {
            return const Center(child: Text('This unit no longer exists.'));
          }
          return StreamBuilder<ServiceSession?>(
            stream: ServiceSessionService.watch(
                widget.equipmentId, widget.unitNumber),
            builder: (context, sessionSnap) {
              if (sessionSnap.hasError) {
                return Center(
                    child: Text('Failed to load: ${sessionSnap.error}'));
              }
              if (_finishing ||
                  (!sessionSnap.hasData &&
                      sessionSnap.connectionState == ConnectionState.waiting)) {
                return const Center(child: CircularProgressIndicator());
              }
              final session = sessionSnap.data;
              if (session == null) {
                return _StartView(
                  item: item,
                  unit: unit,
                  role: widget.role,
                );
              }
              return _ChecklistView(
                item: item,
                unit: unit,
                session: session,
                role: widget.role,
                isOwner: _isOwner,
                onFinishing: (v) => setState(() => _finishing = v),
              );
            },
          );
        },
      ),
    );
  }
}

// --- start --------------------------------------------------------------------

class _StartView extends StatefulWidget {
  const _StartView({required this.item, required this.unit, required this.role});

  final EquipmentItem item;
  final EquipmentUnit unit;
  final String role;

  @override
  State<_StartView> createState() => _StartViewState();
}

class _StartViewState extends State<_StartView> {
  String? _mode;
  final _hours = TextEditingController();
  String? _hoursError;
  bool _starting = false;

  @override
  void dispose() {
    _hours.dispose();
    super.dispose();
  }

  Future<void> _start(ServiceUnitDue due, double? previousHours) async {
    final mode = _mode ??
        (due.tasks.any((t) => t.$2.isDue)
            ? ServiceSessionMode.due
            : ServiceSessionMode.baseline);
    final tasks = ServiceSessionService.tasksFor(mode, due);
    if (tasks.isEmpty) {
      serviceSnack(
          context,
          mode == ServiceSessionMode.due
              ? 'Nothing is due. Pick a full baseline instead.'
              : 'This unit has no active tasks yet.');
      return;
    }
    double? hours;
    var correction = false;
    setState(() => _hoursError = null);
    if (widget.unit.hasHourMeter) {
      final entry = await checkHoursEntry(
        context,
        text: _hours.text,
        previousHours: previousHours,
        isOwner: widget.role == 'owner',
        onError: (m) => setState(() => _hoursError = m),
      );
      if (entry == null || !mounted) return;
      hours = entry.hours;
      correction = entry.correction;
    }
    final actor = serviceActor(widget.role);
    setState(() => _starting = true);
    try {
      await ServiceSessionService.start(
        equipmentId: widget.item.id,
        unitNumber: widget.unit.unitNumber,
        mode: mode,
        tasks: tasks,
        hours: hours,
        correction: correction,
        role: actor.role,
        actorId: actor.id,
        actorName: actor.name,
      );
    } catch (e) {
      if (mounted) {
        setState(() => _starting = false);
        serviceSnack(context, serviceErrorText(e));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return ServiceDataBuilder(
      builder: (context, data) {
        final due = data.evaluate(widget.item, widget.unit);
        final meter = data.meterFor(widget.item.id, widget.unit.unitNumber);
        final dueCount = due.tasks.where((t) => t.$2.isDue).length;
        final mode = _mode ??
            (dueCount > 0 ? ServiceSessionMode.due : ServiceSessionMode.baseline);
        final name = widget.item.units.length > 1
            ? '${widget.item.name} #${widget.unit.unitNumber}'
            : widget.item.name;
        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text(name, style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 16),
            _ModeCard(
              title: "What's due",
              subtitle: dueCount == 0
                  ? 'Nothing is due right now'
                  : '$dueCount ${dueCount == 1 ? 'task' : 'tasks'}',
              selected: mode == ServiceSessionMode.due,
              onTap: () => setState(() => _mode = ServiceSessionMode.due),
            ),
            const SizedBox(height: 10),
            _ModeCard(
              title: 'Full baseline',
              subtitle: 'Every active task (${due.tasks.length})',
              selected: mode == ServiceSessionMode.baseline,
              onTap: () => setState(() => _mode = ServiceSessionMode.baseline),
            ),
            if (widget.unit.hasHourMeter) ...[
              const SizedBox(height: 20),
              TextField(
                controller: _hours,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                inputFormatters: [
                  FilteringTextInputFormatter.allow(RegExp(r'[0-9.]'))
                ],
                style:
                    const TextStyle(fontSize: 28, fontWeight: FontWeight.w600),
                decoration: InputDecoration(
                  labelText: 'Hours on the meter',
                  helperText: meter == null
                      ? null
                      : 'Last reading: ${formatServiceHours(meter.hours)}',
                  border: const OutlineInputBorder(),
                  errorText: _hoursError,
                  errorMaxLines: 3,
                ),
              ),
            ],
            const SizedBox(height: 20),
            FilledButton.icon(
              style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 64),
                  textStyle: const TextStyle(
                      fontSize: 18, fontWeight: FontWeight.w700)),
              onPressed: _starting ? null : () => _start(due, meter?.hours),
              icon: _starting
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.play_arrow),
              label: const Text('Start service'),
            ),
          ],
        );
      },
    );
  }
}

class _ModeCard extends StatelessWidget {
  const _ModeCard({
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
            color: selected ? color : Colors.grey.shade300,
            width: selected ? 2 : 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 72),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off,
                    color: selected ? color : Colors.grey),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title,
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w700)),
                      Text(subtitle),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// --- checklist ----------------------------------------------------------------

class _ChecklistView extends StatelessWidget {
  const _ChecklistView({
    required this.item,
    required this.unit,
    required this.session,
    required this.role,
    required this.isOwner,
    required this.onFinishing,
  });

  final EquipmentItem item;
  final EquipmentUnit unit;
  final ServiceSession session;
  final String role;
  final bool isOwner;
  final void Function(bool) onFinishing;

  Future<void> _discard(BuildContext context) async {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Discard this service?'),
        content: const Text(
            'Everything checked so far will be thrown away. Nothing is logged.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Keep it')),
          FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Discard')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    try {
      await ServiceSessionService.discard(item.id, unit.unitNumber);
      if (context.mounted) Navigator.pop(context);
    } catch (e) {
      if (context.mounted) serviceSnack(context, serviceErrorText(e));
    }
  }

  Future<void> _finish(BuildContext context) async {
    final result = await showAppSheet<_FinishInput>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => _FinishSheet(session: session, isOwner: isOwner),
    );
    if (result == null || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final actor = serviceActor(role);
    final problems = session.tasks
        .where((t) => t.result == ServiceResult.needsAttention)
        .length;
    onFinishing(true);
    try {
      if (result.notes != session.notes) {
        await ServiceSessionService.saveNotes(
            equipmentId: item.id,
            unitNumber: unit.unitNumber,
            notes: result.notes);
      }
      await ServiceRecordService.finishSession(
        equipmentId: item.id,
        unitNumber: unit.unitNumber,
        role: actor.role,
        actorId: actor.id,
        actorName: actor.name,
        cost: result.cost,
        photoUrls: [
          for (final t in session.tasks.where((t) => t.isChecked)) ...t.photoUrls
        ],
      );
      navigator.pop();
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(
          content: Text(problems == 0
              ? 'Service saved.'
              : 'Service saved. $problems ${problems == 1 ? 'problem' : 'problems'} sent to broken equipment.'),
        ));
    } catch (e) {
      onFinishing(false);
      messenger.showSnackBar(SnackBar(content: Text(serviceErrorText(e))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final checked = session.checkedCount;
    final total = session.tasks.length;
    final name = item.units.length > 1 ? '${item.name} #${unit.unitNumber}' : item.name;
    return Column(
      children: [
        Expanded(
          child: StreamBuilder<List<ServiceTask>>(
            stream: EquipmentServiceTaskService.watchForEquipment(item.id),
            builder: (context, snap) {
              final tasksById = {
                for (final t in snap.data ?? const <ServiceTask>[]) t.id: t
              };
              return ListView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                children: [
                  Text(name, style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 4),
                  Text(
                    [
                      session.mode == ServiceSessionMode.baseline
                          ? 'Full baseline'
                          : "What's due",
                      if (session.hours != null) formatServiceHours(session.hours!),
                      'started by ${session.startedByName}',
                    ].join(' · '),
                    style: TextStyle(color: Colors.grey.shade700),
                  ),
                  const SizedBox(height: 12),
                  for (final result in session.tasks)
                    _TaskCard(
                      key: ValueKey(result.taskId),
                      equipmentId: item.id,
                      unitNumber: unit.unitNumber,
                      recordId: session.recordId,
                      result: result,
                      task: tasksById[result.taskId],
                    ),
                ],
              );
            },
          ),
        ),
        Material(
          elevation: 8,
          color: Theme.of(context).colorScheme.surface,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 60),
                          textStyle: const TextStyle(
                              fontSize: 18, fontWeight: FontWeight.w700)),
                      onPressed: checked == 0 ? null : () => _finish(context),
                      child: Text('Finish ($checked of $total)'),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'More',
                    iconSize: 28,
                    onSelected: (v) {
                      if (v == 'discard') _discard(context);
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                          value: 'discard', child: Text('Discard session')),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _TaskCard extends StatefulWidget {
  const _TaskCard({
    required this.equipmentId,
    required this.unitNumber,
    required this.recordId,
    required this.result,
    required this.task,
    super.key,
  });

  final String equipmentId;
  final int unitNumber;
  final String recordId;
  final ServiceTaskResult result;
  final ServiceTask? task;

  @override
  State<_TaskCard> createState() => _TaskCardState();
}

class _TaskCardState extends State<_TaskCard> {
  late final TextEditingController _note =
      TextEditingController(text: widget.result.note);
  final _noteFocus = FocusNode();
  Timer? _debounce;
  bool _expanded = false;
  bool _saving = false;
  bool _justSaved = false;
  bool _uploading = false;
  late ServiceTaskResult _current = widget.result;
  Future<void> _chain = Future.value();
  int _pending = 0;

  @override
  void initState() {
    super.initState();
    _noteFocus.addListener(() {
      if (!_noteFocus.hasFocus) _saveNoteNow();
    });
  }

  @override
  void didUpdateWidget(_TaskCard old) {
    super.didUpdateWidget(old);
    if (_pending == 0) _current = widget.result;
    // another phone changed the note and we aren't typing: follow it
    if (!_noteFocus.hasFocus &&
        widget.result.note != _note.text &&
        widget.result.note != old.result.note) {
      _note.text = widget.result.note;
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _note.dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  /// saves go one at a time, each built on the latest local state, so a note
  /// saved on blur can never overwrite the result tapped right after it
  Future<void> _save(ServiceTaskResult next) {
    _current = next;
    _pending++;
    setState(() {
      _saving = true;
      _justSaved = false;
    });
    _chain = _chain.then((_) async {
      try {
        await ServiceSessionService.saveTask(
          equipmentId: widget.equipmentId,
          unitNumber: widget.unitNumber,
          result: next,
        );
      } catch (e) {
        if (mounted) {
          serviceSnack(context, "Couldn't save: ${serviceErrorText(e)}");
        }
      } finally {
        _pending--;
        if (mounted) {
          setState(() {
            _saving = _pending > 0;
            _justSaved = _pending == 0;
          });
        }
      }
    });
    return _chain;
  }

  void _saveNoteNow() {
    _debounce?.cancel();
    final text = _note.text.trim();
    if (text == _current.note) return;
    _save(_current.copyWith(note: text));
  }

  void _noteChanged(String _) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 900), _saveNoteNow);
  }

  Future<void> _setResult(String choice) async {
    _debounce?.cancel();
    final current = _current;
    // tap the chosen button again to uncheck
    if (current.result == choice) {
      await _save(current.copyWith(result: null, note: _note.text.trim()));
      return;
    }
    var note = _note.text.trim();
    if (choice == ServiceResult.needsAttention) {
      final entered = await _askProblem(note);
      if (entered == null || !mounted) return;
      note = entered;
      _note.text = note;
    }
    await _save(current.copyWith(result: choice, note: note));
  }

  Future<String?> _askProblem(String existing) {
    final controller = TextEditingController(text: existing);
    return showAppDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text("What's wrong?"),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 3,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            hintText: 'A few words. This goes to broken equipment.',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, controller.text.trim()),
              child: const Text('Report problem')),
        ],
      ),
    );
  }

  Future<void> _addPhoto() async {
    final source = await JobPhotoUploadService.pickPhotoSource(context);
    if (source == null || !mounted) return;
    setState(() => _uploading = true);
    try {
      final urls = await JobPhotoUploadService.pickAndUploadServicePhotos(
        equipmentId: widget.equipmentId,
        recordId: widget.recordId,
        source: source,
      );
      if (urls.isNotEmpty) {
        await _save(_current.copyWith(
            photoUrls: [..._current.photoUrls, ...urls],
            note: _note.text.trim()));
      }
    } catch (e) {
      if (mounted) serviceSnack(context, "Couldn't add the photo: ${serviceErrorText(e)}");
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = _pending > 0 ? _current : widget.result;
    final task = widget.task;
    final color = r.result == null
        ? Colors.grey.shade300
        : serviceResultColor(r.result).withValues(alpha: 0.7);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: color, width: r.result == null ? 1 : 2),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            InkWell(
              onTap: () => setState(() => _expanded = !_expanded),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(r.taskName,
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w700)),
                    ),
                    if (_saving)
                      const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                    else if (_justSaved)
                      Text('Saved',
                          style: TextStyle(
                              fontSize: 12, color: Colors.grey.shade600)),
                    Icon(_expanded ? Icons.expand_less : Icons.expand_more),
                  ],
                ),
              ),
            ),
            if (_expanded) ...[
              const Divider(),
              if (task == null)
                const Text('Instructions are loading.')
              else
                ServiceTaskInfo(task: task),
              const SizedBox(height: 8),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                _ResultButton(
                  label: 'Done',
                  icon: Icons.check_circle_outline,
                  color: serviceResultColor(ServiceResult.done),
                  selected: r.result == ServiceResult.done,
                  onTap: () => _setResult(ServiceResult.done),
                ),
                const SizedBox(width: 8),
                _ResultButton(
                  label: 'Inspected OK',
                  icon: Icons.visibility_outlined,
                  color: serviceResultColor(ServiceResult.inspectedOk),
                  selected: r.result == ServiceResult.inspectedOk,
                  onTap: () => _setResult(ServiceResult.inspectedOk),
                ),
                const SizedBox(width: 8),
                _ResultButton(
                  label: 'Problem',
                  icon: Icons.report_problem_outlined,
                  color: serviceResultColor(ServiceResult.needsAttention),
                  selected: r.result == ServiceResult.needsAttention,
                  onTap: () => _setResult(ServiceResult.needsAttention),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _note,
              focusNode: _noteFocus,
              onChanged: _noteChanged,
              minLines: 1,
              maxLines: 4,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(
                hintText: 'Add a note (optional)',
                border: OutlineInputBorder(),
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final url in r.photoUrls)
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: Image.network(url,
                        width: 56,
                        height: 56,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Container(
                            width: 56,
                            height: 56,
                            color: Colors.grey.shade200,
                            child: const Icon(Icons.broken_image_outlined))),
                  ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: _uploading ? null : _addPhoto,
                  icon: _uploading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.add_a_photo_outlined, size: 18),
                  label: const Text('Add photo'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ResultButton extends StatelessWidget {
  const _ResultButton({
    required this.label,
    required this.icon,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: SizedBox(
        height: 60,
        child: selected
            ? FilledButton(
                style: FilledButton.styleFrom(
                    backgroundColor: color,
                    padding: const EdgeInsets.symmetric(horizontal: 4)),
                onPressed: onTap,
                child: _content(Colors.white),
              )
            : OutlinedButton(
                style: OutlinedButton.styleFrom(
                    foregroundColor: color,
                    side: BorderSide(color: color.withValues(alpha: 0.6)),
                    padding: const EdgeInsets.symmetric(horizontal: 4)),
                onPressed: onTap,
                child: _content(color),
              ),
      ),
    );
  }

  Widget _content(Color fg) => Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: 22, color: fg),
          const SizedBox(height: 2),
          Text(label,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: fg)),
        ],
      );
}

// --- finish -------------------------------------------------------------------

class _FinishInput {
  const _FinishInput({required this.notes, this.cost});

  final String notes;
  final double? cost;
}

class _FinishSheet extends StatefulWidget {
  const _FinishSheet({required this.session, required this.isOwner});

  final ServiceSession session;
  final bool isOwner;

  @override
  State<_FinishSheet> createState() => _FinishSheetState();
}

class _FinishSheetState extends State<_FinishSheet> {
  late final _notes = TextEditingController(text: widget.session.notes);
  final _cost = TextEditingController();
  String? _costError;

  @override
  void dispose() {
    _notes.dispose();
    _cost.dispose();
    super.dispose();
  }

  void _submit() {
    double? cost;
    final costText = _cost.text.trim().replaceAll(r'$', '');
    if (widget.isOwner && costText.isNotEmpty) {
      cost = double.tryParse(costText);
      if (cost == null || cost < 0) {
        setState(() => _costError = 'Enter a dollar amount.');
        return;
      }
    }
    Navigator.pop(context, _FinishInput(notes: _notes.text.trim(), cost: cost));
  }

  @override
  Widget build(BuildContext context) {
    final tasks = widget.session.tasks;
    int count(String r) => tasks.where((t) => t.result == r).length;
    final unchecked = tasks.where((t) => !t.isChecked).length;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            16, 0, 16, 16 + MediaQuery.of(context).viewInsets.bottom),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Finish service',
                  style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ServicePill(
                      label: '${count(ServiceResult.done)} done',
                      color: serviceResultColor(ServiceResult.done)),
                  ServicePill(
                      label: '${count(ServiceResult.inspectedOk)} inspected OK',
                      color: serviceResultColor(ServiceResult.inspectedOk)),
                  ServicePill(
                      label:
                          '${count(ServiceResult.needsAttention)} ${count(ServiceResult.needsAttention) == 1 ? 'problem' : 'problems'}',
                      color: serviceResultColor(ServiceResult.needsAttention)),
                ],
              ),
              if (count(ServiceResult.needsAttention) > 0)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('Problems are sent to broken equipment.'),
                ),
              if (unchecked > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                      '$unchecked unchecked ${unchecked == 1 ? 'task stays' : 'tasks stay'} due.'),
                ),
              const SizedBox(height: 16),
              TextField(
                controller: _notes,
                minLines: 2,
                maxLines: 4,
                textCapitalization: TextCapitalization.sentences,
                decoration: const InputDecoration(
                    labelText: 'Notes (optional)',
                    border: OutlineInputBorder()),
              ),
              if (widget.isOwner) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _cost,
                  keyboardType:
                      const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(
                      labelText: 'Cost (optional)',
                      prefixText: r'$ ',
                      errorText: _costError,
                      border: const OutlineInputBorder()),
                ),
              ],
              const SizedBox(height: 16),
              FilledButton(
                style: FilledButton.styleFrom(
                    minimumSize: const Size(0, 60),
                    textStyle: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.w700)),
                onPressed: _submit,
                child: const Text('Save service'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
