/// made with help of chatgpt 4.0, prompt: help me create a Flutter service that generates branded estimate PDFs using the pdf package
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:intl/intl.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../models/cash_discount.dart';
import '../../models/client_profile.dart';
import '../../models/client_property.dart';
import '../../models/estimate.dart';
import '../../models/legal_document.dart';
import '../../models/mowing.dart';
import '../../models/owner_settings.dart';
import 'client_profile_service.dart';
import 'estimate_fall_cleanup_pdf.dart';
import 'estimate_mowing_pdf.dart';
import 'legal_document_service.dart';
import 'owner_settings_service.dart';
import 'pdf_download_service.dart';
import 'pdf_layout_helpers.dart';

/// generates and downloads estimate pdfs with company branding and estimate details
class EstimatePdfService {
  EstimatePdfService._();

  /// how long a quoted price is honored, shown as "Valid until" on the PDF
  static const estimateValidityDays = 30;

  /// generates estimate pdf and downloads it, named per the owner's
  /// configured estimate file-name template
  /// [group]: every estimate quoted together with this one (several
  /// properties), itself included. They all go in the one PDF.
  static Future<String?> generateAndDownloadEstimatePdf(
      {required Estimate estimate, List<Estimate> group = const []}) async {
    final estimates = group.length > 1 ? group : [estimate];
    final bytes = await buildEstimatePdf(estimates: estimates);

    OwnerSettings ownerSettings;
    try {
      ownerSettings = await OwnerSettingsService.fetch();
    } catch (_) {
      ownerSettings = OwnerSettings.empty();
    }

    ClientProfile? client;
    try {
      client = await ClientProfileService.fetchBySignupId(estimate.clientId);
    } catch (_) {
      client = null;
    }

    final first = estimates.first.estimateNumber.trim();
    final part = first.isEmpty
        ? estimate.id
        : estimates.length == 1
            ? first
            : '$first to ${estimates.last.estimateNumber.trim()}';
    final resolved = PdfLayoutHelpers.resolveFileNameTemplate(
      ownerSettings.estimateFileNameTemplate,
      {
        'CompanyName': ownerSettings.companyName.trim().isEmpty
            ? 'Business'
            : ownerSettings.companyName.trim(),
        'EstimateNumber': part,
        'ClientName': client?.fullName.trim().isEmpty ?? true
            ? estimate.clientId
            : client!.fullName.trim(),
        'Date': DateFormat('yyyy-MM-dd').format(estimate.createdAt),
      },
    );
    final fileName = '${PdfLayoutHelpers.sanitizeFilePart(resolved)}.pdf';
    return downloadPdfBytes(bytes: bytes, fileName: fileName);
  }

  /// builds complete pdf with company header, client info, estimate details,
  /// services table, and total. A fall cleanup estimate uses its own body
  /// (package/disposal cards, extras, additional work) under the same
  /// header/footer, and always carries the Fall Cleanup Policy as trailing
  /// pages, since its Terms say the policy is provided with the estimate.
  /// Several (one per property) get a first page listing them all with the
  /// combined price, then each one in full, then the policy once.
  static Future<Uint8List> buildEstimatePdf(
      {required List<Estimate> estimates}) async {
    OwnerSettings ownerSettings;
    try {
      ownerSettings = await OwnerSettingsService.fetch();
    } catch (_) {
      ownerSettings = OwnerSettings.empty();
    }

    ClientProfile? client;
    try {
      client =
          await ClientProfileService.fetchBySignupId(estimates.first.clientId);
    } catch (_) {
      client = null;
    }

    final logoBytes = await PdfLayoutHelpers.resolveLogoBytes(
        ownerSettings.logoBase64, ownerSettings.logoUrl);

    final policies = <String, LegalDocument>{};
    for (final estimate in estimates) {
      if (!estimate.isCleanup && !estimate.isMowing) continue;
      final policyName = estimate.isMowing
          ? 'Lawn Mowing Policy'
          : estimate.fallCleanup!.season.policyTitle;
      final id = estimate.isMowing
          ? LegalDocumentIds.mowingPolicy
          : estimate.fallCleanup!.season.policyDocumentId;
      if (policies.containsKey(id)) continue;
      final policy = await LegalDocumentService.fetchDocument(id);
      if (policy == null || policy.content.trim().isEmpty) {
        throw Exception(
            'The $policyName could not be loaded, so it could not be '
            'attached. Check Owner Settings > Manage Legal Documents.');
      }
      policies[id] = policy;
    }

    final approvals = <String, _ApprovalFields>{
      for (final estimate in estimates)
        if (estimate.clientApproval != null)
          estimate.id: await _approvalFields(estimate, ownerSettings),
    };
    return _render(
        estimates: estimates,
        ownerSettings: ownerSettings,
        client: client,
        logoBytes: logoBytes,
        policies: policies.values.toList(),
        approvals: approvals);
  }

