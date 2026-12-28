import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/client_profile.dart';
import '../../models/client_property.dart';
import '../../models/invoice.dart';

/// [PropertyDropdown]'s value for "each line has its own property"
const severalProperties = '*';

/// which of the client's properties something is for. Shows nothing for a
/// client with only one.
class PropertyDropdown extends StatelessWidget {
  const PropertyDropdown({
    required this.options,
    required this.value,
    required this.onChanged,
    this.allowSeveral = false,
    this.label = 'Property',
    super.key,
  });

  final List<ClientProperty> options;
  final String? value;
  final ValueChanged<String?> onChanged;
  final bool allowSeveral;
  final String label;

  /// the client's properties, plus any [used] on the document that they've
  /// since removed from the client
  static List<ClientProperty> optionsFor(ClientProfile? client,
      [Iterable<PropertyRef?> used = const []]) {
    final options = [...?client?.allProperties];
    for (final ref in used) {
      if (ref != null && !options.any((o) => o.id == ref.id)) {
        options.add(ClientProperty(id: ref.id, address: ref.address));
      }
    }
    return options;
  }

  @override
  Widget build(BuildContext context) {
    if (options.length < 2) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: DropdownButtonFormField<String>(
        // rebuilt when the choice changes from outside (another client)
        key: ValueKey('$value|${options.map((o) => o.id).join(',')}'),
        initialValue: options.any((o) => o.id == value) ||
                (allowSeveral && value == severalProperties)
            ? value
            : null,
        isExpanded: true,
        decoration: InputDecoration(
            labelText: label, border: const OutlineInputBorder()),
        items: [
          for (final option in options)
            DropdownMenuItem(
                value: option.id,
                child: Text(option.label, overflow: TextOverflow.ellipsis)),
          if (allowSeveral)
            const DropdownMenuItem(
                value: severalProperties,
                child: Text('Several (pick one for each line)')),
        ],
        onChanged: onChanged,
      ),
    );
  }
}

/// an estimate's or invoice's line items on a card: plain, or grouped under
/// each property's address with a subtotal
class LineItemsList extends StatelessWidget {
  const LineItemsList({required this.services, super.key});

  final List<InvoiceServiceItem> services;

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    Widget line(InvoiceServiceItem item) => Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Expanded(child: Text(item.name)),
                Text(item.priceLabel),
              ]),
              if (item.description.isNotEmpty)
                Text(item.description, style: small),
              if (item.isPerUnit)
                Text(
                  '${item.quantity} ${item.unit?.isEmpty ?? true ? 'unit(s)' : item.unit} × \$${item.unitPrice!.toStringAsFixed(2)}',
                  style: small,
                ),
            ],
          ),
        );
    if (!PropertySplit.hasSeveral(services)) {
      return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [for (final item in services) line(item)]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final group in PropertySplit.groups(services)) ...[
          Padding(
            padding: const EdgeInsets.only(top: 4, bottom: 4),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.place_outlined, size: 16),
                const SizedBox(width: 6),
                Expanded(
                    child: Text(group.label,
                        style: const TextStyle(fontWeight: FontWeight.w600))),
                if (group.property != null)
                  Text('\$${group.subtotal.toStringAsFixed(2)}',
                      style: const TextStyle(fontWeight: FontWeight.w600)),
              ],
            ),
          ),
          for (final item in group.lines)
            Padding(padding: const EdgeInsets.only(left: 22), child: line(item)),
        ],
      ],
    );
  }
}

/// the people living at a job's property, one tap to call. Shows nothing
/// when there are none.
class TenantContacts extends StatelessWidget {
  const TenantContacts({required this.tenants, super.key});

  final List<PropertyTenant> tenants;

  @override
  Widget build(BuildContext context) {
    if (tenants.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final tenant in tenants)
          Row(children: [
            const Icon(Icons.home_outlined, size: 16),
            const SizedBox(width: 6),
            Flexible(
              child: Text([
                'Tenant: ${tenant.name.isEmpty ? 'no name' : tenant.name}',
                if (tenant.phone.isEmpty && tenant.email.isNotEmpty) tenant.email,
              ].join(', ')),
            ),
            if (tenant.phone.isNotEmpty)
              TextButton(
                onPressed: () => launchUrl(Uri(
                    scheme: 'tel',
                    path: tenant.phone.replaceAll(RegExp(r'[^0-9+]'), ''))),
                child: Text(tenant.phone),
              ),
          ]),
      ],
    );
  }
}
