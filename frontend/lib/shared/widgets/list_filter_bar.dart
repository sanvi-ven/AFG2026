import 'package:flutter/material.dart';

import '../../models/estimate.dart';
import '../../models/invoice.dart';
import '../../models/scheduled_work.dart';
import 'list_search_field.dart';
import 'sort_control.dart';

/// one choice in a list's status filter. An item can be in several ("Unpaid"
/// and "Overdue").
class ListStatus<T> {
  const ListStatus(this.label, this.test);

  final String label;
  final bool Function(T item) test;

  /// whether [item] passes the picked filter ([label] null = all)
  static bool passes<T>(List<ListStatus<T>> all, String? label, T item) =>
      label == null || all.any((s) => s.label == label && s.test(item));

  /// the words for everything [item] is, for the search box
  static List<String> wordsFor<T>(List<ListStatus<T>> all, T item) => [
        for (final s in all)
          if (s.test(item)) ...s.label.toLowerCase().split(' '),
      ];
}

bool _unpaid(Invoice i) =>
    i.status != InvoiceStatus.paid && i.status != InvoiceStatus.denied;

final List<ListStatus<Invoice>> invoiceStatuses = [
  const ListStatus('Unpaid', _unpaid),
  // due 7 days after it was made, whether or not a reminder went out since
  ListStatus(
      'Overdue',
      (i) =>
          _unpaid(i) &&
          !i.isSettling &&
          DateTime.now().difference(i.createdAt) >= const Duration(days: 7)),
  ListStatus('Processing', (i) => i.isPaymentProcessing),
  ListStatus('Paid', (i) => i.status == InvoiceStatus.paid),
];

final List<ListStatus<Estimate>> estimateStatuses = [
  ListStatus('Pending', (e) => e.isPending),
  ListStatus('Changes requested', (e) => e.isChangesRequested),
  ListStatus('Approved', (e) => e.isApproved),
  ListStatus('To schedule',
      (e) => e.isApproved && !e.isScheduled && !e.convertedToInvoice),
  ListStatus('Scheduled', (e) => e.isScheduled),
  ListStatus('Invoiced', (e) => e.convertedToInvoice),
  ListStatus('Denied', (e) => e.isDenied),
];

/// only the owner can see drafts
final List<ListStatus<Estimate>> ownerEstimateStatuses = [
  ListStatus('Draft', (e) => e.isDraft),
  ...estimateStatuses,
];

final List<ListStatus<ScheduledWork>> workStatuses = [
  ListStatus('Scheduled', (w) => w.status == ScheduledWorkStatus.scheduled),
  ListStatus('Completed', (w) => w.status == ScheduledWorkStatus.completed),
  ListStatus('Invoiced', (w) => w.status == ScheduledWorkStatus.invoiced),
];

/// search box, status filter and sort above a list; the two dropdowns go on
/// their own row on a phone
class ListFilterBar<T> extends StatelessWidget {
  const ListFilterBar({
    required this.controller,
    required this.onSearch,
    required this.statuses,
    required this.status,
    required this.onStatus,
    required this.items,
    required this.sort,
    required this.onSort,
    super.key,
  });

  final TextEditingController controller;
  final ValueChanged<String> onSearch;
  final List<ListStatus<T>> statuses;

  /// the picked status's label; null = all
  final String? status;
  final ValueChanged<String?> onStatus;

  /// what the counts are of (everything that isn't archived)
  final Iterable<T> items;
  final ListSortMode sort;
  final ValueChanged<ListSortMode> onSort;

  @override
  Widget build(BuildContext context) {
    final search = ListSearchField(controller: controller, onChanged: onSearch);
    final filter = DropdownButton<String?>(
      value: status,
      underline: const SizedBox.shrink(),
      items: [
        const DropdownMenuItem(value: null, child: Text('All statuses')),
        for (final s in statuses)
          DropdownMenuItem(
              value: s.label,
              child: Text('${s.label} (${items.where(s.test).length})')),
      ],
      onChanged: onStatus,
    );
    final sorter = SortControl(value: sort, onChanged: onSort);
    return LayoutBuilder(
      builder: (context, size) => size.maxWidth < 640
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                search,
                const SizedBox(height: 4),
                Wrap(spacing: 16, children: [filter, sorter]),
              ],
            )
          : Row(
              children: [
                Expanded(child: search),
                const SizedBox(width: 12),
                filter,
                const SizedBox(width: 12),
                sorter,
              ],
            ),
    );
  }
}