  /// the layout alone, with everything already loaded
  @visibleForTesting
  static Future<Uint8List> render({
    required List<Estimate> estimates,
    required OwnerSettings ownerSettings,
    ClientProfile? client,
    List<LegalDocument> policies = const [],
  }) =>
      _render(
          estimates: estimates,
          ownerSettings: ownerSettings,
          client: client,
          logoBytes: null,
          policies: policies,
          approvals: const {});

  static Future<Uint8List> _render({
    required List<Estimate> estimates,
    required OwnerSettings ownerSettings,
    required ClientProfile? client,
    required Uint8List? logoBytes,
    required List<LegalDocument> policies,
    required Map<String, _ApprovalFields> approvals,
  }) async {
    final pdf = pw.Document();
    if (estimates.length > 1) {
      _addSummary(pdf, estimates, ownerSettings, client, logoBytes);
    }
    for (final estimate in estimates) {
      _addEstimate(pdf, estimate, ownerSettings, client, logoBytes,
          approvals[estimate.id]);
    }
    for (final policy in policies) {
      // another MultiPage always starts on a fresh page; page numbers in
      // the shared footer count across the whole document
      pdf.addPage(
        pw.MultiPage(
          pageTheme: PdfLayoutHelpers.pageTheme(),
          footer: (context) =>
              PdfLayoutHelpers.footer(context, ownerSettings: ownerSettings),
          build: (context) => PdfLayoutHelpers.buildMarkup(policy.content),
        ),
      );
    }
    return pdf.save();
  }

  static String _title(Estimate estimate) => estimate.isCleanup
      ? '${estimate.fallCleanup!.season.title.toUpperCase()} ESTIMATE'
      : estimate.isMowing
          ? 'MOWING ESTIMATE'
          : 'ESTIMATE';

  /// one row of the first page of a PDF covering several properties: what
  /// was picked there and its price (null while it depends on the client's
  /// picks). Mirrors _summary_row() in backend quote_link_service.py.
  static ({String picked, double? total, String suffix}) summaryRow(
      Estimate estimate) {
    final mowing = estimate.mowing;
    if (mowing != null) {
      final frequency = MowingCatalog.find(
          MowingCatalog.frequencies, mowing.selection.frequency ?? '');
      final oneTime =
          estimate.services.fold<double>(0, (acc, s) => acc + s.price);
      return (
        picked: [
          if (frequency != null) '${frequency.name} mowing',
          if (estimate.services.isNotEmpty)
            'one-time work ${PdfLayoutHelpers.currency.format(oneTime)}, with the first mow',
        ].join(', '),
        total: frequency == null ? null : estimate.total,
        suffix: ' / mow',
      );
    }
    final cleanup = estimate.fallCleanup;
    if (cleanup != null) {
      final package = cleanup.selectedLines
          .where((l) => l.option.key == cleanup.selection.package)
          .firstOrNull;
      return (
        picked: package == null ? '' : '${package.option.name} package',
        total: cleanup.hasPackage && !cleanup.hasUponRequestSelected
            ? estimate.total
            : null,
        suffix: '',
      );
    }
    return (picked: '', total: estimate.total, suffix: '');
  }

