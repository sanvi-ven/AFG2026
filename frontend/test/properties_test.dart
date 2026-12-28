import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:anchor/core/services/pdf_layout_helpers.dart';
import 'package:anchor/models/client_profile.dart';
import 'package:anchor/models/client_property.dart';
import 'package:anchor/models/invoice.dart';
import 'package:pdf/widgets.dart' as pw;

PropertyRef? ref(String? id) =>
    id == null ? null : PropertyRef(id: id, address: '$id St');

InvoiceServiceItem line(String name, String? property, num price) =>
    InvoiceServiceItem(name: name, price: price.toDouble(), property: ref(property));

ClientProfile client(Map<String, dynamic> extra) => ClientProfile.fromMap({
      'id': 'c',
      'first_name': 'Pat',
      'last_name': 'Lee',
      'phone_number': '555-0100',
      'email': 'client.c@no-login.internal',
      'address': '1 Home Rd',
      ...extra,
    });

void main() {
  final cases = jsonDecode(
          File('../backend/tests/property_split_cases.json').readAsStringSync())
      as List;
  for (final c in cases.cast<Map<String, dynamic>>()) {
    test('split: ${c['name']}', () {
      final lines = [
        for (final l in c['lines'] as List) line(l[0], l[1], l[2] as num),
      ];
      final jobs = PropertySplit.jobs(lines, ref(c['document'] as String?));
      expect([
        for (final j in jobs)
          [j.property?.id, [for (final l in j.lines) [l.name, l.price]]],
      ], c['jobs']);
      final cents = lines.fold<int>(0, (s, l) => s + (l.price * 100).round());
      expect((jobs.fold<double>(0, (s, j) => s + j.subtotal) * 100).round(), cents);
    });
  }

  test('lines all for one property are stored as a plain document', () {
    final one = PropertySplit.normalize([line('A', 'a', 1), line('B', 'a', 2)], null);
    expect(one.property?.id, 'a');
    expect(one.lines.every((l) => l.property == null), isTrue);
    expect(one.lines.first.toMap().containsKey('propertyId'), isFalse);
    final two = PropertySplit.normalize([line('A', 'a', 1), line('B', 'b', 2)], ref('a'));
    expect(two.property, isNull);
    expect(two.lines.last.property?.id, 'b');
  });

  test('a line keeps its property through storage', () {
    final back = InvoiceServiceItem.fromMap(line('A', 'a', 1).toMap());
    expect(back.property?.address, 'a St');
  });

  test('a client with no list has just their address', () {
    final c = client({});
    expect(c.allProperties.single.id, ClientProperty.mainId);
    expect(c.needsProperty, isFalse);
    expect(c.realEmail, '');
  });

  test('the first property follows the client address', () {
    final c = client({
      'properties': [
        {'id': 'main', 'address': 'old', 'tenants': [{'name': 'Sam', 'phone': '1'}]},
        {'id': 'p2', 'address': '2 Rental Ave'},
      ],
    });
    expect(c.allProperties.map((p) => p.address), ['1 Home Rd', '2 Rental Ave']);
    expect(c.allProperties.first.tenants.single.name, 'Sam');
    expect(c.placesSummary, '1 Home Rd + 1 more property');
    // a client's own save must not touch these (the rules would reject it)
    expect(c.toMap().keys, isNot(contains('properties')));
    expect(c.copyWith(firstName: 'X').properties.length, 2);
  });

  List<String> billTo(ClientProfile c,
          {PropertyRef? property, bool several = false, bool template = false}) =>
      PdfLayoutHelpers.billToLines(
          client: c,
          fallbackClientId: 'c',
          property: property,
          several: several,
          template: template);

  test('bill to', () {
    expect(billTo(client({})), ['Pat Lee', '1 Home Rd', '555-0100']);
    expect(billTo(client({}), template: true),
        ['Pat Lee', 'Service address: 1 Home Rd']);
    final landlord =
        client({'billing_name': 'Lee LLC', 'billing_address': '9 Office Pl'});
    expect(billTo(landlord), [
      'Lee LLC',
      'Attn: Pat Lee',
      '9 Office Pl',
      '555-0100',
      'Service address: 1 Home Rd',
    ]);
    expect(billTo(landlord, property: ref('p')).last, 'Service address: p St');
    expect(billTo(landlord, several: true), isNot(contains(contains('Service'))));
    expect(billTo(landlord, template: true), [
      'Lee LLC', 'Attn: Pat Lee', '9 Office Pl', 'Service address: 1 Home Rd',
    ]);
  });

  test('a grouped PDF builds, over several pages', () async {
    final pdf = pw.Document()
      ..addPage(pw.MultiPage(
          build: (_) => PdfLayoutHelpers.lineItems([
                for (var p = 0; p < 8; p++)
                  for (var i = 0; i < 9; i++) line('Line $i', 'p$p', 10),
                line('Discount', null, -5),
              ], 3.5)));
    expect((await pdf.save()).length, greaterThan(1000));
  });
}
