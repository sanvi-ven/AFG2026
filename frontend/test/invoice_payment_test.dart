import 'package:anchor/core/services/invoice_pdf_service.dart';
import 'package:anchor/models/invoice.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/widgets.dart' as pw;

Invoice _invoice(Map<String, dynamic> extra) => Invoice.fromMap({
      'id': 'i1',
      'invoiceNumber': 'INV-0001',
      'clientId': 'c1',
      'total': 45.0,
      'status': 'sent',
      ...extra,
    });

void main() {
  test('an invoice never paid online reads as before', () {
    final i = _invoice({});
    expect(i.isSettling, isFalse);
    expect(i.onlinePayment, isNull);
  });

  test('clearing and scheduled payments stop reminders; failed ones do not', () {
    expect(
        _invoice({
          'onlinePayment': {'status': 'processing', 'method': 'bank'}
        }).isPaymentProcessing,
        isTrue);
    expect(_invoice({'autopayStatus': 'charging'}).isPaymentProcessing, isTrue);
    expect(_invoice({'autopayStatus': 'scheduled'}).isAutopayScheduled, isTrue);
    expect(
        _invoice({
          'autopayStatus': 'failed',
          'onlinePayment': {'status': 'failed', 'method': 'card'}
        }).isSettling,
        isFalse);
    expect(_invoice({'status': 'paid', 'autopayStatus': 'scheduled'}).isSettling,
        isFalse);
  });

  test('the PDF pay button links to the pay page', () async {
    const url = 'https://anchor-orpin.vercel.app/pay/abc123';
    final doc = pw.Document(compress: false)
      ..addPage(pw.Page(build: (_) => InvoicePdfService.payOnline(url)));
    final raw = String.fromCharCodes(await doc.save());
    expect('/URI'.allMatches(raw).length, greaterThanOrEqualTo(2));
    expect(raw.contains(url), isTrue);
  });
}
