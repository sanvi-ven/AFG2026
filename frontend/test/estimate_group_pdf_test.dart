import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:anchor/core/services/estimate_pdf_service.dart';
import 'package:anchor/models/client_property.dart';
import 'package:anchor/models/estimate.dart';
import 'package:anchor/models/legal_document.dart';
import 'package:anchor/models/mowing.dart';
import 'package:anchor/models/owner_settings.dart';

/// a mowing estimate as Firestore holds it
Estimate mow(String id, String address, String? frequency) => Estimate.fromMap({
      'id': id,
      'estimateNumber': 'EST-$id',
      'clientId': 'c1',
      'type': 'mowing',
      'status': 'pending',
      'services': const [],
      'total': 0,
      'groupId': 'g1',
      'cashDiscountPercent': 3.5,
      'propertyId': id,
      'propertyAddress': address,
      'createdAt': '2026-12-30T12:00:00',
      'updatedAt': '2026-12-30T12:00:00',
      'mowing': {
        'frequencyPrices': {'weekly': 45, 'biweekly': 60},
        'addOnPrices': const {},
        'seasonalPrices': const {},
        'seasonStart': '2027-04-15',
        'seasonEnd': '2027-10-31',
        'selection': {'frequency': frequency, 'addOns': [], 'interested': []},
      },
    });

int pages(List<int> pdf) => RegExp(r'/Type\s*/Page\b(?!s)')
    .allMatches(latin1.decode(pdf))
    .length;

void main() {
  final a = mow('0001', '1 Maple St', 'weekly');
  final b = mow('0002', '2 Oak St', 'biweekly');
  final policy = LegalDocument(
      id: 'mowing_policy',
      title: 'Lawn Mowing Policy',
      content: '# Policy\n\nRules.',
      updatedAt: DateTime(2026));
  final settings = OwnerSettings.empty();

  test('estimates keep their property', () {
    expect(a.property, isA<PropertyRef>());
    expect(a.isMowing, isTrue);
    expect(MowingCatalog.frequencies, isNotEmpty);
  });

  test('a combined PDF has every property and one policy', () async {
    final one = await EstimatePdfService.render(
        estimates: [a], ownerSettings: settings, policies: [policy]);
    final both = await EstimatePdfService.render(
        estimates: [a, b], ownerSettings: settings, policies: [policy]);
    final out = Platform.environment['PDF_OUT'];
    if (out != null) File(out).writeAsBytesSync(both);
    // the list page, each estimate in full, the policy once
    expect(pages(both), 1 + 2 * (pages(one) - 1) + 1);
  });

  test('the first page lists what was picked, or leaves the price open', () {
    expect(EstimatePdfService.summaryRow(a),
        (picked: 'Weekly mowing', total: 45.0, suffix: ' / mow'));
    expect(EstimatePdfService.summaryRow(mow('3', 'x', null)).total, isNull);
  });
}
