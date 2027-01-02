/// UI pieces for the Mowing estimate template on the Estimates page: the
/// owner's price/season editor, the summary on an estimate card, and the
/// frequency/add-on/interest chooser used when the estimate is approved.
library;

import 'package:flutter/material.dart';
import '../../../shared/widgets/cash_discount_note.dart';
import 'package:intl/intl.dart';

import '../../../core/router/app_router.dart';
import '../../../models/legal_document.dart';
import '../../../models/invoice.dart';
import '../../../models/mowing.dart';
import '../../../shared/widgets/app_selection.dart';

String _money(double value) => '\$${value.toStringAsFixed(2)}';

/// owner-side form state for a mowing estimate
class MowingFormController extends ChangeNotifier {
  MowingFormController([MowingDetails? initial]) {
    _load(initial ?? MowingDetails.defaults());
  }

  final Map<String, TextEditingController> frequencyPrices = {};
  final Map<String, TextEditingController> addOnPrices = {};
  final Map<String, TextEditingController> seasonalPrices = {};
  late DateTime seasonStart;
  late DateTime seasonEnd;
  String? frequency;
  Set<String> addOns = {};
  Set<String> interested = {};

  void _load(MowingDetails details) {
    String text(double? price) => price == null ? '' : price.toStringAsFixed(2);
    void fill(Map<String, TextEditingController> fields, List<MowingOption> options,
        Map<String, double?> prices) {
      for (final option in options) {
        final value = text(prices[option.key]);
        final existing = fields[option.key];
        if (existing == null) {
          fields[option.key] = TextEditingController(text: value);
        } else {
          existing.text = value;
        }
      }
    }

    fill(frequencyPrices, MowingCatalog.frequencies, details.frequencyPrices);
    fill(addOnPrices, MowingCatalog.addOns, details.addOnPrices);
    fill(seasonalPrices, MowingCatalog.seasonal, details.seasonalPrices);
    seasonStart = details.seasonStart;
    seasonEnd = details.seasonEnd;
    frequency = details.selection.frequency;
    addOns = details.selection.addOns.toSet();
    interested = details.selection.interested.toSet();
  }

  void reset() {
    _load(MowingDetails.defaults());
    notifyListeners();
  }

  Listenable get changes => Listenable.merge([
        this,
        ...frequencyPrices.values,
        ...addOnPrices.values,
        ...seasonalPrices.values,
      ]);

  void selectionChanged() => notifyListeners();

  MowingSelection get _selection => MowingSelection(
        frequency: frequency,
        addOns: [
          for (final o in MowingCatalog.addOns)
            if (addOns.contains(o.key)) o.key,
        ],
        interested: [
          for (final o in MowingCatalog.seasonal)
            if (interested.contains(o.key)) o.key,
        ],
      );

  MowingDetails liveDetails() {
    Map<String, double?> read(Map<String, TextEditingController> fields) => {
          for (final entry in fields.entries)
            entry.key:
                double.tryParse(entry.value.text.trim().replaceAll(r'$', '')),
        };
    return MowingDetails(
      frequencyPrices: read(frequencyPrices),
      addOnPrices: read(addOnPrices),
      seasonalPrices: read(seasonalPrices),
      seasonStart: seasonStart,
      seasonEnd: seasonEnd,
      selection: _selection,
    );
  }

  MowingDetails? toDetails({void Function(String error)? onError}) {
    Map<String, double?>? read(List<MowingOption> options,
        Map<String, TextEditingController> fields, String blankMeans) {
      final prices = <String, double?>{};
      for (final option in options) {
        final raw = fields[option.key]!.text.trim().replaceAll(r'$', '');
        if (raw.isEmpty) {
          prices[option.key] = null;
          continue;
        }
        final value = double.tryParse(raw);
        if (value == null || value < 0) {
          onError?.call('${option.name}: enter a price, or leave it blank $blankMeans.');
          return null;
        }
        prices[option.key] = value;
      }
      return prices;
    }

    final freq = read(MowingCatalog.frequencies, frequencyPrices, 'if you don\'t offer it');
    if (freq == null) return null;
    if (freq.values.every((price) => price == null)) {
      onError?.call('Enter a price per mow for weekly, every other week, or both.');
      return null;
    }
    final adds = read(MowingCatalog.addOns, addOnPrices, 'to price it later');
    if (adds == null) return null;
    final seasonal = read(MowingCatalog.seasonal, seasonalPrices, 'to quote it later');
    if (seasonal == null) return null;
    if (!seasonEnd.isAfter(seasonStart)) {
      onError?.call('The season has to end after it starts.');
      return null;
    }
    if (frequency != null && freq[frequency] == null) {
      onError?.call('The frequency you ticked needs a price.');
      return null;
    }
    return MowingDetails(
      frequencyPrices: freq,
      addOnPrices: adds,
      seasonalPrices: seasonal,
      seasonStart: seasonStart,
      seasonEnd: seasonEnd,
      selection: _selection,
    );
  }

