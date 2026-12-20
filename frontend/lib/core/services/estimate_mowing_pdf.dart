/// the body of a Lawn Mowing estimate PDF (estimate.type == 'mowing'): the
/// frequency cards, the per-mow add-ons, the seasonal services the client
/// is interested in, and the per-mow total. Mirrors the backend's
/// `_mowing_pdf` (quote_link_service.py) so the client's signed copy and
/// this download match; change both together.
library;

import 'package:pdf/widgets.dart' as pw;

import '../../models/estimate.dart';
import '../../models/mowing.dart';
import 'estimate_fall_cleanup_pdf.dart';
import 'pdf_layout_helpers.dart';

class EstimateMowingPdf {
  EstimateMowingPdf._();

  static String _price(double? value, String missing) =>
      value == null ? missing : PdfLayoutHelpers.currency.format(value);

  static List<pw.Widget> body(Estimate estimate) {
    final details = estimate.mowing!;
    final selection = details.selection;
    final currency = PdfLayoutHelpers.currency;

    final breakdown = <List<String>>[];
    var uponRequest = false;
    final freq = selection.frequency;
    if (freq != null && MowingCatalog.find(MowingCatalog.frequencies, freq) != null) {
      breakdown.add([
        'Mowing: ${MowingCatalog.find(MowingCatalog.frequencies, freq)!.name}',
        _price(details.frequencyPrices[freq], 'Upon Request'),
      ]);
    }
    for (final option in MowingCatalog.addOns) {
      if (!selection.addOns.contains(option.key)) continue;
      final price = details.addOnPrices[option.key];
      uponRequest = uponRequest || price == null;
      breakdown.add(['Add-on: ${option.name}', _price(price, 'Upon Request')]);
    }
    final season = details.seasonText;

    return [
      EstimateFallCleanupPdf.cardRow(
        title: 'Mowing Frequency',
        hint: 'Choose one',
        cards: [
          for (final option in MowingCatalog.frequencies)
            (
              name: option.name,
              description: option.description,
              price: PdfLayoutHelpers.withRegular(
                  _price(details.frequencyPrices[option.key], 'Not offered') +
                      (details.frequencyPrices[option.key] != null
                          ? ' / mow'
                          : ''),
                  details.frequencyPrices[option.key],
                  estimate.cashDiscountPercent,
                  suffix: ' / mow'),
              selected: option.key == freq,
            ),
        ],
      ),
      pw.SizedBox(height: 16),
      EstimateFallCleanupPdf.checkTable(
        title: 'Add to Every Mow',
        hint: 'Add any',
        header: 'Add-on (per mow)',
        rows: [
          for (final option in MowingCatalog.addOns)
            (
              name: option.name,
              description: option.description,
              price: PdfLayoutHelpers.withRegular(
                  _price(details.addOnPrices[option.key], 'Upon Request'),
                  details.addOnPrices[option.key],
                  estimate.cashDiscountPercent),
              checked: selection.addOns.contains(option.key),
            ),
        ],
      ),
      pw.SizedBox(height: 16),
      EstimateFallCleanupPdf.checkTable(
        title: 'Seasonal Services',
        hint: 'Interested? Quoted separately',
        header: 'Service',
        rows: [
          for (final option in MowingCatalog.seasonal)
            (
              name: option.name,
              description: option.description,
              price: details.seasonalPrices[option.key] == null
                  ? 'Quote later'
                  : 'From ${currency.format(details.seasonalPrices[option.key])}',
              checked: selection.interested.contains(option.key),
            ),
        ],
      ),
      if (estimate.services.isNotEmpty) ...[
        pw.SizedBox(height: 16),
        EstimateFallCleanupPdf.sectionHeading(
            'One-Time Work', 'Billed once, with your first mow'),
        PdfLayoutHelpers.buildItemsTable(
          headers: const <String>['Line Item', 'Amount'],
          data: estimate.services.map((item) {
            final lines = <String>[item.name];
            if (item.description.isNotEmpty) lines.add(item.description);
            if (item.isPerUnit) {
              lines.add(
                  '${item.quantity} ${item.unit ?? 'unit'} x ${currency.format(item.unitPrice!)}');
            }
            return <Object>[
              lines.join('\n'),
              PdfLayoutHelpers.amountCell(
                  item.price, estimate.cashDiscountPercent),
            ];
          }).toList(),
        ),
      ],
      pw.SizedBox(height: 14),
      if (!details.hasFrequency)
        pw.Align(
          alignment: pw.Alignment.centerRight,
          child: pw.Text('Your price per mow depends on the options you choose.',
              style: pw.TextStyle(fontSize: 11, fontStyle: pw.FontStyle.italic)),
        )
      else
        EstimateFallCleanupPdf.totalBox(
          breakdown: [
            ...breakdown,
            ...PdfLayoutHelpers.cashBreakdown(
                estimate.total, estimate.cashDiscountPercent,
                label: 'Regular price per mow'),
          ],
          totalText: 'Per mow: ${currency.format(estimate.total)}'
              '${uponRequest ? ' + items upon request' : ''}',
          subText: '${season.isEmpty ? '' : 'Season: $season. '}'
              'Last mow of the season free.'
              '${estimate.services.isEmpty ? '' : ' One-time work: ${currency.format(estimate.services.fold<double>(0, (sum, s) => sum + s.price))}, billed with your first mow.'}',
        ),
    ];
  }
}
