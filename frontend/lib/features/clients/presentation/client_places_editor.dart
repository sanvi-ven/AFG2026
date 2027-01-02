import 'package:flutter/material.dart';

import '../../../core/services/address_autocomplete_service.dart';
import '../../../models/client_profile.dart';
import '../../../models/client_property.dart';
import '../../../shared/widgets/app_selection.dart';

class _TenantFields {
  _TenantFields([PropertyTenant tenant = const PropertyTenant()])
      : name = TextEditingController(text: tenant.name),
        phone = TextEditingController(text: tenant.phone),
        email = TextEditingController(text: tenant.email);

  final TextEditingController name;
  final TextEditingController phone;
  final TextEditingController email;

  PropertyTenant? get value {
    final tenant = PropertyTenant(
        name: name.text.trim(),
        phone: phone.text.trim(),
        email: email.text.trim());
    return tenant.name.isEmpty && tenant.phone.isEmpty && tenant.email.isEmpty
        ? null
        : tenant;
  }

  void dispose() {
    name.dispose();
    phone.dispose();
    email.dispose();
  }
}

class _PropertyFields {
  _PropertyFields(ClientProperty property)
      : id = property.id,
        name = TextEditingController(text: property.name),
        address = TextEditingController(text: property.address),
        tenants = [for (final t in property.tenants) _TenantFields(t)];

  final String id;
  final TextEditingController name;
  final TextEditingController address;
  final List<_TenantFields> tenants;

  bool get isBlank =>
      address.text.trim().isEmpty &&
      name.text.trim().isEmpty &&
      tenants.every((t) => t.value == null);

  void dispose() {
    name.dispose();
    address.dispose();
    for (final tenant in tenants) {
      tenant.dispose();
    }
  }
}

/// the form state behind [ClientPlacesEditor]
class ClientPlacesController {
  ClientPlacesController([ClientProfile? client, String initialAddress = '']) {
    final existing = client?.allProperties ?? const <ClientProperty>[];
    for (final property in existing.isEmpty
        ? [ClientProperty(id: ClientProperty.mainId, address: initialAddress)]
        : existing) {
      _properties.add(_PropertyFields(property));
    }
    separateBilling = client?.hasSeparateBilling ?? false;
    billingName.text = client?.billingName ?? '';
    billingAddress.text = client?.billingAddress ?? '';
  }

  final List<_PropertyFields> _properties = [];
  final billingName = TextEditingController();
  final billingAddress = TextEditingController();
  bool separateBilling = false;

  /// null when it's fine to save
  String? validate({bool requireAddress = false}) {
    for (final property in _properties) {
      if (property.address.text.trim().isEmpty && !property.isBlank) {
        return 'Every property needs an address.';
      }
    }
    if (separateBilling &&
        billingName.text.trim().isEmpty &&
        billingAddress.text.trim().isEmpty) {
      return 'Enter the billing name or address, or turn that switch off.';
    }
    if (requireAddress && properties.isEmpty && resolvedBillingAddress.isEmpty) {
      return 'Enter a property address or a billing address.';
    }
    return null;
  }

  List<ClientProperty> get properties => [
        for (final p in _properties)
          if (p.address.text.trim().isNotEmpty)
            ClientProperty(
              id: p.id,
              name: p.name.text.trim(),
              address: p.address.text.trim(),
              tenants: [
                for (final t in p.tenants)
                  if (t.value != null) t.value!,
              ],
            ),
      ];

  String get resolvedBillingName =>
      separateBilling ? billingName.text.trim() : '';
  String get resolvedBillingAddress =>
      separateBilling ? billingAddress.text.trim() : '';

  void dispose() {
    for (final property in _properties) {
      property.dispose();
    }
    billingName.dispose();
    billingAddress.dispose();
  }
}

/// a client's properties (each with its tenants) and where they're billed,
/// used by both the New Client and the edit dialog
class ClientPlacesEditor extends StatefulWidget {
  const ClientPlacesEditor({required this.controller, super.key});

  final ClientPlacesController controller;

  @override
  State<ClientPlacesEditor> createState() => _ClientPlacesEditorState();
}

class _ClientPlacesEditorState extends State<ClientPlacesEditor> {
  ClientPlacesController get _c => widget.controller;

  void _addProperty() => setState(() => _c._properties.add(_PropertyFields(
      ClientProperty(
          id: 'p${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}',
          address: ''))));

