import 'invoice.dart';

/// someone living at (or looking after) a property: who the crew calls.
/// Never billed and never messaged by the app.
class PropertyTenant {
  const PropertyTenant({this.name = '', this.phone = '', this.email = ''});

  final String name;
  final String phone;
  final String email;

  factory PropertyTenant.fromMap(Map<String, dynamic> map) => PropertyTenant(
        name: (map['name'] as String? ?? '').trim(),
        phone: (map['phone'] as String? ?? '').trim(),
        email: (map['email'] as String? ?? '').trim(),
      );

  Map<String, dynamic> toMap() =>
      {'name': name.trim(), 'phone': phone.trim(), 'email': email.trim()};

  static List<PropertyTenant> listFrom(dynamic value) => [
        for (final row in value is List ? value : const [])
          if (row is Map) PropertyTenant.fromMap(Map<String, dynamic>.from(row)),
      ];
}

/// a place the business works on for a client (`client_signups.properties`).
/// The client is who pays; a property may be somewhere else entirely, with
/// its own tenants. Always read them through `ClientProfile.allProperties`.
class ClientProperty {
  const ClientProperty({
    required this.id,
    required this.address,
    this.name = '',
    this.tenants = const [],
  });

  /// the id of a client's original property, before they had a list
  static const mainId = 'main';

  final String id;
  final String address;

  /// optional nickname, only shown to staff ("Maple St duplex")
  final String name;
  final List<PropertyTenant> tenants;

  String get label => name.isEmpty ? address : '$name ($address)';
  PropertyRef get ref => PropertyRef(id: id, address: address);

  /// nothing beyond the client's own address, so no list needs storing
  bool get isPlain => id == mainId && name.isEmpty && tenants.isEmpty;

  factory ClientProperty.fromMap(Map<String, dynamic> map) => ClientProperty(
        id: (map['id'] as String? ?? '').trim(),
        address: (map['address'] as String? ?? '').trim(),
        name: (map['name'] as String? ?? '').trim(),
        tenants: PropertyTenant.listFrom(map['tenants']),
      );

  Map<String, dynamic> toMap() => {
        'id': id,
        'address': address.trim(),
        'name': name.trim(),
        'tenants': [for (final t in tenants) t.toMap()],
      };

  ClientProperty withAddress(String value) =>
      ClientProperty(id: id, address: value, name: name, tenants: tenants);
}

/// the property an estimate, invoice, job or line is for, with the address
/// copied in so a sent document never changes when the client's list does
class PropertyRef {
  const PropertyRef({required this.id, required this.address});

  final String id;
  final String address;

  static PropertyRef? from(dynamic id, dynamic address) {
    final key = id is String ? id.trim() : '';
    if (key.isEmpty) return null;
    return PropertyRef(id: key, address: address is String ? address.trim() : '');
  }

  @override
  bool operator ==(Object other) => other is PropertyRef && other.id == id;
  @override
  int get hashCode => id.hashCode;
}

/// lines for one property, as shown on estimates, invoices and PDFs
class PropertyLines {
  const PropertyLines(this.property, this.lines);

  /// null = lines that aren't for one property (a discount)
  final PropertyRef? property;
  final List<InvoiceServiceItem> lines;

  static const sharedLabel = 'All properties';

  String get label => property?.address ?? sharedLabel;
  double get subtotal =>
      lines.fold<double>(0, (sum, line) => sum + line.price);
}

/// Rules for documents covering several properties. An estimate or invoice
/// for one property carries it on the document; for several, every line
/// carries its own and the document carries none. Mirrored in Python
/// (estimate_templates.property_groups / split_by_property); both run
/// backend/tests/property_split_cases.json.
class PropertySplit {
  PropertySplit._();

  static bool hasSeveral(List<InvoiceServiceItem> lines) =>
      lines.any((line) => line.property != null);

  /// one group per property in order of first appearance, then the lines
  /// that belong to none. A single unlabeled group when nothing is tagged.
  static List<PropertyLines> groups(List<InvoiceServiceItem> lines) {
    final byProperty = <PropertyRef, List<InvoiceServiceItem>>{};
    final shared = <InvoiceServiceItem>[];
    for (final line in lines) {
      final property = line.property;
      (property == null ? shared : byProperty.putIfAbsent(property, () => []))
          .add(line);
    }
    return [
      for (final entry in byProperty.entries)
        PropertyLines(entry.key, entry.value),
      if (shared.isNotEmpty) PropertyLines(null, shared),
    ];
  }

  /// what to store: lines all for one property become a document-level
  /// property with plain lines; [fallback] is used when no line is tagged
  static ({List<InvoiceServiceItem> lines, PropertyRef? property}) normalize(
      List<InvoiceServiceItem> lines, PropertyRef? fallback) {
    final tagged = {for (final l in lines) if (l.property != null) l.property!};
    if (tagged.isEmpty) return (lines: lines, property: fallback);
    if (tagged.length > 1 || lines.any((l) => l.property == null)) {
      return (lines: lines, property: null);
    }
    return (
      lines: [for (final l in lines) l.withProperty(null)],
      property: tagged.first,
    );
  }

  /// one job per property. A shared line (the discount) is split across them
  /// by price, to the cent, the last one taking what's left, so the jobs add
  /// up to exactly the estimate's total.
  static List<PropertyLines> jobs(
      List<InvoiceServiceItem> lines, PropertyRef? documentProperty) {
    final all = groups(lines);
    final parts = [for (final g in all) if (g.property != null) g];
    if (parts.isEmpty) return [PropertyLines(documentProperty, lines)];
    final out = [for (final p in parts) PropertyLines(p.property, [...p.lines])];
    final weights = [for (final p in parts) (p.subtotal * 100).round()];
    final weightSum = weights.fold<int>(0, (a, b) => a + b);
    for (final g in all.where((g) => g.property == null)) {
      for (final line in g.lines) {
        final cents = (line.price * 100).round();
        var left = cents;
        for (var i = 0; i < out.length; i++) {
          final share = i == out.length - 1
              ? left
              : weightSum == 0
                  ? 0
                  : (cents * weights[i] / weightSum).round();
          left -= share;
          if (share == 0) continue;
          out[i].lines.add(InvoiceServiceItem(
              name: line.name,
              description: line.description,
              price: share / 100,
              property: out[i].property));
        }
      }
    }
    return out;
  }
}
