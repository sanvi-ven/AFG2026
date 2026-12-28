/// shared layout building blocks for the estimate/invoice PDFs, so both
/// documents look like one consistent, professional system instead of two
/// independently-drifting copies.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../models/cash_discount.dart';
import '../../models/client_profile.dart';
import '../../models/client_property.dart';
import '../../models/invoice.dart';
import '../../models/legal_document.dart';
import '../../models/owner_settings.dart';

class PdfLayoutHelpers {
  PdfLayoutHelpers._();

  /// deep forest green accent, fitting a landscaping business — a fixed
  /// visual upgrade over the previous plain black/gray, not owner-configurable.
  static const accentColor = PdfColor.fromInt(0xFF2E5339);
  static final currency = NumberFormat.currency(symbol: r'$', decimalDigits: 2);

  /// resolve logo bytes from base64, url, or local asset fallback in priority order
  static Future<Uint8List?> resolveLogoBytes(
      String? logoBase64, String? logoUrl) async {
    if (logoBase64 != null && logoBase64.isNotEmpty) {
      try {
        return base64Decode(logoBase64);
      } catch (_) {
        // fall through
      }
    }

    final remoteUrl = logoUrl?.trim() ?? '';
    if (remoteUrl.isNotEmpty) {
      try {
        final response = await http
            .get(Uri.parse(remoteUrl))
            .timeout(const Duration(seconds: 15));
        if (response.statusCode >= 200 && response.statusCode < 300) {
          return response.bodyBytes;
        }
      } catch (_) {
        // fall through
      }
    }

    try {
      final localAsset = await rootBundle.load('assets/logos/logo.png');
      return localAsset.buffer.asUint8List();
    } catch (_) {
      return null;
    }
  }

