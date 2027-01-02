import 'package:anchor/models/invoice.dart';
import 'package:anchor/shared/widgets/list_filter_bar.dart';
import 'package:anchor/shared/widgets/list_search_field.dart';
import 'package:anchor/shared/widgets/sort_control.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Invoice _invoice(String status, {int daysOld = 0}) => Invoice.fromMap({
      'id': '$status$daysOld',
      'invoiceNumber': 'INV-0042',
      'clientId': 'c1',
      'services': [],
      'total': 100,
      'status': status,
      'createdAt': Timestamp.fromDate(
          DateTime.now().subtract(Duration(days: daysOld, hours: 1))),
      'updatedAt': Timestamp.now(),
    });

void main() {
  bool finds(String query, Invoice i) =>
      matchesListSearch(query, [i.invoiceNumber, i.status],
          statusWords: ListStatus.wordsFor(invoiceStatuses, i));

  test('typing a status finds it, and paid is not unpaid', () {
    expect(finds('paid', _invoice('paid')), isTrue);
    expect(finds('paid', _invoice('sent')), isFalse);
    expect(finds('unpaid 0042', _invoice('sent')), isTrue);
    expect(finds('unpaid', _invoice('paid')), isFalse);
    expect(finds('overdue', _invoice('sent', daysOld: 8)), isTrue);
    expect(finds('overdue', _invoice('sent')), isFalse);
  });

  for (final width in [360.0, 1000.0]) {
    testWidgets('the filter fits and picks a status at $width', (tester) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String? picked;
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: ListFilterBar<Invoice>(
        controller: TextEditingController(),
        onSearch: (_) {},
        statuses: invoiceStatuses,
        status: null,
        onStatus: (v) => picked = v,
        items: [_invoice('paid'), _invoice('sent'), _invoice('sent')],
        sort: ListSortMode.newestFirst,
        onSort: (_) {},
      ))));
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('All statuses'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Unpaid (2)').last);
      await tester.pumpAndSettle();
      expect(picked, 'Unpaid');
    });
  }
}
