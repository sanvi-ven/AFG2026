part of 'estimates_page.dart';

/// Owner: "New Invoice" for work that never had an estimate (contract work
/// and the like). Opened from the Invoices page. Creates the invoice plus an
/// already-approved, already-converted backing estimate in one go
/// (EstimateService.createDirectInvoice), so the number follows the shared
/// sequence and everything that expects an estimate behind an invoice keeps
/// working. Returns the new invoice id, or null if cancelled.
Future<String?> showDirectInvoiceDialog(BuildContext context) {
  return showAppDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _DirectInvoiceDialog(),
  );
}

class _DirectInvoiceDialog extends StatefulWidget {
  const _DirectInvoiceDialog();

  @override
  State<_DirectInvoiceDialog> createState() => _DirectInvoiceDialogState();
}

class _DirectInvoiceDialogState extends State<_DirectInvoiceDialog> {
  final _clientController = TextEditingController();
  final _notesController = TextEditingController();
  final _termsController = TextEditingController();
  final _discount = _DiscountController();
  final List<_ServiceRowController> _rows = [_ServiceRowController()];
  StreamSubscription<List<ClientProfile>>? _clientsSub;
  List<ClientProfile> _knownClients = const [];
  List<ClientProfile> _suggestions = const [];
  ClientProfile? _client;
  final _place = _PropertyChoice();
  String _nextNumber = '';
  bool _notifyClient = false; // starts ticked if automatic sending is on
  bool _isSaving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _clientsSub = ClientProfileService.watchAllProfiles().listen((profiles) {
      if (mounted) setState(() => _knownClients = profiles);
    });
    OwnerSettingsService.autoSendInvoicesNow().then((on) {
      if (mounted && on) setState(() => _notifyClient = true);
    });
    EstimateService.peekNextEstimateNumber().then((number) {
      if (mounted) {
        setState(() => _nextNumber = Invoice.numberFromEstimate(number));
      }
    });
  }

  @override
  void dispose() {
    _clientsSub?.cancel();
    _clientController.dispose();
    _notesController.dispose();
    _termsController.dispose();
    _discount.dispose();
    for (final row in _rows) {
      row.dispose();
    }
    super.dispose();
  }

  bool get _clientReachable {
    final client = _client;
    if (client == null) return false;
    final email = client.email.trim();
    return (client.smsOptIn && client.phoneNumber.trim().isNotEmpty) ||
        (email.isNotEmpty && !email.endsWith('@no-login.internal'));
  }

  void _onClientQuery(String value) {
    setState(() {
      if (_client != null && value.trim() != _client!.fullName) {
        _client = null;
        _place.reset(null, _rows);
      }
      _suggestions = value.trim().isEmpty
          ? const []
          : ClientProfileService.searchProfiles(
              profiles: _knownClients.where((p) => !p.archived).toList(),
              query: value,
              limit: 6,
            );
    });
  }

  void _pickClient(ClientProfile profile) {
    setState(() {
      _client = profile;
      _place.reset(profile, _rows);
      _clientController.text = profile.fullName;
      _suggestions = const [];
    });
  }

  Future<void> _newClient() async {
    final profile = await showQuickAddClientDialog(context);
    if (profile != null && mounted) _pickClient(profile);
  }

  Future<void> _submit() async {
    final client = _client;
    if (client == null) {
      setState(() => _error = 'Pick a client from the suggestions, or add a new one.');
      return;
    }
    final services = <InvoiceServiceItem>[];
    for (final row in _rows) {
      if (row.isBlank && _rows.length > 1) continue;
      final item = row.toServiceItem();
      if (item == null) {
        setState(() => _error = 'Each line needs a name and a price (0 or more).');
        return;
      }
      services.add(item);
    }
    if (services.isEmpty) {
      setState(() => _error = 'Add at least one line item.');
      return;
    }
    final discountError =
        _discount.validate(_discountCap(services: services));
    if (discountError != null) {
      setState(() => _error = discountError);
      return;
    }

    final placed = _place.apply(services,
        allowSeveral: true, onError: (error) => setState(() => _error = error));
    if (placed == null) return;

    setState(() {
      _isSaving = true;
      _error = null;
    });
    try {
      final invoiceId = await EstimateService.createDirectInvoice(
        clientId: client.signupId,
        services: placed.lines,
        property: placed.property,
        notes: _notesController.text,
        terms: _termsController.text,
        discount: _discount.discount,
        notifyClient: _notifyClient && _clientReachable,
      );
      if (mounted) Navigator.of(context).pop(invoiceId);
    } catch (error) {
      if (mounted) {
        setState(() {
          _isSaving = false;
          _error = error.toString().replaceFirst('Exception: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(_nextNumber.isEmpty ? 'New Invoice' : 'New Invoice ($_nextNumber)'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: StreamBuilder<List<CommonService>>(
            stream: ServiceCatalogService.watchAllServices(),
            builder: (context, snapshot) {
              final catalog = snapshot.data ?? const <CommonService>[];
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'For work that didn\'t start as an estimate. An approved '
                    'estimate is filed behind it automatically, so the number '
                    'stays in sequence. The client can see the invoice right away.',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _clientController,
                          onChanged: _onClientQuery,
                          decoration: InputDecoration(
                            labelText: 'Client',
                            border: const OutlineInputBorder(),
                            suffixIcon: _client != null
                                ? const Icon(Icons.check_circle, color: Colors.green)
                                : null,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      TextButton.icon(
                        onPressed: _isSaving ? null : _newClient,
                        icon: const Icon(Icons.person_add_alt_1_outlined),
                        label: const Text('New client'),
                      ),
                    ],
                  ),
                  for (final profile in _suggestions)
                    ListTile(
                      dense: true,
                      title: Text(profile.fullName),
                      subtitle: Text([profile.phoneNumber, profile.placesSummary]
                          .where((s) => s.trim().isNotEmpty)
                          .join(' · ')),
                      onTap: () => _pickClient(profile),
                    ),
                  const SizedBox(height: 12),
                  PropertyDropdown(
                    options: _place.options,
                    value: _place.valueFor(allowSeveral: true),
                    allowSeveral: true,
                    onChanged: (value) =>
                        setState(() => _place.select(value, _rows)),
                  ),
                  _ServiceRowList(
                    rows: _rows,
                    properties: _place.lineOptions(allowSeveral: true),
                    catalog: catalog,
                    onRemove: (index) {
                      if (_rows.length == 1) return;
                      setState(() => _rows.removeAt(index).dispose());
                    },
                    onReorder: (oldIndex, newIndex) => setState(
                        () => _ServiceRowList.move(_rows, oldIndex, newIndex)),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: _isSaving
                          ? null
                          : () => setState(() => _rows.add(_place.newRow(_rows))),
                      icon: const Icon(Icons.add),
                      label: const Text('Add line'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _notesController,
                    maxLines: 3,
                    minLines: 2,
                    decoration: const InputDecoration(
                        labelText: 'Notes (optional, shown to the client)',
                        border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _termsController,
                    maxLines: 3,
                    minLines: 2,
                    decoration: const InputDecoration(
                        labelText: 'Terms (optional)',
                        border: OutlineInputBorder()),
                  ),
                  _DiscountEditor(controller: _discount),
                  const SizedBox(height: 12),
                  _LiveEstimateTotal(rows: _rows, discount: _discount),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _notifyClient && _clientReachable,
                    onChanged: _clientReachable
                        ? (value) => setState(() => _notifyClient = value ?? false)
                        : null,
                    title: const Text('Send the invoice to the client'),
                    subtitle: _client == null || _clientReachable
                        ? null
                        : const Text(
                            'Not available: no email on file, and no phone that\'s agreed to texts.'),
                  ),
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(_error!,
                          style: TextStyle(color: theme.colorScheme.error)),
                    ),
                ],
              );
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSaving ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _isSaving ? null : _submit,
          child: _isSaving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Create invoice'),
        ),
      ],
    );
  }
}