  @override
  void dispose() {
    for (final c in [
      ...frequencyPrices.values,
      ...addOnPrices.values,
      ...seasonalPrices.values,
    ]) {
      c.dispose();
    }
    super.dispose();
  }
}

/// owner editor: per-mow prices, add-on prices, seasonal starting prices,
/// the season, and an optional pre-selection
class MowingEditor extends StatefulWidget {
  const MowingEditor({required this.controller, super.key});

  final MowingFormController controller;

  @override
  State<MowingEditor> createState() => _MowingEditorState();
}

class _MowingEditorState extends State<MowingEditor> {
  MowingFormController get _c => widget.controller;

  Widget _row({
    required MowingOption option,
    required bool selected,
    required ValueChanged<bool> onSelected,
    required TextEditingController priceController,
    required String blankHint,
    String suffix = '',
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Checkbox(
            value: selected,
            onChanged: (value) {
              setState(() => onSelected(value ?? false));
              _c.selectionChanged();
            },
          ),
          Expanded(
            child: Tooltip(message: option.description, child: Text(option.name)),
          ),
          SizedBox(
            width: 150,
            child: TextField(
              controller: priceController,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                isDense: true,
                prefixText: '\$',
                suffixText: suffix,
                hintText: blankHint,
                border: const OutlineInputBorder(),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _heading(BuildContext context, String title, String hint) {
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleSmall),
          Text(hint,
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: Theme.of(context).colorScheme.outline)),
        ],
      ),
    );
  }

  Future<void> _pickDate({required bool start}) async {
    final current = start ? _c.seasonStart : _c.seasonEnd;
    final picked = await showDatePicker(
      context: context,
      initialDate: current,
      firstDate: DateTime(current.year - 1),
      lastDate: DateTime(current.year + 3),
    );
    if (picked == null) return;
    setState(() => start ? _c.seasonStart = picked : _c.seasonEnd = picked);
    _c.selectionChanged();
  }

  @override
  Widget build(BuildContext context) {
    final fmt = DateFormat('MMM d, y');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Priced per mow. Leave a frequency blank if you don\'t offer it. Tick what the '
          'client already chose, or leave it unticked so they pick on their quote.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        _heading(context, 'Season', 'Full-season contract; the last mow is free'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              onPressed: () => _pickDate(start: true),
              icon: const Icon(Icons.event_outlined, size: 18),
              label: Text('Starts ${fmt.format(_c.seasonStart)}'),
            ),
            OutlinedButton.icon(
              onPressed: () => _pickDate(start: false),
              icon: const Icon(Icons.event_outlined, size: 18),
              label: Text('Ends ${fmt.format(_c.seasonEnd)}'),
            ),
          ],
        ),
        _heading(context, 'Price per mow', 'Choose one'),
        for (final option in MowingCatalog.frequencies)
          _row(
            option: option,
            selected: _c.frequency == option.key,
            onSelected: (value) => _c.frequency = value ? option.key : null,
            priceController: _c.frequencyPrices[option.key]!,
            blankHint: 'Not offered',
            suffix: '/mow',
          ),
        _heading(context, 'Add to every mow', 'Blank = price it later'),
        for (final option in MowingCatalog.addOns)
          _row(
            option: option,
            selected: _c.addOns.contains(option.key),
            onSelected: (value) =>
                value ? _c.addOns.add(option.key) : _c.addOns.remove(option.key),
            priceController: _c.addOnPrices[option.key]!,
            blankHint: 'Price later',
            suffix: '/mow',
          ),
        _heading(context, 'Seasonal services', 'Interest only; quoted separately'),
        for (final option in MowingCatalog.seasonal)
          _row(
            option: option,
            selected: _c.interested.contains(option.key),
            onSelected: (value) => value
                ? _c.interested.add(option.key)
                : _c.interested.remove(option.key),
            priceController: _c.seasonalPrices[option.key]!,
            blankHint: 'Quote later',
          ),
      ],
    );
  }
}

