import 'package:flutter/material.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/equipment_service.dart';
import '../../../core/services/parts_to_buy_service.dart';
import '../../../models/equipment.dart';
import '../../../models/equipment_service.dart';
import '../../../shared/widgets/app_scaffold.dart';
import 'service_common.dart';
import '../../../shared/widgets/app_selection.dart';

/// the owner's shopping list of parts, grouped by status, with a running
/// total of what's still to buy.
class ServicePartsPage extends StatelessWidget {
  const ServicePartsPage({required this.role, this.authToken, super.key});

  final String role;
  final String? authToken;

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: 'Parts list',
      role: role,
      authToken: authToken,
      selectedRoute: AppRouter.equipmentCatalog,
      body: role != 'owner'
          ? const Center(child: Text('Only the owner can see the parts list.'))
          : const _PartsBody(),
    );
  }
}

String _money(double v) => '\$${v.toStringAsFixed(2)}';

class _PartsBody extends StatelessWidget {
  const _PartsBody();

  Future<void> _edit(BuildContext context, PartToBuy? part) async {
    final items = await EquipmentService.watchAll().first;
    if (!context.mounted) return;
    await showAppDialog<void>(
      context: context,
      builder: (_) => _PartDialog(
        part: part,
        equipment: items.where((i) => i.isEquipment).toList(),
      ),
    );
  }

