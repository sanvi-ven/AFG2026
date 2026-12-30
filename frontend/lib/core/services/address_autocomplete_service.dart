import 'dart:convert';

import 'package:http/http.dart' as http;

/// service for searching address suggestions using openstreetmap nominatim api.
/// provides autocomplete suggestions as users type an address.
class AddressAutocompleteService {
  AddressAutocompleteService._();

  static const String _baseUrl = 'https://nominatim.openstreetmap.org/search';

  /// searches for address sugestions matching the given query.
  /// returns empty list if query is less than 3 characters or api call fails.
  static Future<List<String>> search(String query) async {
    final trimmed = query.trim();
    if (trimmed.length < 3) {
      return const [];
    }

    final uri = Uri.parse(_baseUrl).replace(queryParameters: {
      'q': trimmed,
      'format': 'jsonv2',
      'addressdetails': '1',
      'limit': '6',
    });
// Used flutter docs to understand how to make http requests: https://docs.flutter.dev/cookbook/networking/fetch-data
    final response = await http.get(
      uri,
      headers: const {
        'Accept': 'application/json',
        // nominatim policy requires an identifying user agent.
        'User-Agent': 'AFG2026-ClientSignup/1.0 (contact: local-dev)',
      },
    );

    if (response.statusCode < 200 || response.statusCode >= 300) {
      return const [];
    }

    final decoded = jsonDecode(response.body);
    if (decoded is! List) {
      return const [];
    }

    final values = decoded
        .whereType<Map<String, dynamic>>()
        .map(formatPlace)
        .where((item) => item.isNotEmpty)
        .toSet()
        .toList();

    return values;
  }

  /// "8 Hobblebush Road, Shrewsbury, MA 01545", as you'd write it, instead
  /// of nominatim's full "8, Hobblebush Road, Shrewsbury, Worcester County,
  /// Massachusetts, 01545, United States". Anything that isn't a US street
  /// address keeps the full name.
  static String formatPlace(Map<String, dynamic> item) {
    final full = (item['display_name'] as String? ?? '').trim();
    final parts = item['address'];
    if (parts is! Map) return full;
    String part(String key) => '${parts[key] ?? ''}'.trim();
    final town = ['city', 'town', 'village', 'hamlet', 'municipality']
        .map(part)
        .firstWhere((v) => v.isNotEmpty, orElse: () => '');
    final state = part('ISO3166-2-lvl4');
    if (part('road').isEmpty || town.isEmpty || !state.startsWith('US-')) {
      return full;
    }
    return [
      '${part('house_number')} ${part('road')}'.trim(),
      town,
      '${state.substring(3)} ${part('postcode')}'.trim(),
    ].join(', ');
  }
}
