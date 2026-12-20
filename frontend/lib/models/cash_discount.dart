import 'invoice.dart';

/// The cash discount (Massachusetts bans card surcharges, so card fees are
/// covered the other way round): the price the owner enters is the CASH
/// price, and a client paying by card pays the regular price,
/// cash ÷ (1 − pct). Documents show the cash price large with the regular
/// price small under it, then a regular total, a "Cash discount" line, and
/// the cash total. Stored prices and totals always stay the cash ones.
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

  /// the regular total: always worked out from the cash total (so a card
  /// pays exactly cash ÷ (1 − pct)); each line's regular price is shown
  /// for reference and may not add up to it to the cent
  static double regularTotal(double cashTotal, double? percent) =>
      regular(cashTotal, percent);

  /// regular total − cash total (the discount line)
  static double amount(double cashTotal, double? percent) =>
      _round(regularTotal(cashTotal, percent) - cashTotal);

  /// the cash discount line's label
  static String label(double? percent) =>
      'Cash discount: pay by bank transfer, check, cash, Venmo, PayPal, or '
      'Zelle (${_pct(percent)}%)';

  /// short form for tight spots (cards, chips)
  static String shortLabel(double? percent) =>
      'Cash discount (${_pct(percent)}%)';

  static String _pct(double? percent) {
    final p = percent ?? 0;
    return p == p.roundToDouble() ? p.toStringAsFixed(0) : p.toString();
  }

  static double _round(double v) => (v * 100).roundToDouble() / 100;

  /// what's owed for an invoice paid by [method]: the regular total by
  /// card, the cash total otherwise
  static double amountDue(Invoice invoice, String? method) =>
      method == card && isOn(invoice.cashDiscountPercent)
          ? regularTotal(invoice.total, invoice.cashDiscountPercent)
          : invoice.total;
}
