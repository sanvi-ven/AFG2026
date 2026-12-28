import 'client_property.dart';

/// represents a client profile with contact info and preferences
class ClientProfile {
  const ClientProfile({
    required this.signupId,
    required this.email,
    required this.firstName,
    required this.lastName,
    required this.phoneNumber,
    required this.address,
    this.uid,
    this.archived = false,
    this.smsOptIn = false,
    this.properties = const [],
    this.billingName = '',
    this.billingAddress = '',
  });

  final String signupId;
  final String email;
  final String firstName;
  final String lastName;
  final String phoneNumber;
  final String address;
  /// explicit, freely-revocable opt-in to appointment/invoice text reminders
  /// — unchecked by default at signup and never implied just by supplying a
  /// phone number (A2P/CTIA rules require SMS consent to stay separate from,
  /// and never a condition of, creating an account). Only send a client an
  /// automated SMS when this is true.
  final bool smsOptIn;
  /// linked Firebase Auth uid — null for owner-created "dummy" clients who
  /// haven't claimed their account (and so have never logged in themselves)
  final String? uid;
  /// true once this client has a real login — false for unclaimed dummy clients
  bool get hasPassword => (uid ?? '').isNotEmpty;
  /// true once the owner has archived this client (hidden from active use,
  /// eligible for permanent delete)
  final bool archived;

  /// the stored property list, empty for most clients. Use [allProperties].
  final List<ClientProperty> properties;

  /// who invoices are made out to when it isn't the client's own name (an
  /// LLC, a property manager); blank = [fullName]
  final String billingName;

  /// where they're billed when that isn't the property; blank = [address]
  final String billingAddress;

  /// every place we work on for them. The first is always at [address], so
  /// everything that only knows about one address keeps working.
  List<ClientProperty> get allProperties {
    if (properties.isEmpty) {
      return address.isEmpty
          ? const []
          : [ClientProperty(id: ClientProperty.mainId, address: address)];
    }
    return [
      properties.first
          .withAddress(address.isEmpty ? properties.first.address : address),
      ...properties.skip(1),
    ];
  }

  ClientProperty? propertyById(String? id) {
    for (final property in allProperties) {
      if (property.id == id) return property;
    }
    return null;
  }

  bool get hasSeparateBilling =>
      billingName.isNotEmpty || billingAddress.isNotEmpty;
  String get billToName => billingName.isEmpty ? fullName : billingName;
  String get billToAddress => billingAddress.isEmpty ? address : billingAddress;

  /// worth naming the property on their paperwork: there's more than one, or
  /// it isn't where they're billed
  bool get needsProperty => allProperties.length > 1 || hasSeparateBilling;

  /// one line for lists: the address, or "12 Maple St + 2 more properties"
  String get placesSummary {
    final extra = allProperties.length - 1;
    if (extra < 1) return allProperties.isEmpty ? billToAddress : address;
    return '$address + $extra more propert${extra == 1 ? 'y' : 'ies'}';
  }

  /// '' for the placeholder a client with no email gets
  String get realEmail => email.endsWith('@no-login.internal') ? '' : email;

  String get greetingName {
    if (firstName.trim().isNotEmpty) {
      return firstName.trim();
    }
    return email.split('@').first;
  }

  /// get full name from first and last names
  String get fullName {
    final combined = '${firstName.trim()} ${lastName.trim()}'.trim();
    return combined.isEmpty ? greetingName : combined;
  }

  /// create empty profile for new client signup
  factory ClientProfile.emptyForSignup({
    required String signupId,
    required String email,
  }) {
    final normalizedEmail = email.trim().toLowerCase();
    final fallbackFirstName = normalizedEmail.split('@').first;
    return ClientProfile(
      signupId: signupId.trim(),
      email: normalizedEmail,
      firstName: fallbackFirstName,
      lastName: '',
      phoneNumber: '',
      address: '',
    );
  }
/// map-https://medium.com/@emanyaqoob/map-in-dart-flutter-adf80a0299b5
  factory ClientProfile.fromMap(Map<String, dynamic> map) {
    final rawName = (map['name'] as String? ?? '').trim();
    final nameParts = rawName.split(RegExp(r'\s+')).where((part) => part.isNotEmpty).toList();
    final rawAddress = map['address'];
    final legacyAddressMap = rawAddress is Map
        ? rawAddress.map((key, value) => MapEntry(key.toString(), value))
        : const <String, dynamic>{};
    final fallbackAddress = [
      legacyAddressMap['street'] as String? ?? map['street'] as String? ?? '',
      legacyAddressMap['country'] as String? ?? map['country'] as String? ?? '',
      legacyAddressMap['zip_code'] as String? ?? map['zipCode'] as String? ?? '',
    ].where((part) => part.trim().isNotEmpty).join(', ');

    return ClientProfile(
      signupId: (map['signupId'] as String? ?? map['id'] as String? ?? '').trim(),
      email: (map['email'] as String? ?? '').trim().toLowerCase(),
      firstName: (map['first_name'] as String? ?? map['firstName'] as String? ?? (nameParts.isNotEmpty ? nameParts.first : '')).trim(),
      lastName: (map['last_name'] as String? ?? map['lastName'] as String? ?? (nameParts.length > 1 ? nameParts.sublist(1).join(' ') : '')).trim(),
      phoneNumber: (map['phone_number'] as String? ?? map['phone'] as String? ?? '').trim(),
      address: (map['address'] as String? ?? fallbackAddress).trim(),
      uid: (map['uid'] as String?)?.trim().isEmpty ?? true ? null : (map['uid'] as String).trim(),
      archived: map['archived'] as bool? ?? false,
      smsOptIn: map['sms_opt_in'] as bool? ?? map['smsOptIn'] as bool? ?? false,
      properties: [
        for (final row in map['properties'] is List ? map['properties'] as List : const [])
          if (row is Map) ClientProperty.fromMap(Map<String, dynamic>.from(row)),
      ],
      billingName: (map['billing_name'] as String? ?? '').trim(),
      billingAddress: (map['billing_address'] as String? ?? '').trim(),
    );
  }

  /// convert profile to firestore map format. Properties and billing are left
  /// out: only the owner changes them (ClientProfileService.savePlaces), and
  /// the rules reject a client's own save that touches them.
  Map<String, dynamic> toMap() {
    return {
      'id': signupId.trim(),
      'email': email.trim().toLowerCase(),
      'first_name': firstName.trim(),
      'last_name': lastName.trim(),
      'phone_number': phoneNumber.trim(),
      'address': address.trim(),
      'sms_opt_in': smsOptIn,
    };
  }

  /// create copy of profile with updated fields
  ClientProfile copyWith({
    String? signupId,
    String? email,
    String? firstName,
    String? lastName,
    String? phoneNumber,
    String? address,
    String? uid,
    bool? archived,
    bool? smsOptIn,
    List<ClientProperty>? properties,
    String? billingName,
    String? billingAddress,
  }) {
    return ClientProfile(
      signupId: signupId ?? this.signupId,
      email: email ?? this.email,
      firstName: firstName ?? this.firstName,
      lastName: lastName ?? this.lastName,
      phoneNumber: phoneNumber ?? this.phoneNumber,
      address: address ?? this.address,
      uid: uid ?? this.uid,
      archived: archived ?? this.archived,
      smsOptIn: smsOptIn ?? this.smsOptIn,
      properties: properties ?? this.properties,
      billingName: billingName ?? this.billingName,
      billingAddress: billingAddress ?? this.billingAddress,
    );
  }
}
