/// made with the help of chatgpt 4.0, prompt: how to build a Flutter invoices page for a business app that shows invoices from Firestore in real time
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../shared/widgets/cash_discount_rows.dart';
import 'payment_method_dialog.dart';
import '../../../core/router/app_router.dart';
import '../../../core/services/client_profile_service.dart';
import '../../../core/services/estimate_service.dart';
import '../../../core/services/invoice_payment_service.dart';
import '../../../core/services/invoice_pdf_service.dart';
import '../../../core/services/invoice_service.dart';
import '../../../core/services/owner_settings_service.dart';
import '../../../core/state/client_session.dart';
import '../../../models/client_profile.dart';
import '../../estimates/estimates_page.dart' show showDirectInvoiceDialog;
import '../../../models/cash_discount.dart';
import '../../../models/invoice.dart';
import '../../../shared/utils/list_highlight_controller.dart';
import '../../../shared/utils/stream_cache.dart';
import '../../../shared/widgets/app_scaffold.dart';
import '../../../shared/widgets/list_search_field.dart';
import '../../../shared/widgets/sort_control.dart';

/// page for viewing and managing invoices with pdf download and payment tracking
class InvoicesPage extends StatefulWidget {
  const InvoicesPage(
      {required this.role, this.authToken, this.highlightId, super.key});

  final String role;
  final String? authToken;
  final String? highlightId;

  @override
  State<InvoicesPage> createState() => _InvoicesPageState();
}

class _InvoicesPageState extends State<InvoicesPage> {
  final _streams = StreamCache();
  String? _downloadingInvoiceId;
  String? _markingPaidInvoiceId;
  String? _payLinkInvoiceId;
  String? _archivingInvoiceId;
  String? _deletingInvoiceId;
  ListSortMode _sortMode = ListSortMode.newestFirst;
  final _searchController = TextEditingController();
  String _query = '';
  bool _canPayOnline = false;

  @override
  void initState() {
    super.initState();
    _checkPayOnline();
  }

  /// a client's Pay now also needs automatic sending to be on, like the
  /// PDF's button. The owner can always send or copy a pay link.
  Future<void> _checkPayOnline() async {
    final enabled = await InvoicePaymentService.isEnabled() &&
        (widget.role == 'owner' ||
            await OwnerSettingsService.autoSendInvoicesNow());
    if (mounted && enabled) setState(() => _canPayOnline = true);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }
  late ListHighlightController _highlight =
      ListHighlightController(widget.highlightId);

  void _viewEstimate(Invoice invoice) {
    final estimateId = invoice.sourceEstimateId;
    if (estimateId == null || estimateId.isEmpty) return;
    Navigator.pushNamed(
      context,
      AppRouter.estimates,
      arguments: {
        'role': widget.role,
        'authToken': widget.authToken,
        'highlightId': estimateId
      },
    );
  }

