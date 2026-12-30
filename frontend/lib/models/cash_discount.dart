import 'package:intl/intl.dart';

import 'invoice.dart';

/// The cash discount (Massachusetts bans card surcharges, so card fees are
/// covered the other way round): the price the owner enters is the CASH
/// price, and a client paying by card pays the regular price,
/// cash ÷ (1 − pct). Documents show plain cash prices, then ONE line under
/// the total ([note]) saying so and giving the regular total by card in
/// dollars. That dollar figure has to stay: under MGL c.140D §1 a single
/// posted price IS the regular price, and charging a card more than it is a
/// banned surcharge; with both posted, the card price is the regular one and
/// the cash price a discount. Stored prices and totals stay the cash ones.
///
/// Each estimate/invoice stamps the owner's percent when it's created
/// (`cashDiscountPercent`); null means it predates the discount (or it was
/// off) and shows plain prices. Mirrored in backend estimate_templates.py
/// (`regular_price`) and web/quote.html (`regular`); keep the three equal.
class CashDiscount {
  CashDiscount._();

  /// the percent the owner starts from when turning it on
  static const defaultPercent = 3.5;

  /// every way of paying that gets the cash price (owner's call: anything
  /// but a card, including the payment apps)
  static const cashMethods = <String>[
    'cash',
    'check',
    'bank',
    'venmo',
    'paypal',
    'zelle',
  ];
  static const card = 'card';

  static const methodLabels = <String, String>{
    'cash': 'Cash',
    'check': 'Check',
    'bank': 'Bank transfer',
    'venmo': 'Venmo',
    'paypal': 'PayPal',
    'zelle': 'Zelle',
    'card': 'Card',
  };

  /// true when [percent] is a usable discount
  static bool isOn(double? percent) =>
      percent != null && percent > 0 && percent < 50;

  /// the regular (card) price for a cash price, to the cent, half up.
  /// Negative lines (a discount line) scale the same way.
  static double regular(double cash, double? percent) {
    if (!isOn(percent)) return cash;
    final value = cash / (1 - percent! / 100);
    // half away from zero, like backend round_half_up_cents
    final cents = (value.abs() * 100).roundToDouble();
    return (value < 0 ? -cents : cents) / 100;
  }

  /// the regular total, always worked out from the cash total
  static double regularTotal(double cashTotal, double? percent) =>
      regular(cashTotal, percent);

  /// the one line under a total (null without a discount). [total] is the
  /// cash total, null while it depends on what the client picks;
  /// [regular] overrides the card figure (a sum over several estimates);
  /// [oneTime] is a mowing contract's one-time work. Mirrored by
  /// cash_discount_note (estimate_templates.py) and cashNote (quote.html).
  static String? note(double? total, double? percent,
      {bool perMow = false, double oneTime = 0, double? regularSum}) {
    if (!isOn(percent) || total != null && total <= 0) return null;
    final start =
        'Prices include our ${_pct(percent)}% cash discount (any payment except card).';
    if (total == null) {
      return '$start The regular price by card shows once you pick your options.';
    }
    final card = _money(regularSum ?? regularTotal(total, percent));
    if (!perMow) return '$start Regular total by card: $card.';
    return '$start Regular price by card: $card per mow'
        '${oneTime > 0 ? ', plus ${_money(regular(oneTime, percent))} for one-time work' : ''}.';
  }

  static String _money(double v) =>
      NumberFormat.currency(symbol: r'$', decimalDigits: 2).format(v);

  static String _pct(double? percent) {
    final p = percent ?? 0;
    return p == p.roundToDouble() ? p.toStringAsFixed(0) : p.toString();
  }

  /// what's owed for an invoice paid by [method]: the regular total by
  /// card, the cash total otherwise
  static double amountDue(Invoice invoice, String? method) =>
      method == card && isOn(invoice.cashDiscountPercent)
          ? regularTotal(invoice.total, invoice.cashDiscountPercent)
          : invoice.total;
}
