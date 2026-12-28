import 'package:anchor/models/owner_settings.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('automatic invoice sending is off until it is turned on', () {
    final s = OwnerSettings.fromMap(const {});
    expect(s.autoSendInvoices, isFalse);
    expect(s.mayAutoSend(DateTime(2099)), isFalse);
    expect(s.toMap()['auto_send_invoices_since'], isNull);
  });

  test('turning it on leaves older invoices alone', () {
    final on = DateTime(2027, 4, 1);
    final s = OwnerSettings.fromMap(
        {'auto_send_invoices_since': Timestamp.fromDate(on)});
    expect(s.mayAutoSend(DateTime(2027, 3, 31)), isFalse);
    expect(s.mayAutoSend(DateTime(2027, 4, 2)), isTrue);
    expect(s.toMap()['auto_send_invoices_since'], on);
  });
}
