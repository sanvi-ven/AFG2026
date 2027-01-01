import 'package:anchor/core/services/linked_delete_service.dart';
import 'package:anchor/models/estimate.dart';
import 'package:anchor/models/invoice.dart';
import 'package:anchor/models/scheduled_work.dart';
import 'package:anchor/shared/widgets/linked_delete_dialog.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

final _now = DateTime(2027, 3, 3, 9);

Estimate _estimate() => Estimate.fromMap({
      'id': 'e1',
      'estimateNumber': 'EST-0042',
      'clientId': 'c1',
      'services': [],
      'status': 'approved',
      'createdAt': _now,
      'updatedAt': _now,
    });
Invoice _invoice(
        {String number = 'INV-0042',
        String status = 'sent',
        Map<String, dynamic>? online}) =>
    Invoice.fromMap({
      'id': number,
      'invoiceNumber': number,
      'clientId': 'c1',
      'services': [],
      'total': 100,
      'status': status,
      'sourceEstimateId': 'e1',
      'onlinePayment': online,
      'createdAt': _now,
      'updatedAt': _now,
    });
ScheduledWork _job(int i, {String estimateId = 'e1', String? invoiceId}) =>
    ScheduledWork.fromMap({
      'id': 'j$i',
      'estimateId': estimateId,
      'estimateNumber': 'EST-0042',
      'clientId': 'c1',
      'services': [],
      'total': 100,
      'scheduledDate': Timestamp.fromDate(_now.add(Duration(days: i))),
      'status': 'invoiced',
      'invoiceId': invoiceId,
      'createdAt': _now,
      'updatedAt': _now,
    });

void main() {
  test('deleting either one lists the other, and the job', () {
    LinkedDelete plan(String title) => LinkedDelete(
        title: title,
        estimate: _estimate(),
        invoices: [_invoice()],
        jobs: [_job(0, invoiceId: 'INV-0042')],
        formJobIds: const {'j0'});
    expect(plan('INV-0042').alsoDeleted, [
      'Estimate EST-0042',
      'The job on Mar 3, 2027 and its completion form'
    ]);
    expect(plan('EST-0042').alsoDeleted.first, 'Invoice INV-0042');
    expect(plan('EST-0042').blocker, isNull);
  });

  test('a mowing invoice keeps its contract; many jobs are summed up', () {
    final plan = LinkedDelete(
        title: 'INV-0042-1',
        keptEstimateNumber: 'EST-0042',
        invoices: [_invoice(number: 'INV-0042-1', status: 'paid')],
        jobs: [for (var i = 0; i < 4; i++) _job(i, invoiceId: 'INV-0042-1')]);
    expect(plan.blocker, isNull);
    expect(plan.alsoDeleted, ['4 jobs, Mar 3, 2027 to Mar 6, 2027']);
    expect(plan.warnings.first, contains("doesn't refund"));
    expect(plan.warnings.last, contains('EST-0042 stays'));
  });

  test('refuses mid-payment, or when an invoice covers another estimate', () {
    expect(
        LinkedDelete(title: 'x', invoices: [
          _invoice(online: {'status': 'processing', 'amount': 100})
        ]).blocker,
        contains('still processing'));
    for (final job in [
      _job(0, estimateId: 'e2', invoiceId: 'INV-0042'),
      _job(0, invoiceId: 'other')
    ]) {
      expect(
          LinkedDelete(
              title: 'x',
              estimate: _estimate(),
              invoices: [_invoice()],
              jobs: [job]).blocker,
          contains('another estimate'));
    }
  });

  testWidgets('the dialog lists it all and only deletes on yes',
      (tester) async {
    bool? answer;
    await tester.pumpWidget(MaterialApp(
        home: Builder(
            builder: (context) => TextButton(
                onPressed: () async => answer = await confirmLinkedDelete(
                    context,
                    LinkedDelete(
                        title: 'INV-0042',
                        estimate: _estimate(),
                        invoices: [_invoice()])),
                child: const Text('go')))));
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    expect(find.text('• Estimate EST-0042'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(answer, isFalse);
    await tester.tap(find.text('go'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete all'));
    await tester.pumpAndSettle();
    expect(answer, isTrue);
  });
}
