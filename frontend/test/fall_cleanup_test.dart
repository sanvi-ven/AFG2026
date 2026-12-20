import 'package:anchor/models/estimate.dart';
import 'package:flutter_test/flutter_test.dart';

Estimate _fallCleanup(Map<String, dynamic> selection,
    {List<Map<String, dynamic>> additionalWork = const []}) {
  return Estimate.fromMap({
    'id': 'e1',
    'estimateNumber': 'EST-0001',
    'clientId': 'c1',
    'type': 'fall_cleanup',
    'services': additionalWork,
    // a stale stored total must be ignored for fall cleanup estimates
    'total': 9999,
    'fallCleanup': {
      'packagePrices': {'essential': 200, 'premium': 300, 'both': 400},
      'disposalPrices': {'woods_curb': 0, 'bag_leave': 50, 'haul_away': 75},
      'extraPrices': {
        'gutter_cleaning': 200,
        'aeration_overseeding': null,
        'hardscape_weed_removal': 75,
        'asap_service': 35,
      },
      'selection': selection,
    },
  });
}

void main() {
  test('total = selected package + disposal + checked extras + additional work',
      () {
    final estimate = _fallCleanup(
      {
        'package': 'premium',
        'disposal': 'woods_curb',
        'extras': ['gutter_cleaning']
      },
      additionalWork: [
        {'name': 'Hedge trim', 'price': 120},
      ],
    );
    expect(estimate.isCleanup, isTrue);
    expect(estimate.total, 620);
    expect(estimate.fallCleanup!.hasUponRequestSelected, isFalse);
    expect(estimate.billableServices.map((item) => item.price),
        [300, 0, 200, 120]);
  });

  test('nothing selected works as a menu with no total', () {
    final estimate =
        _fallCleanup({'package': null, 'disposal': null, 'extras': []});
    expect(estimate.fallCleanup!.hasPackage, isFalse);
    expect(estimate.total, 0);
  });

  test('an unpriced extra is only an interest: left out of the sum, not flagged', () {
    final estimate = _fallCleanup({
      'package': 'both',
      'disposal': 'haul_away',
      'extras': ['aeration_overseeding'],
    });
    expect(estimate.total, 475);
    expect(estimate.fallCleanup!.hasUponRequestSelected, isFalse);
    expect(estimate.fallCleanup!.interestedNames, ['Aeration & Overseeding']);
    expect(estimate.fallCleanup!.isTwoVisit, isTrue);
  });

  test('a standard estimate keeps its stored total and services', () {
    final estimate = Estimate.fromMap({
      'id': 'e2',
      'services': [
        {'name': 'Mow', 'price': 50},
      ],
      'total': 50,
    });
    expect(estimate.isCleanup, isFalse);
    expect(estimate.billableServices.single.name, 'Mow');
  });

  test('a spring cleanup estimate reads springCleanup and bills with spring names', () {
    final estimate = Estimate.fromMap({
      'id': 'e2',
      'estimateNumber': 'EST-0002',
      'clientId': 'c1',
      'type': 'spring_cleanup',
      'services': [
        {'name': 'Brush pile', 'price': 40}
      ],
      'total': 9999,
      'springCleanup': {
        'packagePrices': {'essential': 180, 'premium': 320},
        'disposalPrices': {'woods_curb': 0, 'bag_leave': 50, 'haul_away': 75},
        'extraPrices': {'first_mow': 45},
        'selection': {
          'package': 'premium',
          'disposal': 'bag_leave',
          'extras': ['first_mow'],
        },
      },
    });
    expect(estimate.isCleanup, isTrue);
    expect(estimate.fallCleanup!.season.type, 'spring_cleanup');
    expect(estimate.fallCleanup!.isTwoVisit, isFalse);
    expect(estimate.total, 320 + 50 + 45 + 40);
    expect(estimate.billableServices.map((s) => s.name).toList(), [
      'Spring Cleanup: Premium',
      'Debris Disposal: Bag & Leave On-Site',
      'First Mow of the Season',
      'Brush pile',
    ]);
    final map = estimate.toMap();
    expect(map['fallCleanup'], isNull);
    expect((map['springCleanup'] as Map)['selection']['package'], 'premium');
  });
}