  Future<void> _newInvoice() async {
    final invoiceId = await showDirectInvoiceDialog(context);
    if (invoiceId == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Invoice created.')));
    setState(() => _highlight = ListHighlightController(invoiceId));
  }

  void _openEstimateDrafts() {
    Navigator.pushNamed(context, AppRouter.estimates,
        arguments: {'role': widget.role, 'authToken': widget.authToken});
  }

  Future<void> _markAsPaid(Invoice invoice) async {
    final method = await showPaymentMethodDialog(context, invoice);
    if (method == null || !mounted) return;
    setState(() => _markingPaidInvoiceId = invoice.id);
    try {
      await InvoiceService.updateStatus(
          invoiceId: invoice.id,
          status: InvoiceStatus.paid,
          paymentMethod: method);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Invoice marked as paid.')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to mark as paid: $error')),
      );
    } finally {
      if (mounted) setState(() => _markingPaidInvoiceId = null);
    }
  }

  /// run something that needs the pay link, with a spinner on that invoice
  Future<void> _withPayLink(
      Invoice invoice, Future<String?> Function() action) async {
    setState(() => _payLinkInvoiceId = invoice.id);
    String? message;
    try {
      message = await action();
    } catch (error) {
      message = error.toString().replaceFirst('Exception: ', '');
    }
    if (!mounted) return;
    setState(() => _payLinkInvoiceId = null);
    if (message != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  static const _noOnlinePayment =
      "This invoice can't be paid online right now.";

  Future<void> _copyPayLink(Invoice invoice) => _withPayLink(invoice, () async {
        final url = await InvoicePaymentService.payLink(invoice.id);
        if (url == null) return _noOnlinePayment;
        await Clipboard.setData(ClipboardData(text: url));
        return 'Pay link copied.';
      });

  Future<void> _sendInvoice(Invoice invoice) => _withPayLink(invoice, () async {
        final result =
            await InvoicePaymentService.send(invoice.id, automatic: false);
        if (!result.configured) return 'Online payment isn\'t set up yet.';
        return result.sent
            ? 'Invoice sent by ${result.channel}.'
            : 'Not sent. ${result.reason}';
      });

  Future<void> _payNow(Invoice invoice) => _withPayLink(invoice, () async {
        final url = await InvoicePaymentService.payLink(invoice.id);
        if (url == null) return _noOnlinePayment;
        // same tab: a new one opened after waiting on the server gets
        // blocked as a popup on phones
        await launchUrl(Uri.parse(url), webOnlyWindowName: '_self');
        return null;
      });

  Future<void> _archiveInvoice(Invoice invoice) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Archive Invoice'),
        content: Text(
          'Archive ${invoice.invoiceNumber}? It will be moved to your archived section.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Archive')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _archivingInvoiceId = invoice.id);
    try {
      await InvoiceService.archiveInvoice(invoice.id);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to archive invoice: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _archivingInvoiceId = null);
    }
  }

  Future<void> _deleteInvoicePermanently(Invoice invoice) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete Invoice Permanently'),
        content: Text(
            "Permanently delete ${invoice.invoiceNumber}? This can't be undone."),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _deletingInvoiceId = invoice.id);
    try {
      await InvoiceService.deleteInvoicePermanently(invoice.id);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(error.toString().replaceFirst('Exception: ', ''))),
        );
      }
    } finally {
      if (mounted) setState(() => _deletingInvoiceId = null);
    }
  }

  Future<void> _downloadInvoicePdf(Invoice invoice) async {
    setState(() => _downloadingInvoiceId = invoice.id);
    try {
      final savedPath = await InvoicePdfService.generateAndDownloadInvoicePdf(
          invoice: invoice);
      if (!mounted) {
        return;
      }
      final message = savedPath == null
          ? 'Invoice PDF downloaded.'
          : 'Invoice PDF saved: $savedPath';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to download invoice PDF: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _downloadingInvoiceId = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = ClientSession.profile.value;
    final clientId = profile?.signupId;

    return AppScaffold(
      title: 'Invoices',
      role: widget.role,
      authToken: widget.authToken,
      selectedRoute: '/invoices',
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
        children: [
          if (widget.role == 'owner') ...[
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _newInvoice,
                icon: const Icon(Icons.add),
                label: const Text('New Invoice'),
              ),
            ),
            // invoices Claude drafted live as estimate drafts until approved
            StreamBuilder(
              stream: _streams.get('invoiceDrafts', widget.role,
                  () => EstimateService.watchEstimates(role: 'owner', includeDrafts: true)),
              builder: (context, snapshot) {
                final count = (snapshot.data ?? const [])
                    .where((e) => e.isDraft && e.isDirectInvoice && !e.isArchived)
                    .length;
                if (count == 0) return const SizedBox.shrink();
                return Card(
                  margin: const EdgeInsets.only(top: 12),
                  child: ListTile(
                    leading: const Icon(Icons.smart_toy_outlined),
                    title: Text(count == 1
                        ? '1 invoice drafted by Claude is waiting for you'
                        : '$count invoices drafted by Claude are waiting for you'),
                    subtitle: const Text('Review them under Estimates → Drafts to review.'),
                    trailing: TextButton(
                        onPressed: _openEstimateDrafts, child: const Text('Review')),
                  ),
                );
              },
            ),
            const SizedBox(height: 12),
          ],
          if (widget.role == 'client' &&
              (clientId == null || clientId.trim().isEmpty))
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                    'Client ID not found. Please log in from the client email flow first.'),
              ),
            )
          else
            StreamBuilder<List<ClientProfile>>(
              // owner needs the full directory for "sort by client" names;
              // a client session only ever needs to resolve its own name,
              // and doesn't have access to read the rest once Firestore
              // rules are scoped by role.
              stream: _streams.get(
                  'clients',
                  (widget.role, profile?.signupId),
                  () => widget.role == 'owner'
                      ? ClientProfileService.watchAllProfiles()
                      : Stream.value(profile != null
                          ? [profile]
                          : const <ClientProfile>[])),
              builder: (context, clientsSnapshot) {
                final clients = clientsSnapshot.data ?? const <ClientProfile>[];

                return StreamBuilder<List<Invoice>>(
                  stream: _streams.get(
                      'invoices',
                      (widget.role, clientId),
                      () => InvoiceService.watchInvoices(
                          role: widget.role, clientId: clientId)),
                  builder: (context, snapshot) {
                    if (snapshot.connectionState == ConnectionState.waiting) {
                      return const Center(child: CircularProgressIndicator());
                    }

                    if (snapshot.hasError) {
                      return Card(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(
                              'Failed to load invoices: ${snapshot.error}'),
                        ),
                      );
                    }

                    final invoices = snapshot.data ?? const <Invoice>[];
                    if (invoices.isEmpty) {
                      return Card(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Text(widget.role == 'owner'
                              ? 'No invoices yet. Convert an approved estimate from the Estimates page, or use New Invoice.'
                              : 'No invoices available for your client ID yet.'),
                        ),
                      );
                    }

                    void applySort(List<Invoice> list) {
                      switch (_sortMode) {
                        case ListSortMode.newestFirst:
                          list.sort(
                              (a, b) => b.createdAt.compareTo(a.createdAt));
                          break;
                        case ListSortMode.oldestFirst:
                          list.sort(
                              (a, b) => a.createdAt.compareTo(b.createdAt));
                          break;
                        case ListSortMode.client:
                          list.sort((a, b) =>
                              ClientProfileService.displayNameFor(
                                      clients, a.clientId)
                                  .toLowerCase()
                                  .compareTo(
                                      ClientProfileService.displayNameFor(
                                              clients, b.clientId)
                                          .toLowerCase()));
                          break;
                      }
                    }

                    bool matches(Invoice i) => matchesListSearch(_query, [
                          i.invoiceNumber,
                          i.status,
                          i.notes,
                          ...clientSearchFields(
                              ClientProfileService.findIn(clients, i.clientId),
                              i.clientId),
                          for (final s in i.services) ...[s.name, s.description],
                        ]);

                    final active = invoices
                        .where((i) => !i.isArchived && matches(i))
                        .toList();
                    final archived = invoices
                        .where((i) => i.isArchived && matches(i))
                        .toList();
                    applySort(active);
                    applySort(archived);

                    _highlight.maybeScrollTo(
                      [...active, ...archived].map((i) => i.id).toList(),
                      () {
                        if (mounted) setState(() {});
                      },
                    );

                    Widget invoiceCard(Invoice invoice) => KeyedSubtree(
                          key: _highlight.keyFor(invoice.id),
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: _InvoiceCard(
                              invoice: invoice,
                              client: ClientProfileService.findIn(
                                  clients, invoice.clientId),
                              role: widget.role,
                              isDownloadingPdf:
                                  _downloadingInvoiceId == invoice.id,
                              isMarkingPaid:
                                  _markingPaidInvoiceId == invoice.id,
                              isArchiving: _archivingInvoiceId == invoice.id,
                              isDeleting: _deletingInvoiceId == invoice.id,
                              isHighlighted:
                                  _highlight.isHighlighted(invoice.id),
                              onDownloadPdf: () => _downloadInvoicePdf(invoice),
                              onMarkPaid: () => _markAsPaid(invoice),
                              canPayOnline: _canPayOnline,
                              isPayLinkBusy: _payLinkInvoiceId == invoice.id,
                              onCopyPayLink: () => _copyPayLink(invoice),
                              onSend: () => _sendInvoice(invoice),
                              onPayNow: () => _payNow(invoice),
                              onArchive: widget.role == 'owner'
                                  ? () => _archiveInvoice(invoice)
                                  : null,
                              onDeletePermanently: widget.role == 'owner'
                                  ? () => _deleteInvoicePermanently(invoice)
                                  : null,
                              onViewEstimate:
                                  (invoice.sourceEstimateId == null ||
                                          invoice.sourceEstimateId!.isEmpty)
                                      ? null
                                      : () => _viewEstimate(invoice),
                            ),
                          ),
                        );

                    return Column(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: ListSearchField(
                                controller: _searchController,
                                onChanged: (value) =>
                                    setState(() => _query = value),
                              ),
                            ),
                            const SizedBox(width: 12),
                            SortControl(
                              value: _sortMode,
                              onChanged: (mode) =>
                                  setState(() => _sortMode = mode),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (active.isEmpty && archived.isEmpty)
                          const Padding(
                            padding: EdgeInsets.all(16),
                            child: Text('No invoices match your search.'),
                          ),
                        for (final invoice in active) invoiceCard(invoice),
                        if (widget.role == 'owner' && archived.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          ExpansionTile(
                            title: Text(
                              'Archived (${archived.length})',
                              style: Theme.of(context)
                                  .textTheme
                                  .titleSmall
                                  ?.copyWith(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .outline),
                            ),
                            tilePadding:
                                const EdgeInsets.symmetric(horizontal: 4),
                            childrenPadding: EdgeInsets.zero,
                            children: [
                              for (final invoice in archived)
                                invoiceCard(invoice),
                            ],
                          ),
                        ],
                      ],
                    );
                  },
                );
              },
            ),
        ],
      ),
    );
  }
}