  /// letterhead: logo + company name/address/phone/email
  static pw.Widget buildLetterhead(
      {required OwnerSettings ownerSettings, Uint8List? logoBytes}) {
    final companyName = ownerSettings.companyName.trim().isEmpty
        ? 'Business Name'
        : ownerSettings.companyName.trim();
    final companyAddress = ownerSettings.address.trim().isEmpty
        ? 'Business address unavailable'
        : ownerSettings.address.trim();
    final contactLine = [ownerSettings.phone.trim(), ownerSettings.email.trim()]
        .where((value) => value.isNotEmpty)
        .join('   ·   ');

    return pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        if (logoBytes != null)
          pw.Container(
            width: 72,
            height: 72,
            margin: const pw.EdgeInsets.only(right: 16),
            child: pw.Image(pw.MemoryImage(logoBytes), fit: pw.BoxFit.contain),
          ),
        pw.Expanded(
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text(
                companyName,
                style: pw.TextStyle(
                    fontSize: 20,
                    fontWeight: pw.FontWeight.bold,
                    color: accentColor),
              ),
              pw.SizedBox(height: 4),
              pw.Text(companyAddress, style: const pw.TextStyle(fontSize: 10)),
              if (contactLine.isNotEmpty)
                pw.Text(contactLine, style: const pw.TextStyle(fontSize: 10)),
            ],
          ),
        ),
      ],
    );
  }

  /// the "Bill To" text: who pays and where they're billed, then where the
  /// work is when that's somewhere else. [property] is the document's one
  /// property; with [several], each group of lines names its own instead.
  /// [template] (cleanup and mowing) always labels the service address and
  /// leaves out the phone. Mirrored by bill_to_lines() in backend
  /// quote_link_service.py.
  static List<String> billToLines({
    required ClientProfile? client,
    required String fallbackClientId,
    PropertyRef? property,
    bool several = false,
    bool template = false,
  }) {
    if (client == null) return ['Client ID: $fallbackClientId'];
    final name = client.fullName.trim();
    final billed = client.billToAddress.trim();
    final service = several ? '' : (property?.address ?? client.address).trim();
    final showBilled = client.hasSeparateBilling || !template;
    return [
      client.billToName.trim().isEmpty ? fallbackClientId : client.billToName.trim(),
      if (client.billingName.isNotEmpty && client.billingName != name) 'Attn: $name',
      if (showBilled) billed,
      if (!template) client.phoneNumber.trim(),
      client.realEmail.trim(),
      if (service.isNotEmpty && (template || service != billed))
        'Service address: $service',
    ].where((line) => line.isNotEmpty).toList();
  }

  static pw.Widget buildBillTo(
      {required ClientProfile? client,
      required String fallbackClientId,
      PropertyRef? property,
      bool several = false,
      bool template = false}) {
    final lines = billToLines(
        client: client,
        fallbackClientId: fallbackClientId,
        property: property,
        several: several,
        template: template);
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Text(
          'BILL TO',
          style: pw.TextStyle(
              fontSize: 10, fontWeight: pw.FontWeight.bold, color: accentColor),
        ),
        pw.SizedBox(height: 4),
        for (final line in lines)
          pw.Text(line, style: const pw.TextStyle(fontSize: 11)),
      ],
    );
  }

  /// the line items: one table, or one per property with its address above
  /// and its subtotal below
  static List<pw.Widget> lineItems(
      List<InvoiceServiceItem> services, double? cashDiscountPercent) {
    pw.Widget table(List<InvoiceServiceItem> items) => buildItemsTable(
          headers: const <String>['Line Item', 'Amount'],
          data: [
            for (final item in items)
              <Object>[
                [
                  item.name,
                  if (item.description.isNotEmpty) item.description,
                  if (item.isPerUnit)
                    '${item.quantity} ${item.unit ?? 'unit'} x ${currency.format(item.unitPrice!)}',
                ].join('\n'),
                amountCell(item.price, cashDiscountPercent),
              ],
          ],
        );
    if (!PropertySplit.hasSeveral(services)) return [table(services)];
    final groups = PropertySplit.groups(services);
    return [
      for (final (i, group) in groups.indexed) ...[
        if (i > 0) pw.SizedBox(height: 14),
        pw.Text(group.label,
            style: pw.TextStyle(
                fontSize: 12,
                fontWeight: pw.FontWeight.bold,
                color: accentColor)),
        pw.SizedBox(height: 4),
        table(group.lines),
        if (group.property != null)
          pw.Padding(
            padding: const pw.EdgeInsets.only(top: 4),
            child: pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Text('Subtotal: ${currency.format(group.subtotal)}',
                  style: const pw.TextStyle(fontSize: 10)),
            ),
          ),
      ],
    ];
  }

  /// page theme carrying the standard letter format/margin, plus an optional
  /// large diagonal translucent status stamp (e.g. APPROVED/DECLINED/PAID)
  /// painted as the page background.
  static pw.PageTheme pageTheme(
      {String? watermarkText,
      PdfColor watermarkColor = const PdfColor(0.7, 0.1, 0.1, 0.28)}) {
    return pw.PageTheme(
      pageFormat: PdfPageFormat.letter,
      margin: const pw.EdgeInsets.all(28),
      buildBackground: watermarkText == null
          ? null
          : (context) => pw.Center(
                child: pw.Watermark.text(
                  watermarkText,
                  angle: 0.5,
                  style: pw.TextStyle(
                      color: watermarkColor,
                      fontWeight: pw.FontWeight.bold,
                      fontSize: 90),
                ),
              ),
    );
  }

  /// footer: a thin divider, a thank-you note, contact info, and page numbers
  static pw.Widget footer(pw.Context context,
      {required OwnerSettings ownerSettings}) {
    final contactLine = [ownerSettings.phone.trim(), ownerSettings.email.trim()]
        .where((value) => value.isNotEmpty)
        .join('   ·   ');

    return pw.Column(
      mainAxisSize: pw.MainAxisSize.min,
      children: [
        pw.Divider(color: PdfColors.grey300, height: 12),
        pw.Row(
          mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
          children: [
            pw.Text('Thank you for your business!',
                style:
                    const pw.TextStyle(fontSize: 9, color: PdfColors.grey700)),
            if (contactLine.isNotEmpty)
              pw.Text(contactLine,
                  style: const pw.TextStyle(
                      fontSize: 9, color: PdfColors.grey700)),
            pw.Text(
              'Page ${context.pageNumber} of ${context.pagesCount}',
              style: const pw.TextStyle(fontSize: 9, color: PdfColors.grey700),
            ),
          ],
        ),
      ],
    );
  }

  /// shared restyled items table: bordered, alternating row shading, accent
  /// header, and a fixed-width Amount column so its header/prices never wrap
  static pw.Widget buildItemsTable(
      {required List<String> headers, required List<List<Object>> data}) {
    return pw.TableHelper.fromTextArray(
      headers: headers,
      data: data,
      border: pw.TableBorder.all(color: PdfColors.grey300, width: 0.5),
      headerStyle: pw.TextStyle(
          fontWeight: pw.FontWeight.bold, color: PdfColors.white, fontSize: 11),
      headerDecoration: const pw.BoxDecoration(color: accentColor),
      oddRowDecoration:
          const pw.BoxDecoration(color: PdfColor.fromInt(0xFFF3F6F3)),
      cellPadding: const pw.EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      cellStyle: const pw.TextStyle(fontSize: 10),
      columnWidths: const {
        0: pw.FlexColumnWidth(3.5),
        1: pw.FixedColumnWidth(85),
      },
      cellAlignments: {
        0: pw.Alignment.centerLeft,
        1: pw.Alignment.centerRight,
      },
    );
  }

  /// an Amount cell: the cash price, and under it in small type the
  /// regular price when the document carries a cash discount
  static Object amountCell(double cash, double? cashDiscountPercent,
      {String? text}) {
    final shown = text ?? _signed(cash);
    if (!CashDiscount.isOn(cashDiscountPercent)) return shown;
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        pw.Text(shown,
            style: pw.TextStyle(fontSize: 11, fontWeight: pw.FontWeight.bold)),
        pw.Text(
            'Regular ${_signed(CashDiscount.regular(cash, cashDiscountPercent))}',
            style: const pw.TextStyle(fontSize: 7.5, color: PdfColors.grey700)),
      ],
    );
  }

  /// a card/table price string with the regular price on a second line
  /// ("\$40.00\nRegular \$41.45"); [priceText] renders the second line small
  static String withRegular(String shown, double? cash, double? percent,
      {String suffix = ''}) {
    if (cash == null || cash == 0 || !CashDiscount.isOn(percent)) return shown;
    return '$shown\nRegular ${_signed(CashDiscount.regular(cash, percent))}$suffix';
  }

  /// renders a [withRegular] string: first line in [style], the rest small
  static pw.Widget priceText(String price, pw.TextStyle style,
      {pw.CrossAxisAlignment align = pw.CrossAxisAlignment.end}) {
    final parts = price.split('\n');
    if (parts.length == 1) return pw.Text(price, style: style);
    return pw.Column(crossAxisAlignment: align, children: [
      pw.Text(parts.first, style: style),
      for (final rest in parts.skip(1))
        pw.Text(rest,
            style: pw.TextStyle(
                fontSize: 7.5,
                color: style.color == PdfColors.white
                    ? PdfColors.white
                    : PdfColors.grey700)),
    ]);
  }

  /// breakdown rows for a cash discount: the regular total and the discount
  static List<List<String>> cashBreakdown(double cashTotal, double? percent,
      {String label = 'Regular total'}) {
    if (!CashDiscount.isOn(percent)) return const [];
    return [
      [label, currency.format(CashDiscount.regularTotal(cashTotal, percent))],
      [
        CashDiscount.label(percent),
        '-${currency.format(CashDiscount.amount(cashTotal, percent))}'
      ],
    ];
  }

  static String _signed(double v) =>
      v < 0 ? '-${currency.format(-v)}' : currency.format(v);

  /// the total box's lines with a cash discount: regular total, the cash
  /// discount, then the cash total (large). [label] names the total
  /// ("Total", "Per mow").
  static pw.Widget cashTotals(double cashTotal, double cashDiscountPercent,
      {String label = 'Total', String suffix = ''}) {
    final regular = CashDiscount.regularTotal(cashTotal, cashDiscountPercent);
    final off = CashDiscount.amount(cashTotal, cashDiscountPercent);
    const small = pw.TextStyle(fontSize: 9.5);
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.end,
      children: [
        pw.Text('Regular ${label.toLowerCase()}: ${currency.format(regular)}$suffix',
            style: small),
        pw.Text('${CashDiscount.label(cashDiscountPercent)}: -${currency.format(off)}',
            style: small),
        pw.SizedBox(height: 3),
        pw.Text('$label: ${currency.format(cashTotal)}$suffix',
            style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold)),
      ],
    );
  }

  /// renders a legal_documents body (e.g. the Fall Cleanup Policy) with the
  /// same mini-markup LegalDocumentBody uses in-app: "# " title, "## "
  /// heading, "- " bullet, "**text**" bold, blank line = new paragraph
  static List<pw.Widget> buildMarkup(String content) {
    final widgets = <pw.Widget>[];
    for (final block in LegalDocument.splitBlocks(content)) {
      final trimmed = block.trim();
      if (trimmed.isEmpty) continue;

      if (trimmed.startsWith('# ')) {
        widgets.add(pw.Padding(
          padding: const pw.EdgeInsets.only(bottom: 10),
          child: pw.Text(trimmed.substring(2).trim(),
              style: pw.TextStyle(
                  fontSize: 16,
                  fontWeight: pw.FontWeight.bold,
                  color: accentColor)),
        ));
        continue;
      }
      if (trimmed.startsWith('## ')) {
        widgets.add(pw.Padding(
          padding: const pw.EdgeInsets.only(top: 10, bottom: 4),
          child: pw.Text(trimmed.substring(3).trim(),
              style: pw.TextStyle(
                  fontSize: 12,
                  fontWeight: pw.FontWeight.bold,
                  color: accentColor)),
        ));
        continue;
      }

      final lines = trimmed.split('\n');
      if (lines.every((line) => line.trimLeft().startsWith('- '))) {
        for (final line in lines) {
          widgets.add(pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 3, left: 4),
            child: pw.Row(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                // drawn, since the built-in Helvetica has no "•" glyph
                pw.Container(
                  width: 3,
                  height: 3,
                  margin: const pw.EdgeInsets.only(top: 4.5, right: 7),
                  decoration: const pw.BoxDecoration(
                      color: PdfColors.black, shape: pw.BoxShape.circle),
                ),
                pw.Expanded(
                  child: pw.RichText(
                    text: pw.TextSpan(
                        children:
                            _inlineBold(line.trimLeft().substring(2).trim())),
                  ),
                ),
              ],
            ),
          ));
        }
        widgets.add(pw.SizedBox(height: 4));
        continue;
      }

      widgets.add(pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 6),
        child: pw.RichText(text: pw.TextSpan(children: _inlineBold(trimmed))),
      ));
    }
    return widgets;
  }

  static List<pw.InlineSpan> _inlineBold(String text) {
    const baseStyle = pw.TextStyle(fontSize: 10);
    final spans = <pw.InlineSpan>[];
    var lastEnd = 0;
    for (final match in RegExp(r'\*\*(.+?)\*\*').allMatches(text)) {
      if (match.start > lastEnd) {
        spans.add(pw.TextSpan(
            text: text.substring(lastEnd, match.start), style: baseStyle));
      }
      spans.add(pw.TextSpan(
          text: match.group(1),
          style: baseStyle.copyWith(fontWeight: pw.FontWeight.bold)));
      lastEnd = match.end;
    }
    if (lastEnd < text.length) {
      spans.add(pw.TextSpan(text: text.substring(lastEnd), style: baseStyle));
    }
    return spans;
  }

  /// replace `{Key}` placeholders in a file-name template with their values
  static String resolveFileNameTemplate(
      String template, Map<String, String> values) {
    var result = template;
    values.forEach((key, value) => result = result.replaceAll('{$key}', value));
    return result;
  }

  static String sanitizeFilePart(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return 'document';
    return trimmed.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  }
}
