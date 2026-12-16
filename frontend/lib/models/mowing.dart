import 'package:intl/intl.dart';

import 'invoice.dart';

/// one fixed option on a mowing estimate: a frequency, a per-mow add-on, or
/// a seasonal service the client can mark interest in. Names and
/// descriptions live here once, never per estimate; only prices are set per
/// estimate. MUST match backend/app/services/estimate_templates.py
/// (MOWING_NAMES / MOWING_DESCRIPTIONS); backend/tests checks it.
class MowingOption {
  const MowingOption({
    required this.key,
    required this.name,
    required this.description,
  });

  final String key;
  final String name;
  final String description;
}

/// the mowing season config: every option, in the order it always prints
class MowingCatalog {
  MowingCatalog._();

  static const frequencies = <MowingOption>[
    MowingOption(
      key: 'weekly',
      name: 'Weekly',
      description:
          'We mow once a week all season. Best for most lawns in spring and early summer.',
    ),
    MowingOption(
      key: 'biweekly',
      name: 'Every Other Week',
      description:
          'We mow every other week. Best for slower-growing or lower-traffic lawns.',
    ),
  ];

  /// added to every mow when picked (and priced)
  static const addOns = <MowingOption>[
    MowingOption(
      key: 'bagging',
      name: 'Bag & Haul Clippings',
      description:
          'We bag the clippings and take them away instead of mulching them back into the lawn.',
    ),
    MowingOption(
      key: 'bed_weeding',
      name: 'Bed Weeding',
      description: 'We pull the weeds in your garden beds on every visit.',
    ),
  ];

  /// "interested" only: quoted and billed on their own, never in the total
  static const seasonal = <MowingOption>[
    MowingOption(
      key: 'spring_cleanup',
      name: 'Spring Cleanup',
      description:
          'Clear out leaves, sticks and winter debris from the lawn and beds to start the season clean.',
    ),
    MowingOption(
      key: 'fertilizer',
      name: 'Fertilizer & Weed Control',
      description: 'A seasonal program to feed the lawn and keep weeds down.',
    ),
    MowingOption(
      key: 'bed_edging',
      name: 'Bed Edging',
      description: 'Cut a clean, crisp edge around your garden beds.',
    ),
    MowingOption(
      key: 'hedge_trimming',
      name: 'Hedge Trimming',
      description:
          'Shape and trim your hedges and shrubs so they look neat and healthy.',
    ),
    MowingOption(
      key: 'fall_cleanup',
      name: 'Fall Cleanup',
      description: 'Clear the leaves from your lawn and beds before winter.',
    ),
  ];

  static const policyUrl = 'rplandscaping.org/mowing2027policy';

  /// what every visit includes, printed on the estimate
  static const included =
      'Every mow includes mowing, weed whacking where the mower can\'t reach, '
      'edging along driveways, walkways and curbs, and blowing clippings off '
      'all hard surfaces. Clippings are mulched back into the lawn.';

  /// default Terms for a new mowing estimate. MUST match
  /// MowingTemplate.default_terms in the backend.
  static String defaultTerms(String companyName) {
    final business =
        companyName.trim().isEmpty ? 'our' : 'the ${companyName.trim()}';
    return 'This is a full-season agreement, priced per mow. Each mow is billed '
        'after it\'s done, and the last mow of the season is free when you stay '
        'with us the whole season. Invoices unpaid after 7 days, without a '
        'payment arrangement made ahead of time, incur a one-time 10% late fee. '
        'By approving this estimate, you agree to $business Lawn Mowing Policy '
        '(2027), which is provided with this estimate and can also be found at '
        '$policyUrl.';
  }

  /// the next season that hasn't ended yet: April 15 to October 31
  static (DateTime, DateTime) defaultSeason([DateTime? today]) {
    final now = today ?? DateTime.now();
    final day = DateTime(now.year, now.month, now.day);
    final year = day.isAfter(DateTime(now.year, 10, 31)) ? now.year + 1 : now.year;
    return (DateTime(year, 4, 15), DateTime(year, 10, 31));
  }

  static MowingOption? find(List<MowingOption> options, String? key) {
    for (final option in options) {
      if (option.key == key) return option;
    }
    return null;
  }
}

/// what the client picked: one frequency, any per-mow add-ons, and any
/// seasonal services they're interested in. Its own map so Firestore rules
/// can let a client write only this part when approving.
class MowingSelection {
  const MowingSelection({
    this.frequency,
    this.addOns = const <String>[],
    this.interested = const <String>[],
  });

  final String? frequency;
  final List<String> addOns;
  final List<String> interested;

  factory MowingSelection.fromMap(Map<String, dynamic> map) {
    final frequency = (map['frequency'] as String?)?.trim() ?? '';
    List<String> keys(dynamic value) =>
        (value as List<dynamic>? ?? const <dynamic>[]).whereType<String>().toList();
    return MowingSelection(
      frequency: frequency.isEmpty ? null : frequency,
      addOns: keys(map['addOns']),
      interested: keys(map['interested']),
    );
  }

  Map<String, dynamic> toMap() => {
        'frequency': frequency,
        'addOns': addOns,
        'interested': interested,
      };
}