class _InvoiceCard extends StatelessWidget {
  const _InvoiceCard({
    required this.invoice,
    required this.client,
    required this.role,
    required this.isDownloadingPdf,
    required this.isMarkingPaid,
    required this.isArchiving,
    required this.isDeleting,
    required this.onDownloadPdf,
    required this.onMarkPaid,
    required this.canPayOnline,
    required this.isPayLinkBusy,
    required this.onCopyPayLink,
    required this.onSend,
    required this.onPayNow,
    this.isHighlighted = false,
    this.onViewEstimate,
    this.onArchive,
    this.onDeletePermanently,
  });

  final Invoice invoice;
  final ClientProfile? client;
  final String role;
  final bool isDownloadingPdf;
  final bool isMarkingPaid;
  final bool isArchiving;
  final bool isDeleting;
  final bool isHighlighted;
  final VoidCallback onDownloadPdf;
  final VoidCallback onMarkPaid;
  final bool canPayOnline;
  final bool isPayLinkBusy;
  final VoidCallback onCopyPayLink;
  final VoidCallback onSend;
  final VoidCallback onPayNow;
  final VoidCallback? onViewEstimate;
  final VoidCallback? onArchive;
  final VoidCallback? onDeletePermanently;

  /// where the online payment stands, or null when there's nothing to say
  String? _paymentNote() {
    final online = invoice.onlinePayment;
    if (invoice.isPaymentProcessing) {
      return 'Payment processing. Bank payments can take up to 4 business days.';
    }
    if (invoice.isAutopayScheduled) {
      final on = invoice.autopayChargeOn;
      return 'Autopay: ${invoice.autopayLabel ?? 'saved payment method'}'
          '${on == null ? '' : ' on ${DateFormat('MMM d').format(on)}'}';
    }
    if (invoice.status == InvoiceStatus.paid) {
      final method = CashDiscount.methodLabels[invoice.paymentMethod];
      final paid = invoice.amountPaid;
      return [
        if (method != null && paid != null)
          '\$${paid.toStringAsFixed(2)} by ${method.toLowerCase()}'
              '${online?.status == 'paid' ? ', online' : ''}',
        if ((online?.refunded ?? 0) > 0)
          '\$${online!.refunded.toStringAsFixed(2)} refunded',
        if (online?.disputed ?? false) 'disputed',
      ].join(' · ').emptyToNull;
    }
    if (online?.status == 'failed' && InvoiceStatus.isSent(invoice.status)) {
      return 'Online payment failed: ${online!.reason}';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final canPay = canPayOnline &&
        InvoiceStatus.isSent(invoice.status) &&
        !invoice.isArchived &&
        !invoice.isPaymentProcessing &&
        invoice.total > 0;
    final paymentNote = _paymentNote();
    final normalizedStatus = invoice.status.trim().toLowerCase();
    final isPaid = normalizedStatus == InvoiceStatus.paid;
    final statusKey = InvoiceStatus.displayLabel(invoice.status);
    final statusColor = isPaid
        ? Colors.green
        : InvoiceStatus.isSent(statusKey)
            ? Colors.blue
            : statusKey == InvoiceStatus.denied
                ? Colors.red
                : Colors.orange;
    final statusText = isPaid
        ? 'Paid'
        : switch (statusKey) {
            InvoiceStatus.sent => role == 'client' ? 'Received' : 'Sent',
            InvoiceStatus.denied => 'Denied',
            InvoiceStatus.pending => 'Pending',
            _ => statusKey.isEmpty
                ? 'Pending'
                : '${statusKey[0].toUpperCase()}${statusKey.substring(1)}',
          };

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: isHighlighted
            ? Border.all(color: Theme.of(context).colorScheme.primary, width: 2)
            : null,
      ),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          invoice.invoiceNumber,
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        // owner only (onArchive is owner-only): made with
                        // New Invoice rather than from a client-approved estimate
                        if (invoice.isDirect && onArchive != null)
                          const Chip(
                            label: Text('Direct invoice'),
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: statusColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      statusText,
                      style: TextStyle(
                          color: statusColor, fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (!invoice.isArchived && onArchive != null) ...[
                    const SizedBox(width: 4),
                    isArchiving
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : IconButton(
                            onPressed: onArchive,
                            icon: const Icon(Icons.archive_outlined),
                            tooltip: 'Archive invoice',
                            color: Theme.of(context).colorScheme.outline,
                            iconSize: 20,
                          ),
                  ] else if (invoice.isArchived &&
                      onDeletePermanently != null) ...[
                    const SizedBox(width: 4),
                    isDeleting
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : IconButton(
                            onPressed: onDeletePermanently,
                            icon: const Icon(Icons.delete_forever_outlined),
                            tooltip: 'Delete permanently',
                            color: Theme.of(context).colorScheme.error,
                            iconSize: 20,
                          ),
                  ],
                ],
              ),
              const SizedBox(height: 4),
              ClientInfoLine(client: client, clientId: invoice.clientId),
              const SizedBox(height: 10),
              Text('Services', style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: 6),
              for (final item in invoice.services)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(child: Text(item.name)),
                          Text(item.priceLabel),
                        ],
                      ),
                      if (item.description.isNotEmpty)
                        Text(item.description,
                            style: Theme.of(context).textTheme.bodySmall),
                      if (item.isPerUnit)
                        Text(
                          '${item.quantity} ${item.unit?.isEmpty ?? true ? 'unit(s)' : item.unit} × \$${item.unitPrice!.toStringAsFixed(2)}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
              if (invoice.notes.isNotEmpty) ...[
                Text('Notes', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(invoice.notes),
                const SizedBox(height: 10),
              ],
              if (invoice.terms.isNotEmpty) ...[
                Text('Terms', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(invoice.terms),
                const SizedBox(height: 10),
              ],
              const Divider(height: 16),
              CashDiscountRows(
                  cashTotal: invoice.total,
                  percent: invoice.cashDiscountPercent),
              Row(
                children: [
                  const Expanded(
                      child: Text('Total',
                          style: TextStyle(fontWeight: FontWeight.w700))),
                  Text('\$${invoice.total.toStringAsFixed(2)}',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ],
              ),
              if (paymentNote != null) ...[
                const SizedBox(height: 6),
                Text(paymentNote,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: invoice.onlinePayment?.status == 'failed'
                            ? Theme.of(context).colorScheme.error
                            : null)),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  if (canPay && role == 'client')
                    FilledButton.icon(
                      onPressed: isPayLinkBusy ? null : onPayNow,
                      icon: const Icon(Icons.lock_outline),
                      label: const Text('Pay now'),
                    ),
                  if (canPay && role == 'owner') ...[
                    OutlinedButton.icon(
                      onPressed: isPayLinkBusy ? null : onSend,
                      icon: const Icon(Icons.send_outlined),
                      label: const Text('Send to client'),
                    ),
                    OutlinedButton.icon(
                      onPressed: isPayLinkBusy ? null : onCopyPayLink,
                      icon: const Icon(Icons.link),
                      label: const Text('Copy pay link'),
                    ),
                  ],
                  OutlinedButton.icon(
                    onPressed: isDownloadingPdf ? null : onDownloadPdf,
                    icon: isDownloadingPdf
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.download_outlined),
                    label: const Text('Download PDF'),
                  ),
                  if (onViewEstimate != null)
                    OutlinedButton.icon(
                      onPressed: onViewEstimate,
                      icon: const Icon(Icons.request_quote_outlined),
                      label: const Text('View Source Estimate'),
                    ),
                  if (role == 'owner' &&
                      !isPaid &&
                      InvoiceStatus.isSent(invoice.status))
                    OutlinedButton.icon(
                      onPressed: isMarkingPaid ? null : onMarkPaid,
                      icon: isMarkingPaid
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.payments_outlined),
                      label: const Text('Mark as Paid'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

extension on String {
  String? get emptyToNull => isEmpty ? null : this;
}
