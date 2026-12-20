import 'package:anchor/models/cash_discount.dart';
import 'package:anchor/models/invoice.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  // the same cases as CASH_CASES in backend/tests/test_estimate_templates.py
  const cases = <List<num?>>[
    [40, 3.5, 41.45],
    [385.5, 3.5, 399.48],
    [0.1, 3.5, 0.1],
    [-12, 3.5, -12.44],
    [40, null, 40],
    [40, 0, 40],
    [1000, 3, 1030.93],
    [19.99, 3.5, 20.72],
  ];

  test('regular price matches the backend to the cent', () {
    for (final c in cases) {
      expect(CashDiscount.regular(c[0]!.toDouble(), c[1]?.toDouble()),
          c[2]!.toDouble(),
          reason: '${c[0]} at ${c[1]}%');
    }
    expect(CashDiscount.amount(40, 3.5), 1.45);
  });

  test('card pays the regular total, everything else the cash total', () {
    final invoice = Invoice(
      id: 'i',
      invoiceNumber: 'INV-1',
      clientId: 'c',
      services: const [InvoiceServiceItem(name: 'Mow', price: 40)],
      total: 40,
      status: 'sent',
      createdAt: DateTime(2027),
      updatedAt: DateTime(2027),
      cashDiscountPercent: 3.5,
    );
    expect(CashDiscount.amountDue(invoice, 'card'), 41.45);
    for (final method in CashDiscount.cashMethods) {
      expect(CashDiscount.amountDue(invoice, method), 40);
    }
    final plain = Invoice.fromMap({...invoice.toMap(), 'cashDiscountPercent': null});
    expect(CashDiscount.amountDue(plain, 'card'), 40);
  });
}
