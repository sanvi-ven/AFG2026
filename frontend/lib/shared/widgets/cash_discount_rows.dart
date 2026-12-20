import 'package:flutter/material.dart';

import '../../models/cash_discount.dart';

/// the small "Regular total" and "Cash discount" rows that go right above a
/// card's Total row when the estimate/invoice carries a cash discount
/// (nothing otherwise). The Total row below stays the cash price.
class CashDiscountRows extends StatelessWidget {
  const CashDiscountRows(
      {required this.cashTotal,
      required this.percent,
      this.regularLabel = 'Regular total',
      super.key});

  final double cashTotal;
  final double? percent;
  final String regularLabel;

  @override
  Widget build(BuildContext context) {
    if (!CashDiscount.isOn(percent)) return const SizedBox.shrink();
    final style = Theme.of(context).textTheme.bodySmall;
    Widget row(String label, String value) => Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: Row(children: [
            Expanded(child: Text(label, style: style)),
            Text(value, style: style),
          ]),
        );
    return Column(children: [
      row(regularLabel,
          '\$${CashDiscount.regularTotal(cashTotal, percent).toStringAsFixed(2)}'),
      row(CashDiscount.label(percent),
          '-\$${CashDiscount.amount(cashTotal, percent).toStringAsFixed(2)}'),
    ]);
  }
}