  Future<void> _removeProperty(_PropertyFields property) async {
    if (!property.isBlank) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Remove this property?'),
          content: Text(
              '${property.address.text.trim()}\n\nEstimates, invoices and jobs already made for it keep their address.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Remove')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _c._properties.remove(property));
    WidgetsBinding.instance.addPostFrameCallback((_) => property.dispose());
  }

  Widget _tenant(_PropertyFields property, _TenantFields tenant) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                children: [
                  TextField(
                    controller: tenant.name,
                    decoration: const InputDecoration(labelText: 'Tenant name'),
                    textCapitalization: TextCapitalization.words,
                  ),
                  Row(children: [
                    Expanded(
                      child: TextField(
                        controller: tenant.phone,
                        decoration: const InputDecoration(labelText: 'Phone'),
                        keyboardType: TextInputType.phone,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: tenant.email,
                        decoration: const InputDecoration(labelText: 'Email'),
                        keyboardType: TextInputType.emailAddress,
                      ),
                    ),
                  ]),
                ],
              ),
            ),
            IconButton(
              tooltip: 'Remove tenant',
              icon: const Icon(Icons.close),
              onPressed: () {
                setState(() => property.tenants.remove(tenant));
                WidgetsBinding.instance
                    .addPostFrameCallback((_) => tenant.dispose());
              },
            ),
          ],
        ),
      );

  Widget _property(int index) {
    final property = _c._properties[index];
    final several = _c._properties.length > 1;
    return Container(
      key: ObjectKey(property),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Expanded(
              child: AddressField(
                controller: property.address,
                label: several ? 'Property ${index + 1} address' : 'Property address',
              ),
            ),
            if (several)
              IconButton(
                tooltip: 'Remove property',
                icon: const Icon(Icons.delete_outline),
                onPressed: () => _removeProperty(property),
              ),
          ]),
          if (several)
            TextField(
              controller: property.name,
              decoration: const InputDecoration(
                  labelText: 'Nickname (optional, only you see it)'),
            ),
          for (final tenant in property.tenants) _tenant(property, tenant),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () =>
                  setState(() => property.tenants.add(_TenantFields())),
              icon: const Icon(Icons.person_add_alt_outlined, size: 18),
              label: const Text('Add tenant'),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < _c._properties.length; i++) _property(i),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            onPressed: _addProperty,
            icon: const Icon(Icons.add_home_outlined),
            label: const Text('Add another property'),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _c.separateBilling,
          onChanged: (value) => setState(() => _c.separateBilling = value),
          title: const Text('Bill to a different address'),
          subtitle: const Text(
              'For a landlord, contractor or anyone who doesn\'t live there.'),
        ),
        if (_c.separateBilling) ...[
          AddressField(
              controller: _c.billingAddress, label: 'Billing address'),
          TextField(
            controller: _c.billingName,
            decoration: const InputDecoration(
              labelText: 'Bill to (optional)',
              helperText: 'A company name. Blank = the client\'s own name.',
            ),
            textCapitalization: TextCapitalization.words,
          ),
        ],
      ],
    );
  }
}

/// an address box with suggestions as you type
class AddressField extends StatefulWidget {
  const AddressField({required this.controller, required this.label, super.key});

  final TextEditingController controller;
  final String label;

  @override
  State<AddressField> createState() => _AddressFieldState();
}

class _AddressFieldState extends State<AddressField> {
  List<String> _suggestions = const [];

  Future<void> _onChanged(String value) async {
    final query = value.trim();
    var found = const <String>[];
    if (query.length >= 3) {
      try {
        found = await AddressAutocompleteService.search(query);
      } catch (_) {
        // suggestions are a convenience; typing the address still works
      }
    }
    // a slower, older search mustn't replace newer results
    if (!mounted || widget.controller.text.trim() != query) return;
    setState(() => _suggestions = found);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        TextField(
          controller: widget.controller,
          decoration: InputDecoration(labelText: widget.label),
          onChanged: _onChanged,
        ),
        for (final suggestion in _suggestions.take(4))
          ListTile(
            dense: true,
            title: Text(suggestion),
            onTap: () {
              widget.controller.text = suggestion;
              setState(() => _suggestions = const []);
            },
          ),
      ],
    );
  }
}
