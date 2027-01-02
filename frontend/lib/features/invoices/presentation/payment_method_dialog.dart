import 'package:flutter/material.dart';

import '../../../models/cash_discount.dart';
import '../../../models/invoice.dart';
import '../../../shared/widgets/app_selection.dart';

/// "How did they pay?" when marking an invoice paid. Returns the method
/// (a CashDiscount.methodLabels key), or null on cancel. Shows what that
/// method collects when the invoice carries a cash discount.
Future<String?> showPaymentMethodDialog(BuildContext context, Invoice invoice) {
  return showAppDialog<String>(
    context: context,
    builder: (_) => _PaymentMethodDialog(invoice: invoice),
  );
}

class _PaymentMethodDialog extends StatefulWidget {
  const _PaymentMethodDialog({required this.invoice});

  final Invoice invoice;

  @override
  State<_PaymentMethodDialog> createState() => _PaymentMethodDialogState();
}

class _PaymentMethodDialogState extends State<_PaymentMethodDialog> {
  String _method = 'check';

  @override
  Widget build(BuildContext context) {
    final invoice = widget.invoice;
    final discounted = CashDiscount.isOn(invoice.cashDiscountPercent);
    String money(double v) => '\$${v.toStringAsFixed(2)}';
    return AlertDialog(
      title: Text('Mark ${invoice.invoiceNumber} paid'),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('How did they pay?'),
              RadioGroup<String>(
                groupValue: _method,
                onChanged: (value) => setState(() => _method = value!),
                child: Column(children: [
                  for (final entry in CashDiscount.methodLabels.entries)
                    RadioListTile<String>(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: entry.key,
                      title: Text(entry.value),
                      subtitle: discounted
                          ? Text(money(
                                  CashDiscount.amountDue(invoice, entry.key)) +
                              (entry.key == CashDiscount.card
                                  ? ' (regular price)'
                                  : ' (cash price)'))
                          : null,
                    ),
                ]),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel')),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_method),
          child: Text(
              'Mark paid · ${money(CashDiscount.amountDue(invoice, _method))}'),
        ),
      ],
    );
  }
}