/// read-only view of a mowing estimate on its card
class MowingSummary extends StatelessWidget {
  const MowingSummary(
      {required this.details,
      this.oneTimeWork = const [],
      this.cashDiscountPercent,
      super.key});

  final MowingDetails details;
  final double? cashDiscountPercent;

  /// the estimate's line items: billed once, with the first mow
  final List<InvoiceServiceItem> oneTimeWork;

  Widget _option(BuildContext context,
      {required MowingOption option, required String price, required bool selected}) {
    final color = selected ? Theme.of(context).colorScheme.primary : null;
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(selected ? Icons.check_circle : Icons.circle_outlined,
              size: 18, color: color ?? Theme.of(context).colorScheme.outline),
          const SizedBox(width: 8),
          Expanded(
            child: Tooltip(
              message: option.description,
              child: Text(option.name,
                  style: TextStyle(
                      fontWeight: selected ? FontWeight.w700 : null, color: color)),
            ),
          ),
          Text(price, style: TextStyle(fontWeight: selected ? FontWeight.w700 : null)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final titleStyle = Theme.of(context).textTheme.titleSmall;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Season: ${details.seasonText}', style: titleStyle),
        Text(MowingCatalog.included, style: Theme.of(context).textTheme.bodySmall),
        const SizedBox(height: 8),
        Text('Price per mow', style: titleStyle),
        const SizedBox(height: 6),
        for (final option in details.offeredFrequencies)
          _option(context,
              option: option,
              price: '${_money(details.frequencyPrices[option.key]!)} / mow',
              selected: details.selection.frequency == option.key),
        const SizedBox(height: 8),
        Text('Add to every mow', style: titleStyle),
        const SizedBox(height: 6),
        for (final option in MowingCatalog.addOns)
          _option(context,
              option: option,
              price: details.addOnPrices[option.key] == null
                  ? 'Price later'
                  : '${_money(details.addOnPrices[option.key]!)} / mow',
              selected: details.selection.addOns.contains(option.key)),
        if (details.pickedInterests.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('Interested in', style: titleStyle),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final option in details.pickedInterests)
                Chip(
                  visualDensity: VisualDensity.compact,
                  label: Text(details.seasonalPrices[option.key] == null
                      ? option.name
                      : '${option.name} (from ${_money(details.seasonalPrices[option.key]!)})'),
                ),
            ],
          ),
        ],
        if (oneTimeWork.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text('One-time work (billed with the first mow)', style: titleStyle),
          const SizedBox(height: 6),
          for (final item in oneTimeWork)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Expanded(child: Text(item.name)),
                  Text(item.priceLabel),
                ],
              ),
            ),
        ],
        const Divider(height: 16),
        if (!details.hasFrequency)
          const Text('The price per mow depends on how often they pick.',
              style: TextStyle(fontStyle: FontStyle.italic))
        else ...[
          Row(
            children: [
              const Expanded(
                  child: Text('Per mow', style: TextStyle(fontWeight: FontWeight.w700))),
              Text(
                '${_money(details.perMow)}'
                '${details.hasUponRequestSelected ? ' + items priced later' : ''}',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ],
          ),
          CashDiscountNote(
              total: details.perMow,
              percent: cashDiscountPercent,
              perMow: true,
              oneTime:
                  oneTimeWork.fold<double>(0, (acc, s) => acc + s.price)),
        ],
        Text('Billed after each mow. Last mow of the season free.',
            style: Theme.of(context).textTheme.bodySmall),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: () => Navigator.pushNamed(
              context,
              AppRouter.legalDocument,
              arguments: {'documentId': LegalDocumentIds.mowingPolicy},
            ),
            icon: const Icon(Icons.description_outlined, size: 18),
            label: const Text('View Lawn Mowing Policy'),
          ),
        ),
      ],
    );
  }
}