/// the mowing portion of an Estimate (estimate.type == 'mowing'). A mowing
/// estimate is priced per mow and has no line items or discount.
class MowingDetails {
  const MowingDetails({
    required this.frequencyPrices,
    required this.addOnPrices,
    required this.seasonalPrices,
    required this.seasonStart,
    required this.seasonEnd,
    this.selection = const MowingSelection(),
  });

  /// a null (or missing) frequency price means that frequency isn't offered
  final Map<String, double?> frequencyPrices;

  /// a null add-on price means "we'll price it with you"
  final Map<String, double?> addOnPrices;

  /// optional starting prices for seasonal services; null = "quote later"
  final Map<String, double?> seasonalPrices;
  final DateTime seasonStart;
  final DateTime seasonEnd;
  final MowingSelection selection;

  static final _iso = DateFormat('yyyy-MM-dd');

  factory MowingDetails.defaults() {
    final (start, end) = MowingCatalog.defaultSeason();
    return MowingDetails(
      frequencyPrices: {for (final o in MowingCatalog.frequencies) o.key: null},
      addOnPrices: {for (final o in MowingCatalog.addOns) o.key: null},
      seasonalPrices: {for (final o in MowingCatalog.seasonal) o.key: null},
      seasonStart: start,
      seasonEnd: end,
    );
  }

  factory MowingDetails.fromMap(Map<String, dynamic> map) {
    Map<String, double?> readPrices(dynamic value) {
      if (value is! Map) return <String, double?>{};
      return value.map(
          (key, price) => MapEntry(key.toString(), (price as num?)?.toDouble()));
    }

    final (defaultStart, defaultEnd) = MowingCatalog.defaultSeason();
    DateTime readDate(dynamic value, DateTime fallback) =>
        DateTime.tryParse((value as String?) ?? '') ?? fallback;
    final selection = map['selection'];
    return MowingDetails(
      frequencyPrices: readPrices(map['frequencyPrices']),
      addOnPrices: readPrices(map['addOnPrices']),
      seasonalPrices: readPrices(map['seasonalPrices']),
      seasonStart: readDate(map['seasonStart'], defaultStart),
      seasonEnd: readDate(map['seasonEnd'], defaultEnd),
      selection: selection is Map
          ? MowingSelection.fromMap(
              selection.map((key, value) => MapEntry(key.toString(), value)))
          : const MowingSelection(),
    );
  }

  Map<String, dynamic> toMap() => {
        'frequencyPrices': frequencyPrices,
        'addOnPrices': addOnPrices,
        'seasonalPrices': seasonalPrices,
        'seasonStart': _iso.format(seasonStart),
        'seasonEnd': _iso.format(seasonEnd),
        'selection': selection.toMap(),
      };

  MowingDetails copyWith({MowingSelection? selection}) => MowingDetails(
        frequencyPrices: frequencyPrices,
        addOnPrices: addOnPrices,
        seasonalPrices: seasonalPrices,
        seasonStart: seasonStart,
        seasonEnd: seasonEnd,
        selection: selection ?? this.selection,
      );

  List<MowingOption> get offeredFrequencies => [
        for (final o in MowingCatalog.frequencies)
          if (frequencyPrices[o.key] != null) o,
      ];

  MowingOption? get frequency =>
      MowingCatalog.find(MowingCatalog.frequencies, selection.frequency);

  bool get hasFrequency =>
      frequency != null && frequencyPrices[frequency!.key] != null;

  bool get isBiweekly => selection.frequency == 'biweekly';

  /// picked add-ons, in catalog order
  List<MowingOption> get pickedAddOns => [
        for (final o in MowingCatalog.addOns)
          if (selection.addOns.contains(o.key)) o,
      ];

  List<MowingOption> get pickedInterests => [
        for (final o in MowingCatalog.seasonal)
          if (selection.interested.contains(o.key)) o,
      ];

  /// a picked add-on with no price yet
  bool get hasUponRequestSelected =>
      pickedAddOns.any((o) => addOnPrices[o.key] == null);

  /// one mow: the frequency's price plus the priced, picked add-ons
  double get perMow {
    var total = hasFrequency ? frequencyPrices[frequency!.key]! : 0.0;
    for (final o in pickedAddOns) {
      total += addOnPrices[o.key] ?? 0;
    }
    return total;
  }

  String get seasonText {
    final sameYear = seasonStart.year == seasonEnd.year;
    final start = DateFormat(sameYear ? 'MMMM d' : 'MMMM d, y').format(seasonStart);
    return '$start to ${DateFormat('MMMM d, y').format(seasonEnd)}';
  }

  /// what each scheduled visit (and its invoice) carries. Mirrors
  /// estimate_templates.mowing_visit_items in the backend.
  List<InvoiceServiceItem> visitItems() {
    final freq = frequency;
    if (freq == null) return const [];
    return [
      InvoiceServiceItem(
        name: 'Lawn Mowing (${freq.name})',
        description: 'Mowing, trimming, edging and blowing off hard surfaces.',
        price: frequencyPrices[freq.key] ?? 0,
      ),
      for (final o in pickedAddOns)
        if (addOnPrices[o.key] != null)
          InvoiceServiceItem(name: o.name, price: addOnPrices[o.key]!),
    ];
  }
}
