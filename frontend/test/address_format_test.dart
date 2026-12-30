import 'package:anchor/core/services/address_autocomplete_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const full =
      '8, Elm Road, Shrewsbury, Worcester County, Massachusetts, 01545, United States';
  Map<String, dynamic> place(Map<String, dynamic>? address) =>
      {'display_name': full, 'address': address};

  test('a street address reads the way you write it', () {
    expect(
        AddressAutocompleteService.formatPlace(place({
          'house_number': '8',
          'road': 'Elm Road',
          'town': 'Shrewsbury',
          'ISO3166-2-lvl4': 'US-MA',
          'postcode': '01545',
        })),
        '8 Elm Road, Shrewsbury, MA 01545');
  });

  test('anything else keeps the full name', () {
    expect(AddressAutocompleteService.formatPlace(place(null)), full);
    expect(
        AddressAutocompleteService.formatPlace(
            place({'town': 'Shrewsbury', 'ISO3166-2-lvl4': 'US-MA'})),
        full);
  });
}