/// pick (or confirm) the frequency, add-ons and interests when a mowing
/// estimate is approved, by the client in-app or by the owner recording a
/// phone/text approval. A frequency is required. Null on cancel.
Future<MowingSelection?> showMowingSelectionDialog(
  BuildContext context, {
  required MowingDetails details,
  required String confirmLabel,
}) {
  return showAppDialog<MowingSelection>(
    context: context,
    builder: (_) =>
        _MowingSelectionDialog(details: details, confirmLabel: confirmLabel),
  );
}

class _MowingSelectionDialog extends StatefulWidget {
  const _MowingSelectionDialog({required this.details, required this.confirmLabel});

  final MowingDetails details;
  final String confirmLabel;

  @override
  State<_MowingSelectionDialog> createState() => _MowingSelectionDialogState();
}

class _MowingSelectionDialogState extends State<_MowingSelectionDialog> {
  late String? _frequency = widget.details.offeredFrequencies.length == 1
      ? widget.details.offeredFrequencies.first.key
      : widget.details.selection.frequency;
  late final Set<String> _addOns = widget.details.selection.addOns.toSet();
  late final Set<String> _interested = widget.details.selection.interested.toSet();

  Widget _choice({
    required MowingOption option,
    required String price,
    required bool selected,
    required ValueChanged<bool> onChanged,
  }) {
    return CheckboxListTile(
      contentPadding: EdgeInsets.zero,
      controlAffinity: ListTileControlAffinity.leading,
      value: selected,
      onChanged: (value) => setState(() => onChanged(value ?? false)),
      title: Row(
        children: [
          Expanded(
              child: Text(option.name,
                  style: const TextStyle(fontWeight: FontWeight.w600))),
          Text(price),
        ],
      ),
      subtitle: Text(option.description),
    );
  }

  @override
  Widget build(BuildContext context) {
    final d = widget.details;
    final titleStyle = Theme.of(context).textTheme.titleSmall;
    return AlertDialog(
      title: const Text('Choose your mowing'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Season: ${d.seasonText}'),
              const SizedBox(height: 8),
              Text('How often (choose one)', style: titleStyle),
              for (final option in d.offeredFrequencies)
                _choice(
                  option: option,
                  price: '${_money(d.frequencyPrices[option.key]!)} / mow',
                  selected: _frequency == option.key,
                  onChanged: (value) => _frequency = value ? option.key : null,
                ),
              const SizedBox(height: 8),
              Text('Add to every mow (optional)', style: titleStyle),
              for (final option in MowingCatalog.addOns)
                _choice(
                  option: option,
                  price: d.addOnPrices[option.key] == null
                      ? 'Price later'
                      : '${_money(d.addOnPrices[option.key]!)} / mow',
                  selected: _addOns.contains(option.key),
                  onChanged: (value) =>
                      value ? _addOns.add(option.key) : _addOns.remove(option.key),
                ),
              const SizedBox(height: 8),
              Text('Interested in (optional, quoted later)', style: titleStyle),
              for (final option in MowingCatalog.seasonal)
                _choice(
                  option: option,
                  price: d.seasonalPrices[option.key] == null
                      ? 'Quote later'
                      : 'From ${_money(d.seasonalPrices[option.key]!)}',
                  selected: _interested.contains(option.key),
                  onChanged: (value) => value
                      ? _interested.add(option.key)
                      : _interested.remove(option.key),
                ),
              if (_frequency == null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('Pick how often to continue.',
                      style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _frequency == null
              ? null
              : () => Navigator.of(context).pop(MowingSelection(
                    frequency: _frequency,
                    addOns: [
                      for (final o in MowingCatalog.addOns)
                        if (_addOns.contains(o.key)) o.key,
                    ],
                    interested: [
                      for (final o in MowingCatalog.seasonal)
                        if (_interested.contains(o.key)) o.key,
                    ],
                  )),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
