import 'package:flutter/material.dart';

import '../../models/cash_discount.dart';

/// the one line under a card's Total saying the prices are cash prices and
/// what the total is by card (nothing without a cash discount)
class CashDiscountNote extends StatelessWidget {
  const CashDiscountNote(
      {required this.total,
      required this.percent,
      this.perMow = false,
      this.oneTime = 0,
      super.key});

  /// null while it depends on what the client picks
  final double? total;
  final double? percent;
  final bool perMow;
  final double oneTime;

  @override
  Widget build(BuildContext context) {
    final note =
        CashDiscount.note(total, percent, perMow: perMow, oneTime: oneTime);
    if (note == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 2),
      child: Text(note, style: Theme.of(context).textTheme.bodySmall),
    );
  }
}