  Future<void> _delete(BuildContext context, PartToBuy part) async {
    final ok = await showAppDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete part?'),
        content: Text('Remove "${part.name}" from the list?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await PartsToBuyService.delete(part.id);
    } catch (e) {
      if (context.mounted) serviceSnack(context, serviceErrorText(e));
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<PartToBuy>>(
      stream: PartsToBuyService.watchAll(),
      builder: (context, snap) {
        if (snap.hasError) {
          return Center(child: Text('Failed to load: ${snap.error}'));
        }
        if (!snap.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final parts = snap.data!;
        return Stack(
          children: [
            ListView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 96),
              children: [
                Card(
                  color: Theme.of(context).colorScheme.primaryContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Row(
                      children: [
                        const Expanded(
                            child: Text('Still to buy',
                                style: TextStyle(
                                    fontSize: 16, fontWeight: FontWeight.w600))),
                        Text(_money(PartsToBuyService.buyTotal(parts)),
                            style: const TextStyle(
                                fontSize: 24, fontWeight: FontWeight.w800)),
                      ],
                    ),
                  ),
                ),
                if (parts.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 40),
                    child: Center(child: Text('No parts on the list yet.')),
                  ),
                for (final status in PartStatus.all)
                  if (parts.any((p) => p.status == status)) ...[
                    Padding(
                      padding: const EdgeInsets.only(top: 16, bottom: 6),
                      child: Text(PartStatus.label(status),
                          style: Theme.of(context).textTheme.titleMedium),
                    ),
                    for (final p in parts.where((p) => p.status == status))
                      _PartTile(
                        part: p,
                        onEdit: () => _edit(context, p),
                        onDelete: () => _delete(context, p),
                      ),
                  ],
              ],
            ),
            Positioned(
              right: 16,
              bottom: 16,
              child: FloatingActionButton.extended(
                onPressed: () => _edit(context, null),
                icon: const Icon(Icons.add),
                label: const Text('Add part'),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _PartTile extends StatelessWidget {
  const _PartTile(
      {required this.part, required this.onEdit, required this.onDelete});

  final PartToBuy part;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final qty = part.quantity == null
        ? null
        : (part.quantity == part.quantity!.roundToDouble()
            ? part.quantity!.toStringAsFixed(0)
            : '${part.quantity}');
    final bits = <String>[
      if (part.number.isNotEmpty) '#${part.number}',
      if (qty != null) 'qty $qty',
      if (part.price != null) '${_money(part.price!)} each',
      if (part.vendor.isNotEmpty) part.vendor,
    ];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onEdit,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(part.name,
                        style: const TextStyle(
                            fontWeight: FontWeight.w700, fontSize: 15)),
                    if (bits.isNotEmpty) Text(bits.join(' · ')),
                    if (part.note.isNotEmpty)
                      Text(part.note,
                          style: TextStyle(color: Colors.grey.shade700)),
                  ],
                ),
              ),
              if (part.price != null)
                Padding(
                  padding: const EdgeInsets.only(right: 4),
                  child: Text(_money(part.lineTotal),
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ),
              PopupMenuButton<String>(
                tooltip: 'Change status',
                icon: const Icon(Icons.swap_horiz),
                onSelected: (value) async {
                  if (value == '_delete') {
                    onDelete();
                    return;
                  }
                  try {
                    await PartsToBuyService.setStatus(part.id, value);
                  } catch (e) {
                    if (context.mounted) {
                      serviceSnack(context, serviceErrorText(e));
                    }
                  }
                },
                itemBuilder: (_) => [
                  for (final s in PartStatus.all)
                    PopupMenuItem(
                      value: s,
                      enabled: s != part.status,
                      height: 52,
                      child: Text('Move to ${PartStatus.label(s)}'),
                    ),
                  const PopupMenuDivider(),
                  const PopupMenuItem(
                      value: '_delete', height: 52, child: Text('Delete')),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PartDialog extends StatefulWidget {
  const _PartDialog({required this.part, required this.equipment});

  final PartToBuy? part;
  final List<EquipmentItem> equipment;

  @override
  State<_PartDialog> createState() => _PartDialogState();
}

class _PartDialogState extends State<_PartDialog> {
  late final _name = TextEditingController(text: widget.part?.name);
  late final _number = TextEditingController(text: widget.part?.number);
  late final _qty = TextEditingController(
      text: widget.part?.quantity == null ? '' : '${widget.part!.quantity}');
  late final _price = TextEditingController(
      text: widget.part?.price == null ? '' : '${widget.part!.price}');
  late final _vendor = TextEditingController(text: widget.part?.vendor);
  late final _note = TextEditingController(text: widget.part?.note);
  late String _status = widget.part?.status ?? PartStatus.buy;
  late final Set<String> _equipmentIds = {...?widget.part?.equipmentIds};
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    for (final c in [_name, _number, _qty, _price, _vendor, _note]) {
      c.dispose();
    }
    super.dispose();
  }

  double? _parse(TextEditingController c, String label) {
    final t = c.text.trim().replaceAll(r'$', '');
    if (t.isEmpty) return null;
    final v = double.tryParse(t);
    if (v == null || v < 0) throw FormatException('Check the $label.');
    return v;
  }

  Future<void> _save() async {
    if (_name.text.trim().isEmpty) {
      setState(() => _error = 'Give the part a name.');
      return;
    }
    double? qty, price;
    try {
      qty = _parse(_qty, 'quantity');
      price = _parse(_price, 'price');
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final now = DateTime.now();
    final old = widget.part;
    try {
      await PartsToBuyService.save(PartToBuy(
        id: old?.id ?? '',
        name: _name.text.trim(),
        number: _number.text.trim(),
        quantity: qty,
        price: price,
        vendor: _vendor.text.trim(),
        equipmentIds: _equipmentIds.toList(),
        status: _status,
        note: _note.text.trim(),
        createdAt: old?.createdAt ?? now,
        updatedAt: now,
      ));
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = serviceErrorText(e);
        });
      }
    }
  }

  Widget _field(TextEditingController c, String label,
          {bool number = false, int lines = 1}) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: TextField(
          controller: c,
          maxLines: lines,
          keyboardType: number
              ? const TextInputType.numberWithOptions(decimal: true)
              : null,
          decoration: InputDecoration(
              labelText: label, border: const OutlineInputBorder()),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.part == null ? 'Add part' : 'Edit part'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _field(_name, 'Name'),
              _field(_number, 'Part number'),
              Row(
                children: [
                  Expanded(child: _field(_qty, 'Quantity', number: true)),
                  const SizedBox(width: 10),
                  Expanded(child: _field(_price, 'Price each', number: true)),
                ],
              ),
              _field(_vendor, 'Vendor'),
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: DropdownButtonFormField<String>(
                  initialValue: _status,
                  decoration: const InputDecoration(
                      labelText: 'Status', border: OutlineInputBorder()),
                  items: [
                    for (final s in PartStatus.all)
                      DropdownMenuItem(value: s, child: Text(PartStatus.label(s))),
                  ],
                  onChanged: (v) => setState(() => _status = v ?? _status),
                ),
              ),
              if (widget.equipment.isNotEmpty) ...[
                Text('Used on', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final e in widget.equipment)
                      FilterChip(
                        label: Text(e.name),
                        selected: _equipmentIds.contains(e.id),
                        onSelected: (v) => setState(() =>
                            v ? _equipmentIds.add(e.id) : _equipmentIds.remove(e.id)),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              _field(_note, 'Note', lines: 2),
              if (_error != null)
                Text(_error!, style: TextStyle(color: Colors.red.shade700)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(96, 52)),
            onPressed: _saving ? null : _save,
            child: const Text('Save')),
      ],
    );
  }
}