  static void _addSummary(
      pw.Document pdf,
      List<Estimate> estimates,
      OwnerSettings ownerSettings,
      ClientProfile? client,
      Uint8List? logoBytes) {
    final currency = PdfLayoutHelpers.currency;
    final first = estimates.first;
    final rows = [for (final e in estimates) (e, summaryRow(e))];
    final known = rows.every((r) => r.$2.total != null);
    final total = rows.fold<double>(0, (acc, r) => acc + (r.$2.total ?? 0));
    final percent = first.cashDiscountPercent;
    final samePercent =
        estimates.every((e) => e.cashDiscountPercent == percent);
    final label = first.isMowing ? 'Per mow, all properties' : 'Total';
    pdf.addPage(
      pw.MultiPage(
        pageTheme: PdfLayoutHelpers.pageTheme(
            watermarkText:
                estimates.every((e) => e.isApproved) ? 'APPROVED' : null,
            watermarkColor: const PdfColor(0.1, 0.5, 0.2, 0.25)),
        footer: (context) =>
            PdfLayoutHelpers.footer(context, ownerSettings: ownerSettings),
        build: (context) => <pw.Widget>[
          PdfLayoutHelpers.buildLetterhead(
              ownerSettings: ownerSettings, logoBytes: logoBytes),
          pw.SizedBox(height: 18),
          pw.Text('${_title(first)}S',
              style: pw.TextStyle(
                  fontSize: 22,
                  fontWeight: pw.FontWeight.bold,
                  color: PdfLayoutHelpers.accentColor)),
          pw.SizedBox(height: 12),
          pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Expanded(
                  child: PdfLayoutHelpers.buildBillTo(
                      client: client,
                      fallbackClientId: first.clientId,
                      several: true)),
              pw.Expanded(
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text('${estimates.length} properties'),
                    pw.Text(
                        'Issued: ${DateFormat('MMM d, yyyy').format(first.createdAt)}'),
                  ],
                ),
              ),
            ],
          ),
          pw.SizedBox(height: 18),
          PdfLayoutHelpers.buildItemsTable(
            headers: const ['Property', 'Price'],
            data: [
              for (final (estimate, row) in rows)
                <Object>[
                  [
                    _propertyLabel(estimate, client),
                    [
                      estimate.estimateNumber,
                      if (row.picked.isNotEmpty) row.picked,
                      _capitalizeStatus(estimate.status),
                    ].join(' - '),
                  ].join('\n'),
                  row.total == null
                      ? 'You choose'
                      : PdfLayoutHelpers.amountCell(
                          row.total!, estimate.cashDiscountPercent,
                          text: '${currency.format(row.total)}${row.suffix}'),
                ],
            ],
          ),
          pw.SizedBox(height: 14),
          if (known)
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Container(
                padding:
                    const pw.EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: pw.BoxDecoration(
                  border: pw.Border.all(
                      color: PdfLayoutHelpers.accentColor, width: 1),
                  borderRadius:
                      const pw.BorderRadius.all(pw.Radius.circular(4)),
                ),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    if (samePercent && CashDiscount.isOn(percent))
                      pw.Text(
                          'Regular price: ${currency.format(rows.fold<double>(0, (acc, r) => acc + CashDiscount.regularTotal(r.$2.total!, percent)))}',
                          style: const pw.TextStyle(fontSize: 9.5)),
                    pw.Text('$label: ${currency.format(total)}',
                        style: pw.TextStyle(
                            fontSize: 14, fontWeight: pw.FontWeight.bold)),
                  ],
                ),
              ),
            )
          else
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Text('Your price depends on the options you choose.',
                  style: pw.TextStyle(
                      fontSize: 11, fontStyle: pw.FontStyle.italic)),
            ),
          pw.SizedBox(height: 16),
          pw.Text('The details for each property are on the pages that follow.',
              style: const pw.TextStyle(fontSize: 10)),
        ],
      ),
    );
  }

  static String _propertyLabel(Estimate estimate, ClientProfile? client) {
    final address = (estimate.property?.address ?? client?.address ?? '').trim();
    return address.isEmpty ? estimate.estimateNumber : address;
  }

  static void _addEstimate(
      pw.Document pdf,
      Estimate estimate,
      OwnerSettings ownerSettings,
      ClientProfile? client,
      Uint8List? logoBytes,
      _ApprovalFields? approval) {
    final currency = PdfLayoutHelpers.currency;
    final createdDate = DateFormat('MMM d, yyyy').format(estimate.createdAt);
    final validUntil = DateFormat('MMM d, yyyy').format(
        estimate.createdAt.add(const Duration(days: estimateValidityDays)));

    final watermarkText = estimate.isApproved
        ? 'APPROVED'
        : estimate.isDenied
            ? 'DECLINED'
            : null;
    final watermarkColor = estimate.isApproved
        ? const PdfColor(0.1, 0.5, 0.2, 0.25)
        : const PdfColor(0.7, 0.1, 0.1, 0.28);

    final depositPercent = estimate.depositPercent;
    final depositAmount =
        depositPercent != null ? estimate.total * depositPercent / 100 : null;

    pdf.addPage(
      pw.MultiPage(
        pageTheme: PdfLayoutHelpers.pageTheme(
            watermarkText: watermarkText, watermarkColor: watermarkColor),
        footer: (context) =>
            PdfLayoutHelpers.footer(context, ownerSettings: ownerSettings),
        build: (context) => <pw.Widget>[
          PdfLayoutHelpers.buildLetterhead(
              ownerSettings: ownerSettings, logoBytes: logoBytes),
          pw.SizedBox(height: 18),
          pw.Text(
            _title(estimate),
            style: pw.TextStyle(
                fontSize: 22,
                fontWeight: pw.FontWeight.bold,
                color: PdfLayoutHelpers.accentColor),
          ),
          pw.SizedBox(height: 12),
          pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Expanded(
                  child: PdfLayoutHelpers.buildBillTo(
                      client: client,
                      fallbackClientId: estimate.clientId,
                      property: estimate.property,
                      several: PropertySplit.hasSeveral(estimate.services),
                      template: estimate.isCleanup || estimate.isMowing)),
              pw.Expanded(
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text('Estimate #: ${estimate.estimateNumber}'),
                    pw.Text('Issued: $createdDate'),
                    pw.Text('Valid until: $validUntil'),
                    pw.Text('Status: ${_capitalizeStatus(estimate.status)}'),
                  ],
                ),
              ),
            ],
          ),
          pw.SizedBox(height: 18),
          if (estimate.isMowing)
            ...EstimateMowingPdf.body(estimate)
          else if (estimate.isCleanup)
            ...EstimateFallCleanupPdf.body(estimate)
          else ...[
            ...PdfLayoutHelpers.lineItems(
                estimate.services, estimate.cashDiscountPercent),
            pw.SizedBox(height: 14),
            pw.Align(
              alignment: pw.Alignment.centerRight,
              child: pw.Container(
                padding:
                    const pw.EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: pw.BoxDecoration(
                  border: pw.Border.all(
                      color: PdfLayoutHelpers.accentColor, width: 1),
                  borderRadius:
                      const pw.BorderRadius.all(pw.Radius.circular(4)),
                ),
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    if (estimate.discountAmount > 0) ...[
                      pw.Text('Subtotal: ${currency.format(estimate.subtotal)}',
                          style: const pw.TextStyle(fontSize: 11)),
                      pw.Text(
                          '${estimate.discount!.label}: '
                          '-${currency.format(estimate.discountAmount)}',
                          style: const pw.TextStyle(fontSize: 11)),
                      pw.SizedBox(height: 4),
                    ],
                    if (CashDiscount.isOn(estimate.cashDiscountPercent))
                      PdfLayoutHelpers.cashTotals(
                          estimate.total, estimate.cashDiscountPercent!)
                    else
                      pw.Text(
                        'Total: ${currency.format(estimate.total)}',
                        style: pw.TextStyle(
                            fontSize: 14, fontWeight: pw.FontWeight.bold),
                      ),
                    if (depositAmount != null) ...[
                      pw.SizedBox(height: 4),
                      pw.Text(
                        'Deposit due to begin work (${depositPercent!.toStringAsFixed(0)}%): '
                        '${currency.format(depositAmount)}',
                        style: const pw.TextStyle(fontSize: 11),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
          if (estimate.notes.trim().isNotEmpty) ...[
            pw.SizedBox(height: 16),
            pw.Text('Notes',
                style: pw.TextStyle(
                    fontWeight: pw.FontWeight.bold,
                    color: PdfLayoutHelpers.accentColor)),
            pw.Text(estimate.notes.trim()),
          ],
          if (estimate.terms.trim().isNotEmpty) ...[
            pw.SizedBox(height: 12),
            pw.Text('Terms',
                style: pw.TextStyle(
                    fontWeight: pw.FontWeight.bold,
                    color: PdfLayoutHelpers.accentColor)),
            pw.Text(estimate.terms.trim()),
          ],
          if (approval != null) ...[
            pw.SizedBox(height: 18),
            _approvalBlock(approval),
          ],
        ],
      ),
    );

  }

  /// the Client Approval section of an estimate the client approved through
  /// their online quote link. The owner reads the full record (signature, IP)
  /// from estimate_approvals; anyone else gets the summary on the estimate.
  /// Mirrors approval_pdf_fields() in backend quote_link_service.py, so the
  /// copy the client was sent and this download match.
  static Future<_ApprovalFields> _approvalFields(
      Estimate estimate, OwnerSettings ownerSettings) async {
    final summary = estimate.clientApproval!;
    Map<String, dynamic>? record;
    String? sentVia;
    try {
      final firestore = FirebaseFirestore.instance;
      record = (await firestore
              .collection('estimate_approvals')
              .doc(estimate.id)
              .get())
          .data();
      sentVia = (await firestore
              .collection('estimate_links')
              .doc(estimate.id)
              .get())
          .data()?['sentVia'] as String?;
    } catch (_) {
      record = null; // not the owner: the summary is enough
    }

    final at = summary.at;
    final method = (record?['signMethod'] as String?) ?? summary.signMethod;
    final business = ownerSettings.companyName.trim().isEmpty
        ? 'the business'
        : ownerSettings.companyName.trim();
    final ip = (record?['ip'] as String? ?? '').trim();
    final policy = (record?['policyTitle'] as String? ?? '').trim();
    final agreed = summary.agreedToPolicy;
    var recordText = "Approved electronically on $business's online quote page"
        '${sentVia == 'text' || sentVia == 'email' ? ', from a link sent by $sentVia' : ''}.';
    if (ip.isNotEmpty) recordText += ' IP address $ip.';
    recordText += ' This section is the record of that approval.';

    Uint8List? signature;
    final png = (record?['signaturePng'] as String? ?? '').trim();
    if (png.isNotEmpty) {
      try {
        signature = base64Decode(png.split(',').last);
      } catch (_) {}
    }
    return _ApprovalFields(
      name: ((record?['signerName'] ?? record?['typedName']) as String?)
                  ?.trim()
                  .isNotEmpty ==
              true
          ? ((record?['signerName'] ?? record?['typedName']) as String).trim()
          : summary.name,
      date: DateFormat('MMMM d, yyyy').format(at),
      time: '${DateFormat('h:mm a').format(at)} ${_zone(at)}',
      method: method == 'drawn' ? 'Drew their signature' : 'Typed their name',
      agreedTo: agreed
          ? '${policy.isEmpty ? 'the policy' : policy} (attached)'
          : '',
      recordText: recordText,
      signature: signature,
    );
  }

  /// the business is on Eastern time; the browser's own zone name is long
  /// ("Eastern Standard Time") on web
  static String _zone(DateTime at) => switch (at.timeZoneOffset.inHours) {
        -5 => 'EST',
        -4 => 'EDT',
        _ => at.timeZoneName,
      };

  static pw.Widget _approvalBlock(_ApprovalFields approval) {
    const grey = PdfColors.grey700;
    final rows = <List<String>>[
      ['Signed by', approval.name],
      ['Date', approval.date],
      ['Time', approval.time],
      ['Method', approval.method],
      if (approval.agreedTo.isNotEmpty) ['Agreed to', approval.agreedTo],
    ];
    return pw.Container(
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Text('Client Approval',
              style: pw.TextStyle(
                  fontWeight: pw.FontWeight.bold,
                  color: PdfLayoutHelpers.accentColor)),
          pw.SizedBox(height: 6),
          pw.Container(
            padding: const pw.EdgeInsets.all(12),
            decoration: pw.BoxDecoration(
              border: pw.Border.all(color: PdfColors.grey300, width: 0.8),
              borderRadius: const pw.BorderRadius.all(pw.Radius.circular(4)),
            ),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.SizedBox(
                      width: 220,
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          pw.Container(
                            height: 62,
                            alignment: pw.Alignment.bottomLeft,
                            child: approval.signature != null
                                ? pw.Image(pw.MemoryImage(approval.signature!),
                                    fit: pw.BoxFit.contain)
                                : pw.Text(approval.name,
                                    style: pw.TextStyle(
                                        fontSize: 22,
                                        fontStyle: pw.FontStyle.italic)),
                          ),
                          pw.SizedBox(height: 2),
                          pw.Container(height: 0.7, color: PdfColors.black),
                          pw.SizedBox(height: 3),
                          pw.Text('Client signature',
                              style:
                                  const pw.TextStyle(fontSize: 8, color: grey)),
                        ],
                      ),
                    ),
                    pw.SizedBox(width: 20),
                    pw.Expanded(
                      child: pw.Column(
                        crossAxisAlignment: pw.CrossAxisAlignment.start,
                        children: [
                          for (final row in rows)
                            pw.Padding(
                              padding: const pw.EdgeInsets.only(bottom: 2),
                              child: pw.Row(
                                crossAxisAlignment:
                                    pw.CrossAxisAlignment.start,
                                children: [
                                  pw.SizedBox(
                                    width: 62,
                                    child: pw.Text(row[0],
                                        style: pw.TextStyle(
                                            fontSize: 10,
                                            fontWeight: pw.FontWeight.bold,
                                            color: grey)),
                                  ),
                                  pw.Expanded(
                                      child: pw.Text(row[1],
                                          style:
                                              const pw.TextStyle(fontSize: 10))),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                pw.SizedBox(height: 8),
                pw.Text(approval.recordText,
                    style: const pw.TextStyle(fontSize: 8, color: grey)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// capitalize first letter of status string
  static String _capitalizeStatus(String status) {
    final s = status.trim().replaceAll('_', ' ');
    if (s.isEmpty) return 'Pending';
    return '${s[0].toUpperCase()}${s.substring(1)}';
  }
}

class _ApprovalFields {
  const _ApprovalFields({
    required this.name,
    required this.date,
    required this.time,
    required this.method,
    required this.agreedTo,
    required this.recordText,
    this.signature,
  });

  final String name;
  final String date;
  final String time;
  final String method;
  final String agreedTo;
  final String recordText;
  final Uint8List? signature;
}
