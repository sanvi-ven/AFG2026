//made with help of chatgpt 4.0: create flutter page that shows list of estimates from firestore stream, how to add aprove/deny buttons for client, and convert to invoice button for owner

import 'dart:async';

import 'package:flutter/material.dart';
import '../../shared/widgets/cash_discount_note.dart';
import 'package:intl/intl.dart';

import '../../core/router/app_router.dart';
import '../../core/services/checklist_template_service.dart';
import '../../core/services/client_profile_service.dart';
import '../../core/services/comms_service.dart';
import '../../core/services/estimate_pdf_service.dart';
import '../../core/services/estimate_link_service.dart';
import '../../core/services/estimate_service.dart';
import '../../core/services/invoice_pdf_service.dart';
import '../../core/services/internal_note_service.dart';
import '../../core/services/invoice_service.dart';
import '../../core/services/mowing_service.dart';
import '../../core/services/linked_delete_service.dart';
import '../../core/services/owner_settings_service.dart';
import '../../core/services/request_service.dart';
import '../../core/services/scheduled_work_service.dart';
import '../../core/services/service_catalog_service.dart';
import '../../core/state/client_session.dart';
import '../../models/checklist_template.dart';
import '../../models/client_profile.dart';
import '../../models/client_property.dart';
import '../../models/common_service.dart';
import '../../models/estimate.dart';
import '../../models/estimate_template.dart';
import '../../models/fall_cleanup.dart';
import '../../models/internal_note.dart';
import '../../models/invoice.dart';
import '../../shared/utils/list_highlight_controller.dart';
import '../../shared/utils/stream_cache.dart';
import '../../shared/widgets/app_scaffold.dart';
import '../../shared/widgets/internal_notes_section.dart';
import '../../shared/widgets/linked_delete_dialog.dart';
import '../../shared/widgets/list_filter_bar.dart';
import '../../shared/widgets/list_search_field.dart';
import '../../shared/widgets/property_widgets.dart';
import '../../shared/widgets/sort_control.dart';
import '../clients/presentation/quick_add_client_dialog.dart';
import '../../models/mowing.dart';
import '../../models/property_quote.dart';
import 'presentation/fall_cleanup_widgets.dart';
import 'presentation/mowing_widgets.dart';
import 'presentation/property_forms.dart';
import 'presentation/quote_link_section.dart';
import '../../shared/widgets/app_selection.dart';

part 'direct_invoice_dialog.dart';

/// page for viewing and managing estimates with client approval and owner conversion flows
class EstimatesPage extends StatefulWidget {
  const EstimatesPage({
    required this.role,
    this.authToken,
    this.highlightId,
    this.initialClientId,
    this.initialNotes,
    this.convertRequestId,
    this.scheduleEstimateId,
    super.key,
  });

  final String role;
  final String? authToken;
  final String? highlightId;

  /// pre-select this client and pre-fill notes when arriving from a
  /// converted Request (see RequestsPage) — null for the normal create flow
  final String? initialClientId;
  final String? initialNotes;

  /// when set, the created estimate is linked back to this Request via
  /// RequestService.markConverted once submitted
  final String? convertRequestId;

  /// open the scheduling flow for this estimate once it loads, if it's
  /// approved and not scheduled yet (from a "client approved online"
  /// notification)
  final String? scheduleEstimateId;

  @override
  State<EstimatesPage> createState() => _EstimatesPageState();
}

class _EstimatesPageState extends State<EstimatesPage> {
  final _estimateNumberController = TextEditingController();
  final _clientIdController = TextEditingController();
  final _notesController = TextEditingController();
  final _termsController = TextEditingController();
  final _depositPercentController = TextEditingController();
  bool _requireDeposit = false;
  final _discount = _DiscountController();
  bool _notifyClientBySms = false;

  /// which estimate template the create form is using
  String _template = EstimateType.standard;
  final _fallCleanupForm = FallCleanupFormController();
  final _springCleanupForm =
      FallCleanupFormController(null, CleanupSeason.spring);

  /// the cleanup form for the picked template (fall or spring)
  FallCleanupFormController get _cleanupForm =>
      _template == EstimateType.springCleanup ? _springCleanupForm : _fallCleanupForm;
  final _mowingForm = MowingFormController();

  /// cleanup and mowing for a client with several properties: one form each
  final _propertyForms = PropertyForms();
  bool get _usesPropertyForms =>
      _template != EstimateType.standard && _place.options.length > 1;

  void _toggleProperty(String id, bool on) => setState(() {
        final before = _propertyForms.chosen(_place.options);
        _propertyForms.toggle(_place.options, id, on);
        // lines typed so far were for the one property that was picked
        if (before.length == 1) {
          for (final row in _serviceRows) {
            row.propertyId ??= before.first.id;
          }
        }
      });

  void _resetPlace(ClientProfile? client) {
    _place.reset(client, _serviceRows);
    _propertyForms.reset();
  }

  /// the fall cleanup default Terms last auto-filled, so switching back to
  /// the standard template only clears Terms the owner hasn't edited
  String? _autoFilledTerms;
  String? _invoicingSecondVisitId;
  final List<_ServiceRowController> _serviceRows = [_ServiceRowController()];
  StreamSubscription<List<CommonService>>? _catalogSub;
  List<CommonService> _knownCatalog = const [];
  bool _isSubmitting = false;
  String? _convertingEstimateId;
  String? _downloadingEstimateId;
  String? _schedulingEstimateId;
  String? _downloadingEstimatePdfId;
  String? _requestingChangesEstimateId;
  String? _revisingEstimateId;
  String? _editingEstimateId;
  String? _archivingEstimateId;
  String? _deletingEstimateId;
  String? _sendingDraftId;
  String? _movingBackEstimateId;
  Timer? _clientSearchDebounce;
  StreamSubscription<List<ClientProfile>>? _clientsSub;
  List<ClientProfile> _knownClients = const [];
  List<ClientProfile> _clientSuggestions = const [];
  ClientProfile? _selectedClient;
  final _place = _PropertyChoice();
  bool _isLoadingClientSuggestions = true;
  ListSortMode _sortMode = ListSortMode.newestFirst;

  /// the status filter's label (see ListStatus); null = all
  String? _status;
  final _listSearchController = TextEditingController();
  final _streams = StreamCache();
  String _listQuery = '';
  late final ListHighlightController _highlight =
      ListHighlightController(widget.highlightId);
  bool _appliedInitialClient = false;
  bool _openedInitialSchedule = false;

  @override
  void initState() {
    super.initState();
    if (widget.role == 'owner') {
      EstimateService.peekNextEstimateNumber().then((preview) {
        if (mounted && _estimateNumberController.text.trim().isEmpty) {
          setState(() => _estimateNumberController.text = preview);
        }
      });
    }
    if (widget.initialNotes != null) {
      _notesController.text = widget.initialNotes!;
    }
    if (widget.initialClientId != null) {
      _clientIdController.text = widget.initialClientId!;
    }
    // catalog and the full client directory only feed the owner's estimate
    // composer (client picker, service picker) — a client session's list of
    // its own estimates never uses either, and doesn't have access to read
    // them once Firestore rules are scoped by role.
    if (widget.role == 'owner') {
      _catalogSub = ServiceCatalogService.watchAllServices().listen((services) {
        if (!mounted) return;
        setState(() => _knownCatalog = services);
      });
      _clientsSub = ClientProfileService.watchAllProfiles().listen((profiles) {
        if (!mounted) {
          return;
        }

        final selectedId = _selectedClient?.signupId;
        final query = _clientIdController.text.trim();
        setState(() {
          _knownClients = profiles;
          _isLoadingClientSuggestions = false;

          if (selectedId != null &&
              !profiles.any((profile) => profile.signupId == selectedId)) {
            _selectedClient = null;
          }

          _clientSuggestions = ClientProfileService.searchProfiles(
            profiles: profiles.where((profile) => !profile.archived).toList(),
            query: query,
            limit: 8,
          );

          if (!_appliedInitialClient && widget.initialClientId != null) {
            _appliedInitialClient = true;
            final match = profiles
                .where((profile) => profile.signupId == widget.initialClientId)
                .toList();
            if (match.isNotEmpty) {
              _selectedClient = match.first;
              _resetPlace(match.first);
              _clientSuggestions = const [];
            }
          }
        });
      });
    } else if (widget.role == 'client') {
      // sort-by-client display-name lookup only ever needs to resolve the
      // signed-in client's own name — no directory subscription needed.
      final ownProfile = ClientSession.profile.value;
      if (ownProfile != null) {
        _knownClients = [ownProfile];
      }
      _isLoadingClientSuggestions = false;
    }
  }

  @override
  void dispose() {
    _listSearchController.dispose();
    _clientSearchDebounce?.cancel();
    _clientsSub?.cancel();
    _catalogSub?.cancel();
    _estimateNumberController.dispose();
    _clientIdController.dispose();
    _notesController.dispose();
    _termsController.dispose();
    _depositPercentController.dispose();
    _discount.dispose();
    _fallCleanupForm.dispose();
    _springCleanupForm.dispose();
    _mowingForm.dispose();
    _propertyForms.reset();
    for (final row in _serviceRows) {
      row.dispose();
    }
    super.dispose();
  }

  bool get _isCleanupTemplate => EstimateType.isCleanup(_template);

  /// switching to Fall Cleanup fills in its default Terms (from the Fall
  /// Cleanup Policy) when Terms is empty; switching back clears them again
  /// unless the owner has since edited them
  Future<void> _onTemplateChanged(String template) async {
    setState(() => _template = template);
    if (_autoFilledTerms != null &&
        _termsController.text.trim() == _autoFilledTerms!.trim()) {
      _termsController.clear();
      _autoFilledTerms = null;
    }
    if (template != EstimateType.standard) await _fillFallCleanupTerms();
  }

  /// the template's default Terms (Fall Cleanup or Mowing policy wording)
  Future<void> _fillFallCleanupTerms() async {
    if (_termsController.text.trim().isNotEmpty) return;
    var companyName = '';
    try {
      companyName = (await OwnerSettingsService.fetch()).companyName;
    } catch (_) {
      // fall back to the generic wording
    }
    final template = _template;
    if (!mounted || template == EstimateType.standard) return;
    if (_termsController.text.trim().isNotEmpty) return;
    final terms = template == EstimateType.mowing
        ? MowingCatalog.defaultTerms(companyName)
        : (CleanupSeason.forType(template) ?? CleanupSeason.fall)
            .defaultTerms(companyName);
    _autoFilledTerms = terms;
    _termsController.text = terms;
  }

  ///https://api.flutter.dev/flutter/widgets/TextEditingController-class.html
  void _addServiceRow() {
    setState(() {
      _serviceRows.add(_place.newRow(_serviceRows));
    });
  }

  void _removeServiceRow(int index) {
    if (_serviceRows.length == 1) {
      return;
    }
    setState(() {
      final row = _serviceRows.removeAt(index);
      row.dispose();
    });
  }

  void _onClientSearchChanged(String value) {
    _clientSearchDebounce?.cancel();

    if (_selectedClient != null && value.trim() != _selectedClient!.signupId) {
      setState(() {
        _selectedClient = null;
        _resetPlace(null);
      });
    }

    final query = value.trim();
    if (query.isEmpty) {
      setState(() {
        _clientSuggestions = const [];
      });
      return;
    }

    _clientSearchDebounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) {
        return;
      }
      setState(() {
        _clientSuggestions = ClientProfileService.searchProfiles(
          profiles:
              _knownClients.where((profile) => !profile.archived).toList(),
          query: query,
          limit: 8,
        );
      });
    });
  }

  void _pickClientSuggestion(ClientProfile profile) {
    _clientIdController.text = profile.signupId;
    setState(() {
      _selectedClient = profile;
      _resetPlace(profile);
      _clientSuggestions = const [];
    });
  }

  Future<void> _openQuickAddClient() async {
    // when converting a Request into an estimate, carry its name/phone and
    // — importantly — its SMS opt-in (captured pre-auth on the request
    // form) forward into the new ClientProfile, so that consent doesn't
    // silently evaporate the moment a lead becomes a real client record.
    var initialFirstName = '';
    var initialLastName = '';
    var initialPhone = '';
    var initialAddress = '';
    var initialEmail = '';
    var initialSmsOptIn = false;
    final convertRequestId = widget.convertRequestId;
    if (convertRequestId != null) {
      final sourceRequest = await RequestService.fetchById(convertRequestId);
      if (sourceRequest != null) {
        final nameParts = sourceRequest.name.trim().split(RegExp(r'\s+'));
        initialFirstName = nameParts.isNotEmpty ? nameParts.first : '';
        initialLastName =
            nameParts.length > 1 ? nameParts.sublist(1).join(' ') : '';
        initialPhone = sourceRequest.phone;
        initialAddress = sourceRequest.address;
        initialEmail = sourceRequest.email;
        initialSmsOptIn = sourceRequest.smsOptIn;
      }
    }
    if (!mounted) return;

    final profile = await showQuickAddClientDialog(
      context,
      initialFirstName: initialFirstName,
      initialLastName: initialLastName,
      initialPhone: initialPhone,
      initialAddress: initialAddress,
      initialEmail: initialEmail,
      initialSmsOptIn: initialSmsOptIn,
    );
    if (profile == null || !mounted) return;
    if (convertRequestId != null) {
      // the call notes on the lead follow them onto the new client
      try {
        await InternalNoteService.copyToClient(
            requestId: convertRequestId, clientId: profile.signupId);
      } catch (_) {}
      if (!mounted) return;
    }
    _clientIdController.text = profile.signupId;
    setState(() {
      _selectedClient = profile;
      _resetPlace(profile);
      _clientSuggestions = const [];
    });
  }

  void _viewInAppointments(Estimate estimate) {
    final workId = estimate.scheduledWorkId;
    if (workId == null || workId.isEmpty) return;
    Navigator.pushNamed(
      context,
      AppRouter.appointments,
      arguments: {
        'role': widget.role,
        'authToken': widget.authToken,
        'highlightId': workId
      },
    );
  }

  Future<void> _approveByOwner(Estimate estimate) async {
    // a fall cleanup approval records which package/disposal/extras the
    // client chose, so the policy's confirmation fields fill in
    FallCleanupSelection? selection;
    if (estimate.isCleanup) {
      selection = await showFallCleanupSelectionDialog(
        context,
        details: estimate.fallCleanup!,
        confirmLabel: 'Next',
      );
      if (selection == null || !mounted) return;
    }
    MowingDetails? mowing;
    if (estimate.isMowing) {
      final picked = await showMowingSelectionDialog(
        context,
        details: estimate.mowing!,
        confirmLabel: 'Next',
      );
      if (picked == null || !mounted) return;
      mowing = estimate.mowing!.copyWith(selection: picked);
    }

    final result = await showAppDialog<_OwnerApprovalResult>(
      context: context,
      builder: (_) => const _OwnerApprovalDialog(),
    );
    if (result == null) return;

    try {
      await EstimateService.approveByOwner(
        estimateId: estimate.id,
        method: result.method,
        note: result.note,
        fallCleanupSelection: selection,
        cleanupSeason: estimate.fallCleanup?.season ?? CleanupSeason.fall,
        mowing: mowing,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Estimate approved on the client\'s behalf.')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to approve estimate: $error')),
      );
    }
  }

  /// client approval: a fall cleanup estimate first asks which package,
  /// disposal, and extras they want; a standard one approves as-is
  Future<void> _approveAsClient(Estimate estimate) async {
    if (estimate.isMowing) {
      final picked = await showMowingSelectionDialog(
        context,
        details: estimate.mowing!,
        confirmLabel: 'Approve',
      );
      if (picked == null || !mounted) return;
      try {
        await EstimateService.approveMowing(
            estimateId: estimate.id, selection: picked);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Mowing approved. Thank you!')),
        );
      } catch (error) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to approve estimate: $error')),
        );
      }
      return;
    }
    if (!estimate.isCleanup) {
      await _setEstimateStatus(estimate.id, InvoiceStatus.approved);
      return;
    }
    final selection = await showFallCleanupSelectionDialog(
      context,
      details: estimate.fallCleanup!,
      confirmLabel: 'Approve',
    );
    if (selection == null || !mounted) return;
    try {
      await EstimateService.approveFallCleanup(
          estimateId: estimate.id,
          selection: selection,
          season: estimate.fallCleanup!.season);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Estimate approved. Thank you!')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to approve estimate: $error')),
      );
    }
  }

  Future<void> _submitEstimate() async {
    final clientId = _clientIdController.text.trim();

    if (clientId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Client ID is required.')),
      );
      return;
    }

    final isCleanup = _isCleanupTemplate;
    final isMowing = _template == EstimateType.mowing;
    final services = <InvoiceServiceItem>[];
    for (final row in _serviceRows) {
      // Additional Work (fall cleanup) / One-Time Work (mowing) is optional
      if ((isCleanup || isMowing) && row.isBlank) continue;
      final item = row.toServiceItem();
      if (item == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(isCleanup || isMowing
                  ? 'Each additional work row needs a name and a price (0 or more).'
                  : 'Each service needs a name and a price (0 or more).')),
        );
        return;
      }
      services.add(item);
    }

    void showError(String error) => ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(error)));

    // one entry, or one per ticked property
    final quotes = <PropertyQuote>[];
    final places = _usesPropertyForms
        ? _propertyForms.chosen(_place.options)
        : const <ClientProperty>[];
    if (places.length > 1) {
      for (final item in services) {
        if (!places.any((p) => p.id == item.property?.id)) {
          showError('Pick a property for "${item.name}".');
          return;
        }
      }
    }
    for (final place in places.isEmpty ? <ClientProperty?>[null] : places) {
      void fail(String error) =>
          showError(places.length > 1 ? '${place!.address}: $error' : error);
      final lines = places.length > 1
          ? [
              for (final item in services)
                if (item.property?.id == place!.id) item.withProperty(null),
            ]
          : services;
      FallCleanupDetails? fallCleanup;
      MowingDetails? mowing;
      EstimateDiscount? discount;
      if (isCleanup) {
        fallCleanup = (place == null
                ? _cleanupForm
                : _propertyForms.cleanup(place.id, _cleanupForm))
            .toDetails(onError: fail);
        if (fallCleanup == null) return;
      }
      if (isMowing) {
        mowing = (place == null
                ? _mowingForm
                : _propertyForms.mowing(place.id, _mowingForm))
            .toDetails(onError: fail);
        if (mowing == null) return;
      } else {
        final discountError = _discount
            .validate(_discountCap(services: lines, fallCleanup: fallCleanup));
        if (discountError != null) {
          fail(discountError);
          return;
        }
        discount = _discount.discount;
      }
      quotes.add(PropertyQuote(
          property: place?.ref,
          services: lines,
          fallCleanup: fallCleanup,
          mowing: mowing,
          discount: discount));
    }

    setState(() => _isSubmitting = true);
    try {
      final existingClient =
          await ClientProfileService.fetchBySignupId(clientId);
      if (existingClient == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
                content: Text('Select a valid client from suggestions.')),
          );
        }
        return;
      }
      _place.client = existingClient;
      final List<Estimate> group;
      final String estimateNumber;
      final String newEstimateId;
      final PropertyQuote(:fallCleanup, :mowing, :discount) = quotes.first;
      if (quotes.length > 1) {
        group = await EstimateService.createGroup(
          clientId: clientId,
          quotes: quotes,
          notes: _notesController.text.trim(),
          terms: _termsController.text.trim(),
        );
        estimateNumber = group.map((e) => e.estimateNumber).join(', ');
        newEstimateId = group.first.id;
      } else {
        group = const [];
        final placed = _place.apply(
          services,
          allowSeveral: !isCleanup && !isMowing,
          onError: showError,
        );
        if (placed == null) return;

        // Always advance the counter once per estimate created, regardless of
        // whether the owner overrode the suggested number below.
        final consumedNumber =
            await EstimateService.consumeNextEstimateNumber();
        estimateNumber = _estimateNumberController.text.trim().isEmpty
            ? consumedNumber
            : _estimateNumberController.text.trim();

        newEstimateId = await EstimateService.createEstimate(
          estimateNumber: estimateNumber,
          clientId: clientId,
          services: placed.lines,
          property: quotes.first.property ?? placed.property,
          notes: _notesController.text.trim(),
          terms: _termsController.text.trim(),
          depositPercent: _requireDeposit && !isCleanup && !isMowing
              ? double.tryParse(_depositPercentController.text.trim())
              : null,
          fallCleanup: fallCleanup,
          discount: discount,
          mowing: mowing,
        );
      }
      if (widget.convertRequestId != null) {
        await RequestService.markConverted(
            requestId: widget.convertRequestId!, estimateId: newEstimateId);
      }
      if (!mounted) {
        return;
      }

      // ?: not attempted (box unchecked), true: sent, false: attempted but failed/no phone on file
      bool? smsResult;
      if (_notifyClientBySms) {
        smsResult = await _sendEstimateReadySms(
          client: existingClient,
          estimateNumber: estimateNumber,
          several: group.isNotEmpty,
          // a fall cleanup sent as a menu (no package picked yet), or with
          // an Upon Request item picked, has no single total to quote
          // a mowing total is per mow, not a quote total: leave it out
          total: mowing != null || group.isNotEmpty
              ? null
              : fallCleanup == null
              ? () {
                  final subtotal =
                      services.fold<double>(0, (sum, item) => sum + item.price);
                  return subtotal - (discount?.amountFor(subtotal) ?? 0);
                }()
              : fallCleanup.hasPackage && !fallCleanup.hasUponRequestSelected
                  ? () {
                      final known = fallCleanup.knownTotal(services);
                      return known - (discount?.amountFor(known) ?? 0);
                    }()
                  : null,
        );
      }

      final nextPreview = await EstimateService.peekNextEstimateNumber();
      _clientIdController.clear();
      _notesController.clear();
      _termsController.clear();
      _depositPercentController.clear();
      _requireDeposit = false;
      _discount.reset();
      _notifyClientBySms = false;
      _autoFilledTerms = null;
      _fallCleanupForm.reset();
      _springCleanupForm.reset();
      _mowingForm.reset();
      for (final row in _serviceRows) {
        row.dispose();
      }
      _serviceRows
        ..clear()
        ..add(_ServiceRowController());
      if (!mounted) {
        return;
      }
      setState(() {
        _estimateNumberController.text = nextPreview;
        _selectedClient = null;
        _resetPlace(null);
        _clientSuggestions = const [];
      });
      if (isCleanup || isMowing) await _fillFallCleanupTerms();
      if (!mounted) return;

      final message = switch (smsResult) {
        null => group.isEmpty
            ? 'Estimate sent to client.'
            : '${group.length} estimates made ($estimateNumber).',
        true => 'Estimate sent to client. Text notification sent.',
        false => 'Estimate sent to client. Text notification failed to send.',
      };
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(message)),
      );
      // the point of quoting them together: one link for all of them
      if (group.isNotEmpty) {
        await showQuoteSendDialog(context, estimate: group.first);
      }
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to create estimate: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _isSubmitting = false);
      }
    }
  }

  /// texts the client that a new estimate is ready, mirroring the business-name
  /// lead-in + STOP opt-out format registered with Twilio's A2P campaign for
  /// this app's other transactional SMS (see reminder_check_service.dart).
  /// Returns true if the send succeeded, false if it was attempted but failed,
  /// the client has no phone number on file, or the client hasn't opted in
  /// to SMS reminders.
  Future<bool> _sendEstimateReadySms({
    required ClientProfile client,
    required String estimateNumber,
    required double? total,
    bool several = false,
  }) async {
    final phone = client.phoneNumber.trim();
    if (phone.isEmpty || !client.smsOptIn) return false;

    final ownerSettings = await OwnerSettingsService.fetch();
    final businessName = ownerSettings.companyName.trim().isEmpty
        ? 'Your service provider'
        : ownerSettings.companyName.trim();

    return CommsService.sendSms(
      to: phone,
      body: '$businessName: ${several ? 'New estimates' : 'A new estimate'} ($estimateNumber)'
          '${total == null ? '' : ' for \$${total.toStringAsFixed(2)}'} '
          '${several ? 'are' : 'is'} ready for your review. '
          'Log in to your account to view ${several ? 'them' : 'it'}. Reply STOP to opt out.',
    );
  }

  /// the latest estimates list, for finding the ones quoted together
  List<Estimate> _allEstimates = const [];

  /// everything the client got together with this one (several properties),
  /// itself included, by number
  List<Estimate> _quotedTogether(Estimate estimate) => estimate.groupId == null
      ? [estimate]
      : (_allEstimates
          .where((e) =>
              e.id == estimate.id ||
              e.groupId == estimate.groupId &&
                  e.clientId == estimate.clientId &&
                  !e.isArchived &&
                  !e.isDraft &&
                  !e.isDenied)
          .toList()
        ..sort((a, b) => a.estimateNumber.compareTo(b.estimateNumber)));

  String _placeOf(Estimate e) =>
      e.property?.address ??
      ClientProfileService.findIn(_knownClients, e.clientId)?.address ??
      e.estimateNumber;

  /// approved together and still to be put on the schedule, besides this one
  List<Estimate> _alsoToSchedule(Estimate estimate) => [
        for (final e in _quotedTogether(estimate))
          if (e.id != estimate.id &&
              e.type == estimate.type &&
              e.isApproved &&
              !e.isScheduled &&
              !e.convertedToInvoice &&
              (!e.isMowing || e.mowing!.hasFrequency))
            e,
      ];

  /// the send window for an estimate that's ready but hasn't gone out: the
  /// client only hears about it from here
  Future<void> _offerQuoteLink(String estimateId) async {
    final estimate = await EstimateService.fetchById(estimateId);
    if (estimate == null || !mounted) return;
    // a link that no longer covers this is replaced when it's sent
    await showQuoteSendDialog(context, estimate: estimate);
  }

  Future<void> _downloadEstimatePdf(Estimate estimate) async {
    setState(() => _downloadingEstimatePdfId = estimate.id);
    try {
      final savedPath = await EstimatePdfService.generateAndDownloadEstimatePdf(
          estimate: estimate, group: _quotedTogether(estimate));
      if (!mounted) return;
      final message = savedPath == null
          ? 'Estimate PDF downloaded.'
          : 'Estimate PDF saved: $savedPath';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to download estimate PDF: $error')),
      );
    } finally {
      if (mounted) setState(() => _downloadingEstimatePdfId = null);
    }
  }

  Future<void> _requestEstimateChanges(Estimate estimate) async {
    final message = await showAppDialog<String>(
      context: context,
      builder: (_) => const _RequestEstimateChangesDialog(),
    );
    if (message == null) {
      return;
    }

    setState(() => _requestingChangesEstimateId = estimate.id);
    try {
      await EstimateService.requestChanges(
        estimateId: estimate.id,
        message: message,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Change request sent to owner.')),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to request changes: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _requestingChangesEstimateId = null);
      }
    }
  }

  Future<void> _reviseAndResendEstimate(Estimate estimate) async {
    final revised = await showAppDialog<_ReviseEstimateResult>(
      context: context,
      builder: (_) => _ReviseEstimateDialog(
        estimateNumber: estimate.estimateNumber,
        currentVersion: estimate.revisionNumber,
        initialServices: estimate.services,
        initialDiscount: estimate.discount,
        initialFallCleanup: estimate.fallCleanup,
        initialMowing: estimate.mowing,
        initialProperty: estimate.property,
        client: ClientProfileService.findIn(_knownClients, estimate.clientId),
      ),
    );
    if (revised == null) {
      return;
    }

    setState(() => _revisingEstimateId = estimate.id);
    try {
      await EstimateService.reviseAndResendEstimate(
        estimate: estimate,
        services: revised.services,
        property: revised.property,
        fallCleanup: revised.fallCleanup,
        discount: revised.mowing != null ? null : revised.discount,
        mowing: revised.mowing,
      );
      if (!mounted) {
        return;
      }
      final nextVersion = estimate.revisionNumber + 1;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(
                'Estimate revised to v$nextVersion. Send the client the new link.')),
      );
      await _offerQuoteLink(estimate.id);
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to revise estimate: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _revisingEstimateId = null);
      }
    }
  }

  Future<void> _editEstimate(Estimate estimate) async {
    final result = await showAppDialog<_EditEstimateResult>(
      context: context,
      builder: (_) => _EditPendingEstimateDialog(
        estimate: estimate,
        client: ClientProfileService.findIn(_knownClients, estimate.clientId),
      ),
    );
    if (result == null) {
      return;
    }

    setState(() => _editingEstimateId = estimate.id);
    try {
      await EstimateService.updateEstimate(
        estimateId: estimate.id,
        services: result.services,
        property: result.property,
        notes: result.notes,
        terms: result.terms,
        depositPercent: result.depositPercent,
        fallCleanup: result.fallCleanup,
        discount: result.discount,
        mowing: result.mowing,
      );
      if (!mounted) {
        return;
      }
      final link = await EstimateLinkService.watch(estimate.id).first;
      if (!mounted) return;
      // editing turns off the link they had
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(link == null
                ? 'Estimate updated.'
                : 'Estimate updated. The link you sent no longer shows it: '
                    'send the new one.')),
      );
      if (link != null) await _offerQuoteLink(estimate.id);
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to update estimate: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _editingEstimateId = null);
      }
    }
  }

  /// owner: open a draft in the editor in review mode, then either save it
  /// as a draft or send it to the client (the only way a draft reaches them)
  Future<void> _reviewDraft(Estimate draft, {bool inGroup = false}) async {
    final client = ClientProfileService.findIn(_knownClients, draft.clientId);
    final result = await showAppDialog<_EditEstimateResult>(
      context: context,
      builder: (_) => _EditPendingEstimateDialog(
        estimate: draft,
        client: client,
        reviewMode: true,
        inGroup: inGroup,
        clientName: ClientProfileService.displayNameFor(
            _knownClients, draft.clientId),
        clientCanReceiveSms:
            client != null && client.smsOptIn && client.phoneNumber.trim().isNotEmpty,
      ),
    );
    if (result == null || !mounted) return;

    setState(() => _sendingDraftId = draft.id);
    try {
      if (!result.send) {
        await EstimateService.updateEstimate(
          estimateId: draft.id,
          services: result.services,
          property: result.property,
          notes: result.notes,
          terms: result.terms,
          depositPercent: result.depositPercent,
          fallCleanup: result.fallCleanup,
          discount: result.discount,
          type: result.type,
          mowing: result.mowing,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('Draft saved. The client still can\'t see it.')));
        }
        return;
      }

      if (draft.isDirectInvoice) {
        await EstimateService.finalizeDirectInvoiceDraft(
          draft: draft,
          services: result.services,
          property: result.property,
          notes: result.notes,
          terms: result.terms,
          discount: result.discount,
          notifyClient: result.notifySms,
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content: Text(
                  '${Invoice.numberFromEstimate(draft.estimateNumber)} created'
                  '${result.notifySms ? ' and sent to the client' : '. Not sent yet'}.')));
        }
        return;
      }

      await EstimateService.sendDraft(
        draft: draft,
        type: result.type,
        services: result.services,
        property: result.property,
        notes: result.notes,
        terms: result.terms,
        depositPercent: result.depositPercent,
        fallCleanup: result.fallCleanup,
        discount: result.discount,
        mowing: result.mowing,
      );
      bool? smsResult;
      if (result.notifySms && client != null) {
        final fallCleanup = result.fallCleanup;
        final discount = result.discount;
        smsResult = await _sendEstimateReadySms(
          client: client,
          estimateNumber: draft.estimateNumber,
          total: result.mowing != null
              ? null
              : fallCleanup == null
              ? () {
                  final subtotal = result.services
                      .fold<double>(0, (sum, item) => sum + item.price);
                  return subtotal - (discount?.amountFor(subtotal) ?? 0);
                }()
              : fallCleanup.hasPackage && !fallCleanup.hasUponRequestSelected
                  ? () {
                      final known = fallCleanup.knownTotal(result.services);
                      return known - (discount?.amountFor(known) ?? 0);
                    }()
                  : null,
        );
      }
      if (!mounted) return;
      final message = switch (smsResult) {
        null => '${draft.estimateNumber} is ready. Send the client their link.',
        true => '${draft.estimateNumber} sent to client. Text notification sent.',
        false =>
          '${draft.estimateNumber} is ready, but the text notification failed to send.',
      };
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
      if (smsResult != true) await _offerQuoteLink(draft.id);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to save draft: $error')));
      }
    } finally {
      if (mounted) setState(() => _sendingDraftId = null);
    }
  }

  /// drafts for several properties, quoted together: send them all and open
  /// the send window for their one link
  Future<void> _sendDraftGroup(List<Estimate> group) async {
    final noPrice = group.where((e) =>
        e.mowing != null &&
        e.mowing!.frequencyPrices.values.every((price) => price == null));
    if (noPrice.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('${noPrice.first.estimateNumber} needs a mowing price '
              'first. Tap Review to add it.')));
      return;
    }
    setState(() => _sendingDraftId = group.first.id);
    try {
      await EstimateService.sendDraftGroup(group);
      if (!mounted) return;
      await showQuoteSendDialog(context, estimate: group.first);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to send the drafts: $error')));
      }
    } finally {
      if (mounted) setState(() => _sendingDraftId = null);
    }
  }

  Future<void> _deleteDraft(Estimate draft) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Delete draft ${draft.estimateNumber}?'),
        content: const Text(
            'The client never saw it. This can\'t be undone.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Delete')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _deletingEstimateId = draft.id);
    try {
      await EstimateService.deleteEstimatePermanently(draft.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Draft ${draft.estimateNumber} deleted.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to delete draft: $error')));
      }
    } finally {
      if (mounted) setState(() => _deletingEstimateId = null);
    }
  }

  /// owner: pull a sent estimate the client hasn't answered back into
  /// drafts, hiding it from the client again
  Future<void> _moveBackToDraft(Estimate estimate) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Move ${estimate.estimateNumber} back to draft?'),
        content: Text(
            '${estimate.groupId == null ? '' : 'Only this property moves; the others quoted with it stay with the client. '}'
            'The client will stop seeing it until you send it again. They may '
            'already have looked at it, and any text already sent about it '
            'can\'t be taken back.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Move to draft')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _movingBackEstimateId = estimate.id);
    try {
      await EstimateService.moveBackToDraft(estimate.id);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('${estimate.estimateNumber} is a draft again.')));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to move back to draft: $error')));
      }
    } finally {
      if (mounted) setState(() => _movingBackEstimateId = null);
    }
  }

  /// from a "client approved online" notification: start scheduling once
  void _maybeOpenInitialSchedule(List<Estimate> estimates) {
    final targetId = widget.scheduleEstimateId;
    if (_openedInitialSchedule || targetId == null || widget.role != 'owner') {
      return;
    }
    Estimate? target;
    for (final estimate in estimates) {
      if (estimate.id == targetId) target = estimate;
    }
    if (target == null) return;
    _openedInitialSchedule = true;
    final estimate = target;
    if (!estimate.isApproved || estimate.isScheduled) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final message = ScaffoldMessenger.of(context);
      message.showSnackBar(SnackBar(
          content: Text(
              'Pick a day for ${estimate.estimateNumber}, which the client approved online.')));
      _scheduleWork(estimate);
    });
  }

  Future<void> _scheduleWork(Estimate estimate) async {
    if (estimate.isMowing) {
      await _scheduleMowing(estimate);
      return;
    }
    final pickedDate = await showDatePicker(
      context: context,
      initialDate: DateTime.now().add(const Duration(days: 1)),
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 365 * 2)),
    );
    if (pickedDate == null || !mounted) return;

    final pickedTime = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
    );
    if (pickedTime == null || !mounted) return;

    final scheduledDateTime = DateTime(
      pickedDate.year,
      pickedDate.month,
      pickedDate.day,
      pickedTime.hour,
      pickedTime.minute,
    );

    final recurrence = await showAppDialog<_RecurrenceChoice>(
      context: context,
      builder: (_) => const _RecurrenceDialog(),
    );
    if (recurrence == null || !mounted) return;

    final checklistTemplate = await showAppDialog<ChecklistTemplate>(
      context: context,
      builder: (_) => const _ChecklistTemplatePickerDialog(),
    );
    if (!mounted) return;
    final checklistItems = checklistTemplate == null
        ? const <ChecklistItem>[]
        : checklistTemplate.items
            .map((label) => ChecklistItem(label: label))
            .toList();

    final others = _alsoToSchedule(estimate);
    var together = false;
    if (others.isNotEmpty) {
      final answer = await showAppDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Schedule the other properties too?'),
          content: Text('The client also approved:\n\n'
              '${[for (final e in others) '${e.estimateNumber}  ${_placeOf(e)}'].join('\n')}\n\n'
              'Put them on the same day and time? You can move any of them in '
              'Appointments.'),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Cancel')),
            OutlinedButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Just this one')),
            FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text('Schedule all ${others.length + 1}')),
          ],
        ),
      );
      if (answer == null || !mounted) return;
      together = answer;
    }

    setState(() => _schedulingEstimateId = estimate.id);
    var jobCount = 0;
    try {
      // the address, phone and tenants are copied onto each job so employee
      // screens never need read access to the client_signups collection
      final client =
          await ClientProfileService.fetchBySignupId(estimate.clientId);
      final repeats = recurrence.cadence != _RecurrenceCadence.none;
      for (final target in [estimate, if (together) ...others]) {
        final groupIds = repeats ? <String, String>{} : null;
        for (var n = 0; n < (repeats ? recurrence.occurrences : 1); n++) {
          final ids = await ScheduledWorkService.scheduleVisit(
            estimate: target,
            client: client,
            date: !repeats
                ? scheduledDateTime
                : recurrence.cadence == _RecurrenceCadence.monthly
                    ? DateTime(
                        scheduledDateTime.year,
                        scheduledDateTime.month + n,
                        scheduledDateTime.day,
                        scheduledDateTime.hour,
                        scheduledDateTime.minute,
                      )
                    : scheduledDateTime
                        .add(Duration(days: recurrence.cadenceDays! * n)),
            recurringGroupIds: groupIds,
            checklistItems: checklistItems,
          );
          jobCount += ids.length;
          if (n == 0) {
            await EstimateService.markScheduled(
                estimateId: target.id, scheduledWorkId: ids.first);
          }
      }
      }

      if (!mounted) return;
      final formatted =
          DateFormat('MMM d, yyyy · h:mm a').format(scheduledDateTime);
      final message = recurrence.cadence == _RecurrenceCadence.none
          ? (jobCount == 1
              ? 'Work scheduled for $formatted.'
              : '$jobCount jobs, one per property, scheduled for $formatted. '
                  'Move any of them in Appointments.')
          : '$jobCount jobs scheduled starting $formatted.';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to schedule work: $error')),
      );
    } finally {
      if (mounted) setState(() => _schedulingEstimateId = null);
    }
  }

  /// a mowing contract: pick the first mow's date and time, then every week
  /// or every other week (their pick) through the season's end, and send
  /// the client their schedule
  Future<void> _scheduleMowing(Estimate estimate) async {
    final details = estimate.mowing!;
    if (!details.hasFrequency) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('No mowing frequency is picked on this estimate yet.')));
      return;
    }
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    final firstDay = DateTime(tomorrow.year, tomorrow.month, tomorrow.day);
    final initial =
        details.seasonStart.isAfter(firstDay) ? details.seasonStart : firstDay;
    final pickedDate = await showDatePicker(
      context: context,
      helpText: 'First mow',
      initialDate: initial.isAfter(details.seasonEnd) ? firstDay : initial,
      firstDate: firstDay,
      lastDate: DateTime.now().add(const Duration(days: 365 * 2)),
    );
    if (pickedDate == null || !mounted) return;
    final pickedTime = await showTimePicker(
      context: context,
      initialTime: const TimeOfDay(hour: 9, minute: 0),
    );
    if (pickedTime == null || !mounted) return;
    final start = DateTime(pickedDate.year, pickedDate.month, pickedDate.day,
        pickedTime.hour, pickedTime.minute);
    List<DateTime> mowDates(MowingDetails details) {
      final step = details.isBiweekly ? 14 : 7;
      final seasonEnd = DateTime(details.seasonEnd.year,
          details.seasonEnd.month, details.seasonEnd.day, 23, 59);
      return [
        start,
        for (var d = DateTime(start.year, start.month, start.day + step,
                start.hour, start.minute);
            !d.isAfter(seasonEnd);
            d = DateTime(d.year, d.month, d.day + step, d.hour, d.minute))
          d,
      ];
    }

    final dates = mowDates(details);
    final others = _alsoToSchedule(estimate);
    var together = others.isNotEmpty;
    var sendNotice = true;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) => AlertDialog(
          title: const Text('Schedule the season?'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('${dates.length} mows, ${details.isBiweekly ? 'every other week' : 'every week'} '
                    'on ${DateFormat('EEEE').format(start)}s, from '
                    '${DateFormat('MMM d').format(dates.first)} through '
                    '${DateFormat('MMM d, y').format(dates.last)}. The last one is free.'),
                if (others.isNotEmpty)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: together,
                    onChanged: (value) =>
                        setDialogState(() => together = value ?? false),
                    title: Text(others.length == 1
                        ? 'Also schedule the other property they approved'
                        : 'Also schedule the other ${others.length} properties they approved'),
                    subtitle: Text([
                      for (final e in others)
                        '${_placeOf(e)}, ${e.mowing!.isBiweekly ? 'every other week' : 'every week'}',
                      'Same first day and time. You can move any of them in Appointments.',
                    ].join('\n')),
                  ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: sendNotice,
                  onChanged: (value) =>
                      setDialogState(() => sendNotice = value ?? false),
                  title: const Text('Send the client their schedule'),
                  subtitle: const Text(
                      'By text from the Quo line or by email, whichever they use.'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('Cancel')),
            FilledButton(
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: const Text('Schedule')),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _schedulingEstimateId = estimate.id);
    try {
      final client = await ClientProfileService.fetchBySignupId(estimate.clientId);
      final targets = [estimate, if (together) ...others];
      var mowCount = 0;
      for (final target in targets) {
        final days = mowDates(target.mowing!);
        final groupIds = days.length > 1 ? <String, String>{} : null;
        for (var n = 0; n < days.length; n++) {
          final ids = await ScheduledWorkService.scheduleVisit(
            estimate: target,
            client: client,
            date: days[n],
            // the first mow also carries the one-time work, so the crew sees it
            services: n == 0
                ? [...target.billableServices, ...target.services]
                : target.billableServices,
            total: target.total,
            recurringGroupIds: groupIds,
            jobType: 'mowing',
          );
          mowCount++;
          if (n == 0) {
            await EstimateService.markScheduled(
                estimateId: target.id, scheduledWorkId: ids.first);
          }
        }
      }
      var note = '';
      if (sendNotice) {
        try {
          final via = await MowingService.sendScheduleNotice(estimate.id,
              others: [for (final e in targets.skip(1)) e.id]);
          note = switch (via) {
            'text' => ' Schedule texted to the client.',
            'email' => ' Schedule emailed to the client.',
            _ => ' The schedule couldn\'t go out yet (see notifications).',
          };
        } catch (error) {
          note = ' The schedule message failed: $error';
        }
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('$mowCount mows scheduled'
              '${targets.length > 1 ? ' at ${targets.length} properties' : ''}.$note')));
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to schedule mowing: $error')));
    } finally {
      if (mounted) setState(() => _schedulingEstimateId = null);
    }
  }

  Future<void> _setEstimateStatus(String estimateId, String status) async {
    try {
      await EstimateService.updateStatus(
          estimateId: estimateId, status: status);
      if (!mounted) {
        return;
      }
      final normalizedStatus = status.trim().toLowerCase();
      final displayStatus = normalizedStatus.isEmpty
          ? 'Pending'
          : '${normalizedStatus[0].toUpperCase()}${normalizedStatus.substring(1)}';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Estimate status set to $displayStatus.')),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to update estimate status: $error')),
      );
    }
  }

  Future<void> _archiveEstimate(Estimate estimate) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Archive Estimate'),
        content: Text(
          'Archive ${estimate.estimateNumber}? It will be removed from the client\'s view and moved to your archived section.',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel')),
          FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Archive')),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _archivingEstimateId = estimate.id);
    try {
      await EstimateService.archiveEstimate(estimate.id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${estimate.estimateNumber} archived.')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to archive estimate: $error')),
      );
    } finally {
      if (mounted) setState(() => _archivingEstimateId = null);
    }
  }

  Future<void> _deleteEstimatePermanently(Estimate estimate) async {
    setState(() => _deletingEstimateId = estimate.id);
    try {
      final plan = await LinkedDeleteService.forEstimate(estimate);
      if (!mounted || !await confirmLinkedDelete(context, plan)) return;
      await LinkedDeleteService.delete(plan);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${plan.title} deleted.')),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(error.toString().replaceFirst('Exception: ', ''))),
        );
      }
    } finally {
      if (mounted) setState(() => _deletingEstimateId = null);
    }
  }

  Future<void> _convertToInvoice(Estimate estimate) async {
    if (!estimate.isConvertible) {
      return;
    }

    final fallCleanup = estimate.fallCleanup;
    if (estimate.isCleanup) {
      final problem = !fallCleanup!.hasPackage
          ? 'No package is selected on this estimate yet.'
          : fallCleanup.hasUponRequestSelected
              ? 'Set a price for every "Upon Request" item the client picked before invoicing (use Edit).'
              : null;
      if (problem != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(problem)));
        return;
      }
    }
    final isTwoVisit = estimate.isCleanup && fallCleanup!.isTwoVisit;

    setState(() => _convertingEstimateId = estimate.id);
    try {
      final invoiceId = await InvoiceService.createInvoiceFromEstimate(
        invoiceNumber: isTwoVisit
            ? '${estimate.estimateNumber}-1'
            : estimate.estimateNumber,
        clientId: estimate.clientId,
        services: isTwoVisit
            ? _halfForVisit(estimate.billableServices, visit: 1)
            : estimate.billableServices,
        sourceEstimateId: estimate.id,
        notes: estimate.notes,
        terms: estimate.terms,
        property: estimate.property,
      );
      await EstimateService.markConverted(
          estimateId: estimate.id, invoiceId: invoiceId);
      final sentNote = await InvoiceService.autoSendNote();
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(isTwoVisit
                ? 'Visit 1 invoice (50%) for ${estimate.estimateNumber} created. $sentNote '
                    'Invoice visit 2 once it\'s done.'
                : '${estimate.estimateNumber} converted to invoice. $sentNote')),
      );
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to convert estimate: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _convertingEstimateId = null);
      }
    }
  }

  /// a two-visit fall cleanup bills 50% after each visit: every line item is
  /// split in half, with visit 1 taking the odd cent so the two invoices
  /// always add up to exactly the estimate's total
  static List<InvoiceServiceItem> _halfForVisit(List<InvoiceServiceItem> items,
      {required int visit}) {
    return [
      for (final item in items)
        InvoiceServiceItem(
          name: item.name,
          description: [
            if (item.description.isNotEmpty) item.description,
            '50% billed after visit $visit of 2 '
                '(full price ${item.priceLabel}).',
          ].join('\n'),
          price: () {
            final cents = (item.price * 100).round();
            final half = cents ~/ 2;
            return (visit == 1 ? cents - half : half) / 100;
          }(),
        ),
    ];
  }

  /// owner action: bill the second 50% of a two-visit fall cleanup
  Future<void> _invoiceSecondVisit(Estimate estimate) async {
    setState(() => _invoicingSecondVisitId = estimate.id);
    try {
      final invoiceId = await InvoiceService.createInvoiceFromEstimate(
        invoiceNumber: '${estimate.estimateNumber}-2',
        clientId: estimate.clientId,
        services: _halfForVisit(estimate.billableServices, visit: 2),
        sourceEstimateId: estimate.id,
        notes: estimate.notes,
        terms: estimate.terms,
        property: estimate.property,
      );
      await EstimateService.markSecondVisitInvoiced(
          estimateId: estimate.id, invoiceId: invoiceId);
      final sentNote = await InvoiceService.autoSendNote();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(
                'Visit 2 invoice (50%) for ${estimate.estimateNumber} created. $sentNote')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to create visit 2 invoice: $error')),
      );
    } finally {
      if (mounted) setState(() => _invoicingSecondVisitId = null);
    }
  }

  Future<void> _downloadConvertedInvoicePdf(Estimate estimate) async {
    final invoiceId = estimate.convertedInvoiceId?.trim() ?? '';
    if (invoiceId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('No converted invoice found for this estimate.')),
      );
      return;
    }

    setState(() => _downloadingEstimateId = estimate.id);
    try {
      final invoice = await InvoiceService.getInvoiceById(invoiceId);
      if (invoice == null) {
        throw Exception('Converted invoice not found.');
      }

      final savedPath = await InvoicePdfService.generateAndDownloadInvoicePdf(
          invoice: invoice);
      if (!mounted) {
        return;
      }

      final message = savedPath == null
          ? 'Invoice PDF downloaded.'
          : 'Invoice PDF saved: $savedPath';
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    } catch (error) {
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to download invoice PDF: $error')),
      );
    } finally {
      if (mounted) {
        setState(() => _downloadingEstimateId = null);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = ClientSession.profile.value;
    final clientId = profile?.signupId;

    return AppScaffold(
      title: 'Estimates',
      role: widget.role,
      authToken: widget.authToken,
      selectedRoute: '/estimates',
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 24),
        children: [
          if (widget.role == 'owner') ...[
            Align(
              alignment: Alignment.centerRight,
              child: Wrap(
                spacing: 8,
                children: [
                  TextButton.icon(
                    onPressed: () => Navigator.pushNamed(
                      context,
                      AppRouter.serviceCatalog,
                      arguments: {
                        'role': widget.role,
                        'authToken': widget.authToken
                      },
                    ),
                    icon: const Icon(Icons.list_alt_outlined),
                    label: const Text('Manage Common Services'),
                  ),
                  TextButton.icon(
                    onPressed: () => Navigator.pushNamed(
                      context,
                      AppRouter.checklistTemplates,
                      arguments: {
                        'role': widget.role,
                        'authToken': widget.authToken
                      },
                    ),
                    icon: const Icon(Icons.checklist_outlined),
                    label: const Text('Manage Checklist Templates'),
                  ),
                ],
              ),
            ),
            _OwnerEstimateForm(
              estimateNumberController: _estimateNumberController,
              clientIdController: _clientIdController,
              selectedClient: _selectedClient,
              place: _place,
              onPropertyChanged: (value) =>
                  setState(() => _place.select(value, _serviceRows)),
              propertyForms: _usesPropertyForms ? _propertyForms : null,
              onPropertyToggled: _toggleProperty,
              isLoadingClientSuggestions: _isLoadingClientSuggestions,
              clientSuggestions: _clientSuggestions,
              onClientIdChanged: _onClientSearchChanged,
              onClientSuggestionSelected: _pickClientSuggestion,
              onCreateClient: _openQuickAddClient,
              serviceRows: _serviceRows,
              catalog: _knownCatalog,
              template: _template,
              onTemplateChanged: _onTemplateChanged,
              fallCleanupForm: _cleanupForm,
              mowingForm: _mowingForm,
              notesController: _notesController,
              termsController: _termsController,
              requireDeposit: _requireDeposit,
              onRequireDepositChanged: (value) =>
                  setState(() => _requireDeposit = value),
              depositPercentController: _depositPercentController,
              discount: _discount,
              notifyClientBySms: _notifyClientBySms,
              onNotifyClientBySmsChanged: (value) =>
                  setState(() => _notifyClientBySms = value),
              isSubmitting: _isSubmitting,
              onAddService: _addServiceRow,
              onRemoveService: _removeServiceRow,
              onReorderService: (oldIndex, newIndex) => setState(
                  () => _ServiceRowList.move(_serviceRows, oldIndex, newIndex)),
              onSubmit: _submitEstimate,
            ),
            const SizedBox(height: 16),
          ],
          if (widget.role == 'client' &&
              (clientId == null || clientId.trim().isEmpty))
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                    'Client ID not found. Please log in from the client email flow first.'),
              ),
            )
          else
            StreamBuilder<List<Estimate>>(
              stream: _streams.get(
                  'estimates',
                  (widget.role, clientId),
                  () => EstimateService.watchEstimates(
                      role: widget.role,
                      clientId: clientId,
                      includeDrafts: widget.role == 'owner')),
              builder: (context, snapshot) {
                if (snapshot.connectionState == ConnectionState.waiting) {
                  return const Center(child: CircularProgressIndicator());
                }

                if (snapshot.hasError) {
                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child:
                          Text('Failed to load estimates: ${snapshot.error}'),
                    ),
                  );
                }

                final allEstimates = snapshot.data ?? const <Estimate>[];
                _allEstimates = allEstimates;
                _maybeOpenInitialSchedule(allEstimates);
                final statuses = widget.role == 'owner'
                    ? ownerEstimateStatuses
                    : estimateStatuses;
                bool matches(Estimate e) =>
                    ListStatus.passes(statuses, _status, e) &&
                    matchesListSearch(_listQuery, [
                      e.estimateNumber,
                      e.status,
                      e.notes,
                      if (e.isCleanup) e.fallCleanup!.season.title.toLowerCase(),
                      if (e.isMowing) 'mowing',
                      ...clientSearchFields(
                          ClientProfileService.findIn(
                              _knownClients, e.clientId),
                          e.clientId),
                      for (final s in e.services) ...[s.name, s.description],
                    ], statusWords: ListStatus.wordsFor(statuses, e));
                final hasAnyEstimates = allEstimates.isNotEmpty;
                var estimates = allEstimates
                    .where((e) => !e.isArchived && !e.isDraft && matches(e))
                    .toList();
                final drafts = allEstimates
                    .where((e) => !e.isArchived && e.isDraft && matches(e))
                    .toList()
                  ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
                // the drafts quoted together with this one, itself included
                List<Estimate> draftGroup(Estimate draft) =>
                    draft.groupId == null
                        ? [draft]
                        : (allEstimates
                            .where((e) =>
                                !e.isArchived &&
                                e.isDraft &&
                                e.groupId == draft.groupId &&
                                e.clientId == draft.clientId)
                            .toList()
                          ..sort((a, b) =>
                              a.estimateNumber.compareTo(b.estimateNumber)));
                // keep drafts quoted together next to each other
                final ordered = <String, Estimate>{
                  for (final draft in drafts)
                    for (final e in draftGroup(draft))
                      if (drafts.contains(e)) e.id: e,
                }.values.toList();
                var archived = allEstimates
                    .where((e) => e.isArchived && matches(e))
                    .toList();

                void applySort(List<Estimate> list) {
                  switch (_sortMode) {
                    case ListSortMode.newestFirst:
                      // made together: by number, so they stay in order
                      list.sort((a, b) {
                        final by = b.createdAt.compareTo(a.createdAt);
                        return by != 0
                            ? by
                            : a.estimateNumber.compareTo(b.estimateNumber);
                      });
                      break;
                    case ListSortMode.oldestFirst:
                      list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
                      break;
                    case ListSortMode.client:
                      list.sort((a, b) => ClientProfileService.displayNameFor(
                              _knownClients, a.clientId)
                          .toLowerCase()
                          .compareTo(ClientProfileService.displayNameFor(
                                  _knownClients, b.clientId)
                              .toLowerCase()));
                      break;
                  }
                }

                applySort(estimates);
                applySort(archived);

                _highlight.maybeScrollTo(
                  allEstimates.map((e) => e.id).toList(),
                  () {
                    if (mounted) setState(() {});
                  },
                );

                if (!hasAnyEstimates) {
                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(widget.role == 'owner'
                          ? 'No estimates yet. Create one above.'
                          : 'No estimates available for your client ID yet.'),
                    ),
                  );
                }

                Widget estimateCard(Estimate estimate) => KeyedSubtree(
                      key: _highlight.keyFor(estimate.id),
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: _EstimateCard(
                          estimate: estimate,
                          quotedWith: [
                            for (final e in _quotedTogether(estimate))
                              if (e.id != estimate.id)
                                '${e.estimateNumber} (${_placeOf(e)})',
                          ],
                          signedGroup: [
                            for (final e in _quotedTogether(estimate))
                              if (e.clientApproval != null) e,
                          ],
                          client: ClientProfileService.findIn(
                              _knownClients, estimate.clientId),
                          role: widget.role,
                          isHighlighted: _highlight.isHighlighted(estimate.id),
                          isConverting: _convertingEstimateId == estimate.id,
                          isDownloadingPdf:
                              _downloadingEstimateId == estimate.id,
                          isScheduling: _schedulingEstimateId == estimate.id,
                          isDownloadingEstimatePdf:
                              _downloadingEstimatePdfId == estimate.id,
                          isRequestingChanges:
                              _requestingChangesEstimateId == estimate.id,
                          isRevising: _revisingEstimateId == estimate.id,
                          isEditing: _editingEstimateId == estimate.id,
                          isArchiving: _archivingEstimateId == estimate.id,
                          isDeleting: _deletingEstimateId == estimate.id,
                          onApprove: () => _approveAsClient(estimate),
                          onRequestChanges: () =>
                              _requestEstimateChanges(estimate),
                          onConvert: () => _convertToInvoice(estimate),
                          onDownloadPdf: () =>
                              _downloadConvertedInvoicePdf(estimate),
                          onScheduleWork: () => _scheduleWork(estimate),
                          onDownloadEstimatePdf: () =>
                              _downloadEstimatePdf(estimate),
                          onReviseAndResend: () =>
                              _reviseAndResendEstimate(estimate),
                          onEdit: () => _editEstimate(estimate),
                          onArchive: widget.role == 'owner'
                              ? () => _archiveEstimate(estimate)
                              : null,
                          onDeletePermanently: widget.role == 'owner'
                              ? () => _deleteEstimatePermanently(estimate)
                              : null,
                          onViewInAppointments: () =>
                              _viewInAppointments(estimate),
                          onOwnerApprove: () => _approveByOwner(estimate),
                          isMovingBackToDraft:
                              _movingBackEstimateId == estimate.id,
                          onMoveBackToDraft: widget.role == 'owner'
                              ? () => _moveBackToDraft(estimate)
                              : null,
                          isInvoicingSecondVisit:
                              _invoicingSecondVisitId == estimate.id,
                          onInvoiceSecondVisit: () =>
                              _invoiceSecondVisit(estimate),
                        ),
                      ),
                    );

                return Column(
                  children: [
                    ListFilterBar(
                      controller: _listSearchController,
                      onSearch: (value) => setState(() => _listQuery = value),
                      statuses: statuses,
                      status: _status,
                      onStatus: (value) => setState(() => _status = value),
                      items: allEstimates.where((i) => !i.isArchived),
                      sort: _sortMode,
                      onSort: (mode) => setState(() => _sortMode = mode),
                    ),
                    const SizedBox(height: 12),
                    if (widget.role == 'owner' && drafts.isNotEmpty) ...[
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            'Drafts to review (${drafts.length})',
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                      ),
                      for (final draft in ordered)
                        KeyedSubtree(
                          key: _highlight.keyFor(draft.id),
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 12),
                            child: _DraftEstimateCard(
                              estimate: draft,
                              clientName: ClientProfileService.displayNameFor(
                                  _knownClients, draft.clientId),
                              isHighlighted: _highlight.isHighlighted(draft.id),
                              isBusy: draftGroup(draft)
                                      .any((e) => e.id == _sendingDraftId) ||
                                  _deletingEstimateId == draft.id,
                              quotedWith: [
                                for (final e in draftGroup(draft))
                                  if (e.id != draft.id)
                                    '${e.estimateNumber} (${_placeOf(e)})',
                              ],
                              onSendAll: () =>
                                  _sendDraftGroup(draftGroup(draft)),
                              onReview: () => _reviewDraft(draft,
                                  inGroup: draftGroup(draft).length > 1),
                              onDelete: () => _deleteDraft(draft),
                            ),
                          ),
                        ),
                      const Divider(height: 24),
                    ],
                    if (estimates.isEmpty && archived.isEmpty && drafts.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('No estimates match your search.'),
                      ),
                    for (final estimate in estimates) estimateCard(estimate),
                    if (widget.role == 'owner' && archived.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      ExpansionTile(
                        title: Text(
                          'Archived (${archived.length})',
                          style: Theme.of(context)
                              .textTheme
                              .titleSmall
                              ?.copyWith(
                                  color: Theme.of(context).colorScheme.outline),
                        ),
                        tilePadding: const EdgeInsets.symmetric(horizontal: 4),
                        childrenPadding: EdgeInsets.zero,
                        children: [
                          for (final estimate in archived)
                            estimateCard(estimate),
                        ],
                      ),
                    ],
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

class _OwnerEstimateForm extends StatelessWidget {
  const _OwnerEstimateForm({
    required this.estimateNumberController,
    required this.clientIdController,
    required this.selectedClient,
    required this.place,
    required this.onPropertyChanged,
    required this.propertyForms,
    required this.onPropertyToggled,
    required this.isLoadingClientSuggestions,
    required this.clientSuggestions,
    required this.onClientIdChanged,
    required this.onClientSuggestionSelected,
    required this.onCreateClient,
    required this.serviceRows,
    required this.catalog,
    required this.template,
    required this.onTemplateChanged,
    required this.fallCleanupForm,
    required this.mowingForm,
    required this.notesController,
    required this.termsController,
    required this.requireDeposit,
    required this.onRequireDepositChanged,
    required this.depositPercentController,
    required this.discount,
    required this.notifyClientBySms,
    required this.onNotifyClientBySmsChanged,
    required this.isSubmitting,
    required this.onAddService,
    required this.onRemoveService,
    required this.onReorderService,
    required this.onSubmit,
  });

  final TextEditingController estimateNumberController;
  final TextEditingController clientIdController;
  final ClientProfile? selectedClient;
  final _PropertyChoice place;
  final ValueChanged<String?> onPropertyChanged;

  /// set for a cleanup or mowing estimate when the client has several
  /// properties: tick any number, each with its own prices and estimate
  final PropertyForms? propertyForms;
  final void Function(String id, bool on) onPropertyToggled;
  final bool isLoadingClientSuggestions;
  final List<ClientProfile> clientSuggestions;
  final ValueChanged<String> onClientIdChanged;
  final ValueChanged<ClientProfile> onClientSuggestionSelected;
  final VoidCallback onCreateClient;
  final List<_ServiceRowController> serviceRows;
  final List<CommonService> catalog;
  final String template;
  final ValueChanged<String> onTemplateChanged;
  final FallCleanupFormController fallCleanupForm;
  final MowingFormController mowingForm;
  final TextEditingController notesController;
  final TextEditingController termsController;
  final bool requireDeposit;
  final ValueChanged<bool> onRequireDepositChanged;
  final TextEditingController depositPercentController;
  final _DiscountController discount;
  final bool notifyClientBySms;
  final ValueChanged<bool> onNotifyClientBySmsChanged;
  final bool isSubmitting;
  final VoidCallback onAddService;
  final void Function(int index) onRemoveService;
  final void Function(int oldIndex, int newIndex) onReorderService;
  final VoidCallback onSubmit;

  Widget _editor({
    required FallCleanupFormController cleanup,
    required MowingFormController mowing,
    String id = '',
  }) =>
      template == EstimateType.mowing
          ? MowingEditor(key: ValueKey('mowing|$id'), controller: mowing)
          : FallCleanupEditor(
              key: ValueKey('$template|$id'), controller: cleanup);

  /// which properties, then each one's prices and total
  List<Widget> _propertySections(BuildContext context, PropertyForms forms) {
    final theme = Theme.of(context);
    final chosen = forms.chosen(place.options);
    final several = chosen.length > 1;
    return [
      Text('Properties', style: theme.textTheme.titleSmall),
      Text(
        several
            ? 'Each property gets its own estimate and prices. They go out as one link the client signs once.'
            : 'Tick every property to quote. Each gets its own prices, and they go out as one link.',
        style: theme.textTheme.bodySmall,
      ),
      const SizedBox(height: 6),
      Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          for (final option in place.options)
            FilterChip(
              label: Text(option.label),
              selected: chosen.any((c) => c.id == option.id),
              onSelected: isSubmitting
                  ? null
                  : (on) => onPropertyToggled(option.id, on),
            ),
        ],
      ),
      const SizedBox(height: 12),
      for (final property in chosen) ...[
        () {
          final cleanup = EstimateType.isCleanup(template)
              ? forms.cleanup(property.id, fallCleanupForm)
              : fallCleanupForm;
          final mowing = template == EstimateType.mowing
              ? forms.mowing(property.id, mowingForm)
              : mowingForm;
          final editor =
              _editor(cleanup: cleanup, mowing: mowing, id: property.id);
          if (!several) return editor;
          return Container(
            key: ValueKey('place|$template|${property.id}'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              border: Border.all(color: theme.dividerColor),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(children: [
                  const Icon(Icons.place_outlined, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                      child: Text(property.label,
                          style: theme.textTheme.titleSmall)),
                ]),
                const SizedBox(height: 6),
                editor,
                const SizedBox(height: 8),
                _LiveEstimateTotal(
                  rows: serviceRows,
                  propertyId: property.id,
                  title: 'This property',
                  fallCleanupForm:
                      EstimateType.isCleanup(template) ? cleanup : null,
                  mowingForm: template == EstimateType.mowing ? mowing : null,
                  discount: template == EstimateType.mowing ? null : discount,
                ),
              ],
            ),
          );
        }(),
        const SizedBox(height: 12),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final forms = propertyForms;
    final chosen = forms?.chosen(place.options) ?? const <ClientProperty>[];
    final several = chosen.length > 1;
    // the only property ticked still uses its own form
    final onlyCleanup = forms != null && EstimateType.isCleanup(template)
        ? forms.cleanup(chosen.first.id, fallCleanupForm)
        : fallCleanupForm;
    final onlyMowing = forms != null && template == EstimateType.mowing
        ? forms.mowing(chosen.first.id, mowingForm)
        : mowingForm;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Create Estimate',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 12),
            Text('Template', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 6),
            SegmentedButton<String>(
              segments: [
                for (final t in EstimateTemplate.all)
                  ButtonSegment(
                    value: t.key,
                    label: Text(t.label),
                    icon: Icon(t.icon),
                  ),
              ],
              selected: {template},
              onSelectionChanged: (selection) =>
                  onTemplateChanged(selection.first),
            ),
            const SizedBox(height: 12),
            if (several)
              Text('Numbered automatically, starting at '
                  'the next estimate number (one per property).',
                  style: Theme.of(context).textTheme.bodySmall)
            else
              TextField(
                controller: estimateNumberController,
                decoration: const InputDecoration(
                  labelText: 'Estimate number',
                  border: OutlineInputBorder(),
                  hintText: 'EST-0001',
                ),
              ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    controller: clientIdController,
                    decoration: InputDecoration(
                      labelText: 'Client (ID, name, or address)',
                      border: const OutlineInputBorder(),
                      suffixIcon: isLoadingClientSuggestions
                          ? const Padding(
                              padding: EdgeInsets.all(10),
                              child: SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              ),
                            )
                          : null,
                    ),
                    onChanged: onClientIdChanged,
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton.icon(
                  onPressed: onCreateClient,
                  icon: const Icon(Icons.person_add_alt_1_outlined),
                  label: const Text('New Client'),
                ),
              ],
            ),
            if (selectedClient != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '${selectedClient!.signupId} · ${selectedClient!.fullName}\n${selectedClient!.placesSummary.isEmpty ? 'Address unavailable' : selectedClient!.placesSummary}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
            if (clientSuggestions.isNotEmpty) ...[
              const SizedBox(height: 8),
              Card(
                margin: EdgeInsets.zero,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 220),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: clientSuggestions.length,
                    itemBuilder: (context, index) {
                      final client = clientSuggestions[index];
                      return ListTile(
                        dense: true,
                        title: Text('${client.signupId} · ${client.fullName}'),
                        subtitle: Text(
                          client.address.isEmpty
                              ? 'Address unavailable'
                              : client.address,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => onClientSuggestionSelected(client),
                      );
                    },
                  ),
                ),
              ),
            ],
            const SizedBox(height: 12),
            if (forms != null)
              ..._propertySections(context, forms)
            else ...[
              PropertyDropdown(
                options: place.options,
                value: place.valueFor(
                    allowSeveral: template == EstimateType.standard),
                allowSeveral: template == EstimateType.standard,
                onChanged: onPropertyChanged,
              ),
              if (template != EstimateType.standard) ...[
                _editor(cleanup: fallCleanupForm, mowing: mowingForm),
                const SizedBox(height: 12),
              ],
            ],
            ...[
              Text(
                  EstimateType.isCleanup(template)
                      ? 'Additional Work (optional)'
                      : template == EstimateType.mowing
                          ? 'One-Time Work (optional)'
                          : 'Services',
                  style: Theme.of(context).textTheme.titleSmall),
              if (EstimateType.isCleanup(template))
                Text(
                  'One-off work on the same job (hedge trim, tree cuts). Leave blank for none.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              if (template == EstimateType.mowing)
                Text(
                  'Extra work billed once, with the first mow (overgrowth, brush removal). Leave blank for none.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              const SizedBox(height: 8),
              _ServiceRowList(
                rows: serviceRows,
                properties: forms != null
                    ? (several ? chosen : const [])
                    : place.lineOptions(
                        allowSeveral: template == EstimateType.standard),
                catalog: catalog,
                onRemove: onRemoveService,
                onReorder: onReorderService,
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: onAddService,
                  icon: const Icon(Icons.add),
                  label: Text(template != EstimateType.standard
                      ? 'Add line item'
                      : 'Add service'),
                ),
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: notesController,
              maxLines: 3,
              minLines: 2,
              decoration: const InputDecoration(
                  labelText: 'Notes (optional)', border: OutlineInputBorder()),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: termsController,
              maxLines: 3,
              minLines: 2,
              decoration: const InputDecoration(
                  labelText: 'Terms (optional)', border: OutlineInputBorder()),
            ),
            if (template != EstimateType.mowing)
              _DiscountEditor(controller: discount),
            if (several && template != EstimateType.mowing)
              Text('A discount comes off each property\'s estimate.',
                  style: Theme.of(context).textTheme.bodySmall),
            // fall cleanup and mowing are paid after the work, no deposit
            if (EstimateTemplate.of(template).allowsDeposit)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: requireDeposit,
                onChanged: (value) => onRequireDepositChanged(value ?? false),
                title: const Text('Require a deposit to begin work'),
              ),
            if (requireDeposit && EstimateTemplate.of(template).allowsDeposit) ...[
              TextField(
                controller: depositPercentController,
                keyboardType:
                    const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(
                  labelText: 'Deposit percentage',
                  border: OutlineInputBorder(),
                  suffixText: '%',
                ),
              ),
              const SizedBox(height: 8),
            ],
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: notifyClientBySms,
              onChanged: (value) => onNotifyClientBySmsChanged(value ?? false),
              title: const Text('Text the client that this estimate is ready'),
              subtitle: const Text(
                  'Only sent if the client has a phone number on file and has opted in to text reminders.'),
            ),
            const SizedBox(height: 8),
            if (!several) ...[
              _LiveEstimateTotal(
                rows: serviceRows,
                fallCleanupForm:
                    EstimateType.isCleanup(template) ? onlyCleanup : null,
                mowingForm: template == EstimateType.mowing ? onlyMowing : null,
                depositPercentController: depositPercentController,
                requireDeposit: requireDeposit &&
                    EstimateTemplate.of(template).allowsDeposit,
                discount: template == EstimateType.mowing ? null : discount,
              ),
              const SizedBox(height: 12),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton(
                onPressed: isSubmitting ? null : onSubmit,
                child: isSubmitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(several
                        ? 'Create ${chosen.length} Estimates'
                        : 'Send Estimate'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EstimateCard extends StatelessWidget {
  const _EstimateCard({
    required this.estimate,
    required this.quotedWith,
    required this.signedGroup,
    required this.client,
    required this.role,
    required this.isHighlighted,
    required this.isConverting,
    required this.isDownloadingPdf,
    required this.isScheduling,
    required this.isDownloadingEstimatePdf,
    required this.isRequestingChanges,
    required this.isRevising,
    required this.isEditing,
    required this.onApprove,
    required this.onRequestChanges,
    required this.onConvert,
    required this.onDownloadPdf,
    required this.onScheduleWork,
    required this.onDownloadEstimatePdf,
    required this.onReviseAndResend,
    required this.onEdit,
    required this.onViewInAppointments,
    required this.onOwnerApprove,
    required this.isArchiving,
    required this.isDeleting,
    required this.isInvoicingSecondVisit,
    required this.onInvoiceSecondVisit,
    this.onArchive,
    this.onDeletePermanently,
    this.isMovingBackToDraft = false,
    this.onMoveBackToDraft,
  });

  final Estimate estimate;

  /// the other properties' estimates quoted on the same link
  final List<String> quotedWith;

  /// those of them (this included) the client has signed
  final List<Estimate> signedGroup;
  final ClientProfile? client;
  final bool isMovingBackToDraft;

  /// owner only: pull a pending estimate back into drafts
  final VoidCallback? onMoveBackToDraft;
  final String role;
  final bool isHighlighted;
  final bool isConverting;
  final bool isDownloadingPdf;
  final bool isScheduling;
  final bool isDownloadingEstimatePdf;
  final bool isRequestingChanges;
  final bool isRevising;
  final bool isEditing;
  final bool isArchiving;
  final bool isDeleting;
  final VoidCallback onApprove;
  final VoidCallback onRequestChanges;
  final VoidCallback onConvert;
  final VoidCallback onDownloadPdf;
  final VoidCallback onScheduleWork;
  final VoidCallback onDownloadEstimatePdf;
  final VoidCallback onReviseAndResend;
  final VoidCallback onEdit;
  final VoidCallback onViewInAppointments;
  final VoidCallback onOwnerApprove;
  final VoidCallback? onArchive;
  final VoidCallback? onDeletePermanently;
  final bool isInvoicingSecondVisit;
  final VoidCallback onInvoiceSecondVisit;

  String _displayStatus(String status) {
    final statusKey = status.trim().toLowerCase();
    if (statusKey.isEmpty) {
      return 'Pending';
    }
    return statusKey[0].toUpperCase() +
        statusKey.substring(1).replaceAll('_', ' ');
  }

  Widget _versionColumn(
    BuildContext context, {
    required String title,
    required List<InvoiceServiceItem> services,
    required double total,
    required String status,
  }) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title,
              style: Theme.of(context)
                  .textTheme
                  .bodyMedium
                  ?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text('Status: ${_displayStatus(status)}'),
          const SizedBox(height: 6),
          for (final item in services)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Expanded(
                      child: Text(item.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis)),
                  Text(item.priceLabel),
                ],
              ),
            ),
          const Divider(height: 16),
          Row(
            children: [
              const Expanded(
                  child: Text('Total',
                      style: TextStyle(fontWeight: FontWeight.w700))),
              Text('\$${total.toStringAsFixed(2)}',
                  style: const TextStyle(fontWeight: FontWeight.w700)),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final statusKey = estimate.status.trim().toLowerCase();
    final statusColor = switch (statusKey) {
      InvoiceStatus.approved => Colors.green,
      InvoiceStatus.denied => Colors.red,
      InvoiceStatus.changesRequested => Colors.deepOrange,
      _ => Colors.orange,
    };
    final statusText = switch (statusKey) {
      InvoiceStatus.approved => 'Approved',
      InvoiceStatus.denied => 'Denied',
      InvoiceStatus.changesRequested => 'Changes requested',
      InvoiceStatus.pending => 'Pending',
      InvoiceStatus.draft => 'Draft',
      _ => statusKey.isEmpty
          ? 'Pending'
          : '${statusKey[0].toUpperCase()}${statusKey.substring(1)}',
    };

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: isHighlighted
            ? Border.all(color: Theme.of(context).colorScheme.primary, width: 2)
            : null,
      ),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          estimate.estimateNumber,
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        if (estimate.isDirectInvoice && role == 'owner')
                          const Chip(
                            label: Text('Created as invoice'),
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: statusColor.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      statusText,
                      style: TextStyle(
                          color: statusColor, fontWeight: FontWeight.w700),
                    ),
                  ),
                  if (!estimate.isArchived && onArchive != null) ...[
                    const SizedBox(width: 4),
                    isArchiving
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : IconButton(
                            onPressed: onArchive,
                            icon: const Icon(Icons.archive_outlined),
                            tooltip: 'Archive estimate',
                            color: Theme.of(context).colorScheme.outline,
                            iconSize: 20,
                          ),
                  ] else if (estimate.isArchived &&
                      onDeletePermanently != null) ...[
                    const SizedBox(width: 4),
                    isDeleting
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : IconButton(
                            onPressed: onDeletePermanently,
                            icon: const Icon(Icons.delete_forever_outlined),
                            tooltip: 'Delete permanently',
                            color: Theme.of(context).colorScheme.error,
                            iconSize: 20,
                          ),
                  ],
                ],
              ),
              const SizedBox(height: 4),
              if (estimate.isCleanup || estimate.isMowing)
                Text(
                    estimate.isMowing
                        ? 'Lawn Mowing Estimate'
                        : '${estimate.fallCleanup!.season.title} Estimate',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.primary,
                        fontWeight: FontWeight.w700)),
              ClientInfoLine(
                  client: client,
                  clientId: estimate.clientId,
                  address: estimate.property?.address),
              if (quotedWith.isNotEmpty)
                Text('Quoted together with ${quotedWith.join(', ')}',
                    style: Theme.of(context).textTheme.bodySmall),
              if (estimate.revisionNumber > 1) ...[
                const SizedBox(height: 4),
                Text(
                  'Revision: v${estimate.revisionNumber}',
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ],
              if (estimate.changeRequestMessage != null &&
                  estimate.changeRequestMessage!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color:
                        Theme.of(context).colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                      'Client requested changes: ${estimate.changeRequestMessage!}'),
                ),
              ],
              if (estimate.approvedByOwner) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.green.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    'Approved by owner — confirmed via ${estimate.ownerApprovalMethod ?? 'phone/text'}'
                    '${(estimate.ownerApprovalNote?.isNotEmpty ?? false) ? ': ${estimate.ownerApprovalNote}' : ''}',
                    style: const TextStyle(
                        color: Colors.green, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
              if (estimate.clientApproval != null) ...[
                const SizedBox(height: 8),
                ClientApprovalBanner(
                    estimate: estimate,
                    isOwner: role == 'owner',
                    signedGroup: signedGroup),
              ],
              const SizedBox(height: 10),
              if (estimate.isMowing)
                MowingSummary(
                    details: estimate.mowing!,
                    oneTimeWork: estimate.services,
                    cashDiscountPercent: estimate.cashDiscountPercent)
              else if (estimate.isCleanup)
                FallCleanupSummary(
                  details: estimate.fallCleanup!,
                  additionalWork: estimate.services,
                  total: estimate.total,
                  discount: estimate.discount,
                  discountAmount: estimate.discountAmount,
                  cashDiscountPercent: estimate.cashDiscountPercent,
                )
              else ...[
                Text('Services', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 6),
                LineItemsList(services: estimate.services),
                const Divider(height: 16),
                if (estimate.discountAmount > 0) ...[
                  Row(
                    children: [
                      const Expanded(child: Text('Subtotal')),
                      Text('\$${estimate.subtotal.toStringAsFixed(2)}'),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                          child: Text(estimate.discount!.label,
                              style: const TextStyle(color: Colors.green))),
                      Text('-\$${estimate.discountAmount.toStringAsFixed(2)}',
                          style: const TextStyle(color: Colors.green)),
                    ],
                  ),
                  const SizedBox(height: 4),
                ],
                Row(
                  children: [
                    const Expanded(
                        child: Text('Total',
                            style: TextStyle(fontWeight: FontWeight.w700))),
                    Text('\$${estimate.total.toStringAsFixed(2)}',
                        style: const TextStyle(fontWeight: FontWeight.w700)),
                  ],
                ),
                CashDiscountNote(
                    total: estimate.total,
                    percent: estimate.cashDiscountPercent),
              ],
              if (estimate.notes.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text('Notes', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(estimate.notes),
              ],
              if (estimate.terms.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text('Terms', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(estimate.terms),
              ],
              if (role != 'client') ...[
                const SizedBox(height: 14),
                InternalNotesSection(
                  entityType: InternalNoteEntityType.estimate,
                  entityId: estimate.id,
                  role: role,
                ),
              ],
              if (estimate.originalVersion != null &&
                  estimate.revisionNumber > 1) ...[
                const SizedBox(height: 12),
                Text('Compare revisions',
                    style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 8),
                LayoutBuilder(
                  builder: (context, constraints) {
                    final oldVersion = estimate.originalVersion!;
                    final oldTitle = 'v${oldVersion.version} (original)';
                    final newTitle = 'v${estimate.revisionNumber} (current)';
                    if (constraints.maxWidth < 760) {
                      return Column(
                        children: [
                          _versionColumn(
                            context,
                            title: oldTitle,
                            services: oldVersion.services,
                            total: oldVersion.total,
                            status: oldVersion.status,
                          ),
                          const SizedBox(height: 10),
                          _versionColumn(
                            context,
                            title: newTitle,
                            services: estimate.billableServices,
                            total: estimate.total,
                            status: estimate.status,
                          ),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          child: _versionColumn(
                            context,
                            title: oldTitle,
                            services: oldVersion.services,
                            total: oldVersion.total,
                            status: oldVersion.status,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: _versionColumn(
                            context,
                            title: newTitle,
                            services: estimate.billableServices,
                            total: estimate.total,
                            status: estimate.status,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ],
              if (role == 'client' && estimate.isPending) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed:
                            isRequestingChanges ? null : onRequestChanges,
                        icon: isRequestingChanges
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.edit_note_outlined),
                        label: const Text('Request Changes'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: onApprove,
                        icon: const Icon(Icons.check),
                        label: const Text('Approve'),
                      ),
                    ),
                  ],
                ),
              ],
              if (role == 'client' && estimate.isChangesRequested) ...[
                const SizedBox(height: 12),
                const Row(
                  children: [
                    Icon(Icons.schedule, size: 16),
                    SizedBox(width: 6),
                    Expanded(
                        child: Text(
                            'Change request sent. Waiting for revised estimate from owner.')),
                  ],
                ),
              ],
              if (role == 'owner') ...[
                if ((estimate.isPending || estimate.isChangesRequested) &&
                    !estimate.convertedToInvoice &&
                    !estimate.isArchived) ...[
                  const SizedBox(height: 12),
                  QuoteLinkSection(estimate: estimate),
                ],
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed:
                      isDownloadingEstimatePdf ? null : onDownloadEstimatePdf,
                  icon: isDownloadingEstimatePdf
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.download_outlined),
                  label: Text(quotedWith.isEmpty
                      ? 'Download Estimate PDF'
                      : 'Download Estimate PDF (${quotedWith.length + 1} properties)'),
                ),
                const SizedBox(height: 10),
                if (estimate.convertedToInvoice)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Converted to invoice${estimate.convertedInvoiceId == null ? '' : ': ${estimate.convertedInvoiceId}'}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: isDownloadingPdf ? null : onDownloadPdf,
                        icon: isDownloadingPdf
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.download_outlined),
                        label: Text(estimate.isCleanup &&
                                estimate.fallCleanup!.isTwoVisit
                            ? 'Download Visit 1 Invoice PDF'
                            : 'Download Invoice PDF'),
                      ),
                      if (estimate.isCleanup &&
                          estimate.fallCleanup!.isTwoVisit) ...[
                        const SizedBox(height: 8),
                        if (estimate.secondVisitInvoiceId == null)
                          FilledButton.icon(
                            onPressed: isInvoicingSecondVisit
                                ? null
                                : onInvoiceSecondVisit,
                            icon: isInvoicingSecondVisit
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2))
                                : const Icon(Icons.receipt_long_outlined),
                            label: const Text('Invoice Visit 2 (50%)'),
                          )
                        else
                          Text(
                            'Visit 2 invoiced: ${estimate.secondVisitInvoiceId}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                      ],
                    ],
                  )
                else ...[
                  if (estimate.isChangesRequested) ...[
                    FilledButton.icon(
                      onPressed: isRevising ? null : onReviseAndResend,
                      icon: isRevising
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.edit_outlined),
                      label: const Text('Revise & Re-send'),
                    ),
                  ] else if (estimate.isApproved) ...[
                    if (estimate.isScheduled)
                      OutlinedButton.icon(
                        onPressed: onViewInAppointments,
                        icon: const Icon(Icons.event_available,
                            size: 16, color: Colors.green),
                        label: const Text('View in Appointments'),
                      )
                    else
                      FilledButton.icon(
                        onPressed: isScheduling ? null : onScheduleWork,
                        icon: isScheduling
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.event_outlined),
                        label: const Text('Schedule Work'),
                      ),
                  ] else if (estimate.isPending) ...[
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: isEditing ? null : onEdit,
                            icon: isEditing
                                ? const SizedBox(
                                    width: 14,
                                    height: 14,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2))
                                : const Icon(Icons.edit_outlined),
                            label: const Text('Edit'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: onOwnerApprove,
                            icon: const Icon(Icons.phone_in_talk_outlined),
                            label: const Text('Approve (Phone/Text)'),
                          ),
                        ),
                      ],
                    ),
                    if (onMoveBackToDraft != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed:
                              isMovingBackToDraft ? null : onMoveBackToDraft,
                          icon: const Icon(Icons.undo, size: 18),
                          label: const Text('Move back to draft'),
                        ),
                      ),
                  ] else
                    FilledButton.icon(
                      onPressed: null,
                      icon: const Icon(Icons.swap_horiz),
                      label: const Text('Approval Required'),
                    ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _OwnerApprovalResult {
  const _OwnerApprovalResult({required this.method, required this.note});

  final String method;
  final String note;
}

enum _RecurrenceCadence { none, weekly, biweekly, monthly }

class _RecurrenceChoice {
  const _RecurrenceChoice({required this.cadence, required this.occurrences});

  final _RecurrenceCadence cadence;

  /// ignored when cadence == none
  final int occurrences;

  int? get cadenceDays => switch (cadence) {
        _RecurrenceCadence.weekly => 7,
        _RecurrenceCadence.biweekly => 14,
        _ =>
          null, // monthly is computed via DateTime month-add, not a fixed day count
      };
}

class _RecurrenceDialog extends StatefulWidget {
  const _RecurrenceDialog();

  @override
  State<_RecurrenceDialog> createState() => _RecurrenceDialogState();
}

class _RecurrenceDialogState extends State<_RecurrenceDialog> {
  _RecurrenceCadence _cadence = _RecurrenceCadence.none;
  int _occurrences = 4;

  void _submit() {
    Navigator.of(context).pop(
      _RecurrenceChoice(cadence: _cadence, occurrences: _occurrences),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Repeat This Job?'),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
                'Schedule this as a one-time job, or set up a recurring cadence.'),
            const SizedBox(height: 12),
            DropdownButtonFormField<_RecurrenceCadence>(
              initialValue: _cadence,
              decoration: const InputDecoration(
                  labelText: 'Repeat', border: OutlineInputBorder()),
              items: const [
                DropdownMenuItem(
                    value: _RecurrenceCadence.none,
                    child: Text("Don't repeat")),
                DropdownMenuItem(
                    value: _RecurrenceCadence.weekly, child: Text('Weekly')),
                DropdownMenuItem(
                    value: _RecurrenceCadence.biweekly,
                    child: Text('Every 2 weeks')),
                DropdownMenuItem(
                    value: _RecurrenceCadence.monthly, child: Text('Monthly')),
              ],
              onChanged: (value) =>
                  setState(() => _cadence = value ?? _RecurrenceCadence.none),
            ),
            if (_cadence != _RecurrenceCadence.none) ...[
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                initialValue: _occurrences,
                decoration: const InputDecoration(
                    labelText: 'Number of occurrences',
                    border: OutlineInputBorder()),
                items: [
                  for (final count in [2, 4, 6, 8, 12, 16, 26, 52])
                    DropdownMenuItem(value: count, child: Text('$count')),
                ],
                onChanged: (value) =>
                    setState(() => _occurrences = value ?? _occurrences),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Continue'),
        ),
      ],
    );
  }
}

/// optional step in the "Schedule Work" flow: pick a checklist template to
/// snapshot onto the new job, or skip entirely
class _ChecklistTemplatePickerDialog extends StatelessWidget {
  const _ChecklistTemplatePickerDialog();

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Attach a Checklist? (optional)'),
      content: SizedBox(
        width: 380,
        child: StreamBuilder<List<ChecklistTemplate>>(
          stream: ChecklistTemplateService.watchAllTemplates(),
          builder: (context, snapshot) {
            final templates = snapshot.data ?? const <ChecklistTemplate>[];
            if (templates.isEmpty) {
              return const Text('No checklist templates saved yet.');
            }
            return SizedBox(
              height: 240,
              child: ListView.builder(
                itemCount: templates.length,
                itemBuilder: (context, index) {
                  final template = templates[index];
                  return ListTile(
                    title: Text(template.name),
                    subtitle: Text(template.items.join(' · ')),
                    onTap: () => Navigator.of(context).pop(template),
                  );
                },
              ),
            );
          },
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Skip')),
      ],
    );
  }
}

class _OwnerApprovalDialog extends StatefulWidget {
  const _OwnerApprovalDialog();

  @override
  State<_OwnerApprovalDialog> createState() => _OwnerApprovalDialogState();
}

class _OwnerApprovalDialogState extends State<_OwnerApprovalDialog> {
  final _noteController = TextEditingController();
  String _method = 'phone';

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  void _submit() {
    Navigator.of(context).pop(_OwnerApprovalResult(
        method: _method, note: _noteController.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Approve on Client\'s Behalf'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('How did the client confirm approval?'),
            const SizedBox(height: 10),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'phone', label: Text('Phone call')),
                ButtonSegment(value: 'text', label: Text('Text message')),
              ],
              selected: {_method},
              onSelectionChanged: (selection) =>
                  setState(() => _method = selection.first),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _noteController,
              maxLines: 3,
              minLines: 2,
              decoration: const InputDecoration(
                labelText: 'Note (optional)',
                hintText: 'Example: Called client 6/12, confirmed verbally.',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Approve'),
        ),
      ],
    );
  }
}

class _RequestEstimateChangesDialog extends StatefulWidget {
  const _RequestEstimateChangesDialog();

  @override
  State<_RequestEstimateChangesDialog> createState() =>
      _RequestEstimateChangesDialogState();
}

class _RequestEstimateChangesDialogState
    extends State<_RequestEstimateChangesDialog> {
  final TextEditingController _controller = TextEditingController();
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) {
      return;
    }
    Navigator.of(context).pop(_controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Request Estimate Changes'),
      content: SizedBox(
        width: 460,
        child: Form(
          key: _formKey,
          child: TextFormField(
            controller: _controller,
            maxLines: 5,
            minLines: 3,
            decoration: const InputDecoration(
              labelText: 'What should be changed?',
              hintText:
                  'Example: Remove pressure washing and add window cleaning.',
              border: OutlineInputBorder(),
            ),
            validator: (value) {
              final text = (value ?? '').trim();
              if (text.isEmpty) {
                return 'Please describe the requested changes.';
              }
              if (text.length < 8) {
                return 'Please add a bit more detail.';
              }
              return null;
            },
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Send Request'),
        ),
      ],
    );
  }
}

/// result of [_ReviseEstimateDialog]; [fallCleanup] is set only when
/// revising a fall cleanup estimate
class _ReviseEstimateResult {
  const _ReviseEstimateResult(
      {required this.services,
      this.fallCleanup,
      this.discount,
      this.mowing,
      this.property});

  final List<InvoiceServiceItem> services;
  final PropertyRef? property;
  final FallCleanupDetails? fallCleanup;
  final MowingDetails? mowing;

  /// null means no discount
  final EstimateDiscount? discount;
}

class _ReviseEstimateDialog extends StatefulWidget {
  const _ReviseEstimateDialog({
    required this.estimateNumber,
    required this.currentVersion,
    required this.initialServices,
    this.initialFallCleanup,
    this.initialDiscount,
    this.initialMowing,
    this.initialProperty,
    this.client,
  });

  final PropertyRef? initialProperty;
  final ClientProfile? client;

  final String estimateNumber;
  final int currentVersion;
  final List<InvoiceServiceItem> initialServices;
  final FallCleanupDetails? initialFallCleanup;
  final MowingDetails? initialMowing;
  final EstimateDiscount? initialDiscount;

  @override
  State<_ReviseEstimateDialog> createState() => _ReviseEstimateDialogState();
}

class _ReviseEstimateDialogState extends State<_ReviseEstimateDialog> {
  final List<_ServiceRowController> _rows = [];
  late final FallCleanupFormController? _fallCleanupForm =
      widget.initialFallCleanup == null
          ? null
          : FallCleanupFormController(widget.initialFallCleanup);
  late final MowingFormController? _mowingForm = widget.initialMowing == null
      ? null
      : MowingFormController(widget.initialMowing);
  late final _discount = _DiscountController(widget.initialDiscount);
  late final _place = _PropertyChoice(
      client: widget.client,
      property: widget.initialProperty,
      lines: widget.initialServices);
  bool _isSaving = false;

  void _showError(String error) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(error)));

  Widget _propertyPicker({required bool allowSeveral}) => PropertyDropdown(
        options: _place.options,
        value: _place.valueFor(allowSeveral: allowSeveral),
        allowSeveral: allowSeveral,
        onChanged: (value) => setState(() => _place.select(value, _rows)),
      );

  @override
  void initState() {
    super.initState();
    if (widget.initialServices.isEmpty) {
      _rows.add(_ServiceRowController());
      return;
    }

    for (final item in widget.initialServices) {
      _rows.add(_ServiceRowController.fromItem(item));
    }
  }

  @override
  void dispose() {
    for (final row in _rows) {
      row.dispose();
    }
    _fallCleanupForm?.dispose();
    _mowingForm?.dispose();
    _discount.dispose();
    super.dispose();
  }

  void _addRow() {
    setState(() => _rows.add(_place.newRow(_rows)));
  }

  void _removeRow(int index) {
    if (_rows.length == 1) {
      return;
    }
    setState(() {
      final row = _rows.removeAt(index);
      row.dispose();
    });
  }

  void _submit({bool send = false}) {
    final fallCleanupForm = _fallCleanupForm;
    final mowingForm = _mowingForm;
    if (mowingForm != null) {
      final mowing = mowingForm.toDetails(
        onError: (error) => ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error))),
      );
      if (mowing == null) return;
      final oneTime = <InvoiceServiceItem>[];
      for (final row in _rows) {
        if (row.isBlank) continue;
        final item = row.toServiceItem();
        if (item == null) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Each one-time work row needs a name and a price (0 or more).')));
          return;
        }
        oneTime.add(item);
      }
      final placed =
          _place.apply(oneTime, allowSeveral: false, onError: _showError);
      if (placed == null) return;
      setState(() => _isSaving = true);
      Navigator.of(context).pop(_ReviseEstimateResult(
          services: placed.lines, property: placed.property, mowing: mowing));
      return;
    }
    final parsed = <InvoiceServiceItem>[];
    for (final row in _rows) {
      if (fallCleanupForm != null && row.isBlank) continue;
      final item = row.toServiceItem();
      if (item == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text(
                  'Each revised service needs a name and a price (0 or more).')),
        );
        return;
      }
      parsed.add(item);
    }

    FallCleanupDetails? fallCleanup;
    if (fallCleanupForm != null) {
      fallCleanup = fallCleanupForm.toDetails(
        onError: (error) => ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error))),
      );
      if (fallCleanup == null) return;
    }
    final discountError = _discount
        .validate(_discountCap(services: parsed, fallCleanup: fallCleanup));
    if (discountError != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(discountError)));
      return;
    }

    final placed = _place.apply(parsed,
        allowSeveral: fallCleanupForm == null, onError: _showError);
    if (placed == null) return;
    setState(() => _isSaving = true);
    Navigator.of(context).pop(_ReviseEstimateResult(
      services: placed.lines,
      property: placed.property,
      fallCleanup: fallCleanup,
      discount: _discount.discount,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final nextVersion = widget.currentVersion + 1;
    return AlertDialog(
      title: Text('Revise ${widget.estimateNumber} (v$nextVersion)'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: StreamBuilder<List<CommonService>>(
            stream: ServiceCatalogService.watchAllServices(),
            builder: (context, snapshot) {
              final catalog = snapshot.data ?? const <CommonService>[];
              if (_mowingForm != null) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _propertyPicker(allowSeveral: false),
                    MowingEditor(controller: _mowingForm!),
                    const SizedBox(height: 12),
                    Text('One-Time Work (optional)',
                        style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 8),
                    _ServiceRowList(
                      rows: _rows,
                      catalog: catalog,
                      onRemove: _removeRow,
                      onReorder: (oldIndex, newIndex) => setState(
                          () => _ServiceRowList.move(_rows, oldIndex, newIndex)),
                    ),
                    TextButton.icon(
                      onPressed: _isSaving ? null : _addRow,
                      icon: const Icon(Icons.add),
                      label: const Text('Add line item'),
                    ),
                    const SizedBox(height: 8),
                    _LiveEstimateTotal(rows: _rows, mowingForm: _mowingForm),
                  ],
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _propertyPicker(allowSeveral: _fallCleanupForm == null),
                  if (_fallCleanupForm != null) ...[
                    FallCleanupEditor(
                        key: ValueKey(_fallCleanupForm!.season),
                        controller: _fallCleanupForm!),
                    const SizedBox(height: 12),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text('Additional Work (optional)',
                          style: Theme.of(context).textTheme.titleSmall),
                    ),
                    const SizedBox(height: 8),
                  ],
                  _ServiceRowList(
                    rows: _rows,
                    properties: _place.lineOptions(
                        allowSeveral: _fallCleanupForm == null),
                    catalog: catalog,
                    onRemove: _removeRow,
                    onReorder: (oldIndex, newIndex) => setState(
                        () => _ServiceRowList.move(_rows, oldIndex, newIndex)),
                  ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: _isSaving ? null : _addRow,
                      icon: const Icon(Icons.add),
                      label: const Text('Add service'),
                    ),
                  ),
                  _DiscountEditor(controller: _discount),
                  const SizedBox(height: 8),
                  _LiveEstimateTotal(
                    rows: _rows,
                    fallCleanupForm: _fallCleanupForm,
                    discount: _discount,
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
              : const Text('Re-send Estimate'),
        ),
      ],
    );
  }
}

/// result of [_EditPendingEstimateDialog]: everything needed for
/// EstimateService.updateEstimate
class _EditEstimateResult {
  const _EditEstimateResult({
    required this.services,
    required this.notes,
    required this.terms,
    required this.depositPercent,
    required this.type,
    this.fallCleanup,
    this.mowing,
    this.discount,
    this.send = false,
    this.notifySms = false,
    this.property,
  });

  /// null = the client's own address, or each line has its own
  final PropertyRef? property;

  /// the template ([EstimateType]); can only change in review mode
  final String type;

  /// review mode: true = send to the client, false = save as draft
  final bool send;

  /// review mode: text the client that the estimate is ready
  final bool notifySms;

  final List<InvoiceServiceItem> services;
  final String notes;
  final String terms;
  final double? depositPercent;

  /// null means no discount
  final EstimateDiscount? discount;

  /// set only when editing a fall cleanup estimate
  final FallCleanupDetails? fallCleanup;

  /// set only when editing a mowing estimate
  final MowingDetails? mowing;
}

/// owner-only editor for a still-pending estimate (not yet approved/denied
/// by the client): services, notes, terms, and deposit — everything
/// EstimateService.updateEstimate can change. Reuses the same
/// _ServiceRowController/_ServiceRowEditor building blocks as the create
/// form and _ReviseEstimateDialog.
class _EditPendingEstimateDialog extends StatefulWidget {
  const _EditPendingEstimateDialog({
    required this.estimate,
    this.reviewMode = false,
    this.inGroup = false,
    this.clientName,
    this.clientCanReceiveSms = false,
    this.client,
  });

  final ClientProfile? client;

  final Estimate estimate;

  /// reviewing a draft before sending: adds the template picker, the "text
  /// the client" box, and Save draft / Send to client buttons
  final bool reviewMode;

  /// reviewing one of several drafts quoted together: it's only saved here,
  /// since they're all sent at once from the draft card
  final bool inGroup;
  final String? clientName;
  final bool clientCanReceiveSms;

  @override
  State<_EditPendingEstimateDialog> createState() =>
      _EditPendingEstimateDialogState();
}

class _EditPendingEstimateDialogState
    extends State<_EditPendingEstimateDialog> {
  final List<_ServiceRowController> _rows = [];
  late final _notesController =
      TextEditingController(text: widget.estimate.notes);
  late final _termsController =
      TextEditingController(text: widget.estimate.terms);
  late final _depositPercentController = TextEditingController(
      text: widget.estimate.depositPercent?.toStringAsFixed(0) ?? '');
  late bool _requireDeposit = widget.estimate.depositPercent != null;
  late final _discount = _DiscountController(widget.estimate.discount);
  late String _type = widget.estimate.isCleanup
      ? widget.estimate.fallCleanup!.season.type
      : widget.estimate.isMowing
          ? EstimateType.mowing
          : EstimateType.standard;
  late MowingFormController? _mowingForm = widget.estimate.isMowing
      ? MowingFormController(widget.estimate.mowing)
      : null;
  late FallCleanupFormController? _fallCleanupForm =
      widget.estimate.isCleanup
          ? FallCleanupFormController(widget.estimate.fallCleanup)
          : null;
  bool _notifySms = false;
  late final _place = _PropertyChoice(
      client: widget.client,
      property: widget.estimate.property,
      lines: widget.estimate.services);
  bool _isSaving = false;

  bool get _isStandard => _fallCleanupForm == null && _mowingForm == null;

  void _showError(String error) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(error)));

  Widget _propertyPicker({required bool allowSeveral}) => PropertyDropdown(
        options: _place.options,
        value: _place.valueFor(allowSeveral: allowSeveral),
        allowSeveral: allowSeveral,
        onChanged: (value) => setState(() => _place.select(value, _rows)),
      );

  /// review mode: switch templates the way the create form does, swapping
  /// in Fall Cleanup's policy terms when Terms is empty and clearing them
  /// again on the way back unless they were edited
  Future<void> _switchTemplate(String type) async {
    if (type == _type) return;
    final oldType = _type;
    setState(() {
      _type = type;
      _fallCleanupForm?.dispose();
      _fallCleanupForm = EstimateType.isCleanup(type)
          ? FallCleanupFormController(null, CleanupSeason.forType(type))
          : null;
      _mowingForm?.dispose();
      _mowingForm =
          type == EstimateType.mowing ? MowingFormController() : null;
    });
    var companyName = '';
    try {
      companyName = (await OwnerSettingsService.fetch()).companyName;
    } catch (_) {}
    if (!mounted) return;
    String? policyTermsFor(String t) => switch (t) {
          EstimateType.fallCleanup ||
          EstimateType.springCleanup =>
            CleanupSeason.forType(t)!.defaultTerms(companyName),
          EstimateType.mowing => MowingCatalog.defaultTerms(companyName),
          _ => null,
        };
    final terms = _termsController.text.trim();
    final oldTerms = policyTermsFor(oldType);
    if (oldTerms != null && terms == oldTerms.trim()) _termsController.clear();
    final newTerms = policyTermsFor(type);
    if (newTerms != null && _termsController.text.trim().isEmpty) {
      _termsController.text = newTerms;
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.estimate.services.isEmpty) {
      _rows.add(_ServiceRowController());
    } else {
      for (final item in widget.estimate.services) {
        _rows.add(_ServiceRowController.fromItem(item));
      }
    }
  }

  @override
  void dispose() {
    for (final row in _rows) {
      row.dispose();
    }
    _notesController.dispose();
    _termsController.dispose();
    _depositPercentController.dispose();
    _discount.dispose();
    _fallCleanupForm?.dispose();
    _mowingForm?.dispose();
    super.dispose();
  }

  void _addRow() {
    setState(() => _rows.add(_place.newRow(_rows)));
  }

  void _removeRow(int index) {
    if (_rows.length == 1) return;
    setState(() {
      final row = _rows.removeAt(index);
      row.dispose();
    });
  }

  void _submit({bool send = false}) {
    final fallCleanupForm = _fallCleanupForm;
    final mowingForm = _mowingForm;
    if (mowingForm != null) {
      final mowing = mowingForm.toDetails(
        onError: (error) => ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error))),
      );
      if (mowing == null) return;
      final oneTime = <InvoiceServiceItem>[];
      for (final row in _rows) {
        if (row.isBlank) continue;
        final item = row.toServiceItem();
        if (item == null) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Each one-time work row needs a name and a price (0 or more).')));
          return;
        }
        oneTime.add(item);
      }
      final placed =
          _place.apply(oneTime, allowSeveral: false, onError: _showError);
      if (placed == null) return;
      setState(() => _isSaving = true);
      Navigator.of(context).pop(_EditEstimateResult(
        services: placed.lines,
        property: placed.property,
        notes: _notesController.text,
        terms: _termsController.text,
        depositPercent: null,
        mowing: mowing,
        type: _type,
        send: send,
        notifySms: send && _notifySms,
      ));
      return;
    }
    final parsed = <InvoiceServiceItem>[];
    for (final row in _rows) {
      if (fallCleanupForm != null && row.isBlank) continue;
      final item = row.toServiceItem();
      if (item == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content:
                  Text('Each service needs a name and a price (0 or more).')),
        );
        return;
      }
      parsed.add(item);
    }

    FallCleanupDetails? fallCleanup;
    if (fallCleanupForm != null) {
      fallCleanup = fallCleanupForm.toDetails(
        onError: (error) => ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error))),
      );
      if (fallCleanup == null) return;
    }
    final discountError = _discount
        .validate(_discountCap(services: parsed, fallCleanup: fallCleanup));
    if (discountError != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(discountError)));
      return;
    }

    final placed = _place.apply(parsed,
        allowSeveral: _isStandard, onError: _showError);
    if (placed == null) return;
    setState(() => _isSaving = true);
    Navigator.of(context).pop(_EditEstimateResult(
      services: placed.lines,
      property: placed.property,
      notes: _notesController.text,
      terms: _termsController.text,
      depositPercent: _requireDeposit &&
              fallCleanupForm == null &&
              !widget.estimate.isDirectInvoice
          ? double.tryParse(_depositPercentController.text.trim())
          : null,
      fallCleanup: fallCleanup,
      discount: _discount.discount,
      type: _type,
      send: send,
      notifySms: send && _notifySms,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final review = widget.reviewMode;
    final asInvoice = widget.estimate.isDirectInvoice;
    final number = asInvoice
        ? Invoice.numberFromEstimate(widget.estimate.estimateNumber)
        : widget.estimate.estimateNumber;
    return AlertDialog(
      title: Text(review
          ? (asInvoice ? 'Review invoice $number' : 'Review $number')
          : 'Edit $number'),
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
                  if (review) ...[
                    Text(
                      asInvoice
                          ? 'This becomes invoice $number for '
                              '${widget.clientName ?? 'the client'} as soon as you create it, '
                              'with an approved estimate filed behind it automatically.'
                          : widget.inGroup
                              ? 'Quoted together with other properties. Save it here, '
                                  'then tap Send all on the draft.'
                              : '${widget.clientName ?? 'Client'} can\'t see this until '
                                  'you send it.',
                    ),
                    if (widget.estimate.isFromAssistant)
                      const Text('Drafted by Claude: check every line and price.'),
                    const SizedBox(height: 12),
                  ],
                  if (review && !asInvoice && !widget.inGroup) ...[
                    SegmentedButton<String>(
                      segments: [
                        for (final t in EstimateTemplate.all)
                          ButtonSegment(
                            value: t.key,
                            label: Text(t.label),
                            icon: Icon(t.icon),
                          ),
                      ],
                      selected: {_type},
                      onSelectionChanged: _isSaving
                          ? null
                          : (selection) => _switchTemplate(selection.first),
                    ),
                    const SizedBox(height: 12),
                  ],
                  _propertyPicker(allowSeveral: _isStandard),
                  if (_fallCleanupForm != null) ...[
                    FallCleanupEditor(
                        key: ValueKey(_fallCleanupForm!.season),
                        controller: _fallCleanupForm!),
                    const SizedBox(height: 12),
                    Text('Additional Work (optional)',
                        style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 8),
                  ],
                  if (_mowingForm != null) ...[
                    MowingEditor(controller: _mowingForm!),
                    const SizedBox(height: 12),
                    Text('One-Time Work (optional)',
                        style: Theme.of(context).textTheme.titleSmall),
                    const SizedBox(height: 8),
                  ],
                  ...[
                    _ServiceRowList(
                      rows: _rows,
                      properties:
                          _place.lineOptions(allowSeveral: _isStandard),
                      catalog: catalog,
                      onRemove: _removeRow,
                      onReorder: (oldIndex, newIndex) => setState(
                          () => _ServiceRowList.move(_rows, oldIndex, newIndex)),
                    ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: _isSaving ? null : _addRow,
                        icon: const Icon(Icons.add),
                        label: const Text('Add service'),
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  TextField(
                    controller: _notesController,
                    maxLines: 3,
                    minLines: 2,
                    decoration: const InputDecoration(
                        labelText: 'Notes (optional)',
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
                  if (_mowingForm == null) _DiscountEditor(controller: _discount),
                  if (_fallCleanupForm == null && _mowingForm == null && !asInvoice)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: _requireDeposit,
                      onChanged: (value) =>
                          setState(() => _requireDeposit = value ?? false),
                      title: const Text('Require a deposit to begin work'),
                    ),
                  if (_requireDeposit && _fallCleanupForm == null && _mowingForm == null)
                    TextField(
                      controller: _depositPercentController,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      decoration: const InputDecoration(
                        labelText: 'Deposit percentage',
                        border: OutlineInputBorder(),
                        suffixText: '%',
                      ),
                    ),
                  const SizedBox(height: 12),
                  _LiveEstimateTotal(
                    rows: _rows,
                    fallCleanupForm: _fallCleanupForm,
                    mowingForm: _mowingForm,
                    depositPercentController: _depositPercentController,
                    requireDeposit: _requireDeposit &&
                        _fallCleanupForm == null &&
                        _mowingForm == null,
                    discount: _mowingForm == null ? _discount : null,
                  ),
                  if (review && !widget.inGroup)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: _notifySms && widget.clientCanReceiveSms,
                      onChanged: widget.clientCanReceiveSms
                          ? (value) => setState(() => _notifySms = value ?? false)
                          : null,
                      title: Text(asInvoice
                          ? 'Text the client that the invoice is ready'
                          : 'Text the client that this estimate is ready'),
                      subtitle: widget.clientCanReceiveSms
                          ? null
                          : const Text(
                              'Not available: no phone on file or they haven\'t agreed to texts.'),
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
        if (review && !widget.inGroup)
          OutlinedButton(
            onPressed: _isSaving ? null : () => _submit(),
            child: const Text('Save draft'),
          ),
        FilledButton(
          onPressed: _isSaving ? null : () => _submit(send: review && !widget.inGroup),
          child: _isSaving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : Text(review
                  ? (asInvoice
                      ? 'Create invoice'
                      : widget.inGroup
                          ? 'Save draft'
                          : 'Send to client')
                  : 'Save'),
        ),
      ],
    );
  }
}

/// owner-only card for a draft in the "Drafts to review" section: what the
/// draft says, plus Review & Send and Delete. A draft is invisible to the
/// client until it's sent from the review dialog.
class _DraftEstimateCard extends StatelessWidget {
  const _DraftEstimateCard({
    required this.estimate,
    required this.clientName,
    required this.isHighlighted,
    required this.isBusy,
    required this.onReview,
    required this.onDelete,
    required this.onSendAll,
    this.quotedWith = const [],
  });

  final Estimate estimate;

  /// the other drafts quoted together with this one (several properties)
  final List<String> quotedWith;
  final VoidCallback onSendAll;
  final String clientName;
  final bool isHighlighted;
  final bool isBusy;
  final VoidCallback onReview;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fallCleanup = estimate.fallCleanup;
    final money = NumberFormat.simpleCurrency();
    final mowing = estimate.mowing;
    final String totalText;
    if (fallCleanup != null && !fallCleanup.hasPackage) {
      totalText = 'Client picks a package';
    } else if (mowing != null) {
      totalText = mowing.hasFrequency
          ? '${money.format(estimate.total)} per mow'
          : 'Client picks weekly or every other week';
    } else {
      totalText = money.format(estimate.total) +
          (fallCleanup?.hasUponRequestSelected == true
              ? ' + items upon request'
              : '');
    }
    final lines = mowing != null
        ? [
            for (final o in MowingCatalog.frequencies)
              if (mowing.frequencyPrices[o.key] != null)
                ('${o.name} (per mow)', money.format(mowing.frequencyPrices[o.key])),
            for (final o in MowingCatalog.addOns)
              ('${o.name} (add-on)',
                  mowing.addOnPrices[o.key] == null
                      ? 'Quote later'
                      : '+${money.format(mowing.addOnPrices[o.key])}'),
            for (final s in estimate.services) ('${s.name} (one-time)', s.priceLabel),
          ]
        : estimate.isCleanup
        ? [
            for (final line in fallCleanup!.selectedLines)
              (line.option.name,
                  line.price == null ? 'Upon Request' : money.format(line.price)),
            for (final s in estimate.services) (s.name, s.priceLabel),
          ]
        : [
            for (final group in PropertySplit.groups(estimate.services))
              for (final s in group.lines)
                (group.property == null ? s.name : '${group.label}: ${s.name}',
                    s.priceLabel),
          ];

    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        border: isHighlighted
            ? Border.all(color: theme.colorScheme.primary, width: 2)
            : Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                      estimate.isDirectInvoice
                          ? Invoice.numberFromEstimate(estimate.estimateNumber)
                          : estimate.estimateNumber,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700)),
                  Chip(
                    label: Text(estimate.isDirectInvoice ? 'Invoice draft' : 'Draft'),
                    visualDensity: VisualDensity.compact,
                  ),
                  if (estimate.isFromAssistant)
                    const Chip(
                      avatar: Icon(Icons.smart_toy_outlined, size: 16),
                      label: Text('From Claude'),
                      visualDensity: VisualDensity.compact,
                    ),
                  if (!estimate.isDirectInvoice)
                    Chip(
                      label: Text(EstimateTemplate.of(estimate.type).label),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(clientName, style: theme.textTheme.bodyLarge),
              if (estimate.property != null)
                Text(estimate.property!.address,
                    style: theme.textTheme.bodySmall),
              if (quotedWith.isNotEmpty)
                Text('Quoted together with ${quotedWith.join(', ')}',
                    style: theme.textTheme.bodySmall),
              const SizedBox(height: 8),
              if (estimate.isCleanup && !fallCleanup!.hasPackage)
                Text('Menu: the client picks a package when approving.',
                    style: theme.textTheme.bodySmall),
              for (final (name, price) in lines.take(8))
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Row(
                    children: [
                      Expanded(
                          child: Text(name,
                              maxLines: 1, overflow: TextOverflow.ellipsis)),
                      Text(price),
                    ],
                  ),
                ),
              if (lines.length > 8)
                Text('+ ${lines.length - 8} more',
                    style: theme.textTheme.bodySmall),
              if (estimate.discount != null)
                Text(
                    estimate.discountAmount > 0
                        ? '${estimate.discount!.label}: -${money.format(estimate.discountAmount)}'
                        : estimate.discount!.offText,
                    style: theme.textTheme.bodySmall),
              const SizedBox(height: 6),
              Text('Total: $totalText',
                  style: theme.textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w700)),
              if (estimate.notes.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text('Notes: ${estimate.notes}',
                    maxLines: 3, overflow: TextOverflow.ellipsis),
              ],
              const SizedBox(height: 12),
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: isBusy ? null : onDelete,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('Delete'),
                  ),
                  if (quotedWith.isNotEmpty) ...[
                    const SizedBox(width: 10),
                    OutlinedButton(
                      onPressed: isBusy ? null : onReview,
                      child: const Text('Review'),
                    ),
                  ],
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: isBusy
                          ? null
                          : quotedWith.isEmpty
                              ? onReview
                              : onSendAll,
                      icon: isBusy
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.send_outlined),
                      label: Text(estimate.isDirectInvoice
                          ? 'Review & Create Invoice'
                          : quotedWith.isEmpty
                              ? 'Review & Send'
                              : 'Send all ${quotedWith.length + 1}'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              InternalNotesSection(
                entityType: InternalNoteEntityType.estimate,
                entityId: estimate.id,
                role: 'owner',
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// running total shown just above the send/save button while composing an
/// estimate, updating on every keystroke. Rows that aren't complete yet just
/// count as $0. A fall cleanup estimate follows the same rules the client
/// will see: no package picked means there's no total yet, and a picked
/// "Upon Request" item adds "+ items upon request".
class _LiveEstimateTotal extends StatelessWidget {
  const _LiveEstimateTotal({
    required this.rows,
    this.fallCleanupForm,
    this.mowingForm,
    this.depositPercentController,
    this.requireDeposit = false,
    this.discount,
    this.propertyId,
    this.title = 'Current total',
  });

  /// count only the lines for this property
  final String? propertyId;
  final String title;

  final List<_ServiceRowController> rows;
  final FallCleanupFormController? fallCleanupForm;

  /// a mowing estimate: the total is one mow, from its options only
  final MowingFormController? mowingForm;
  final TextEditingController? depositPercentController;
  final bool requireDeposit;

  /// standard estimates only
  final _DiscountController? discount;

  @override
  Widget build(BuildContext context) {
    final fallCleanupForm = this.fallCleanupForm;
    final mowingForm = this.mowingForm;
    return ListenableBuilder(
      listenable: Listenable.merge([
        for (final row in rows) row.priceChanges,
        if (fallCleanupForm != null) fallCleanupForm.changes,
        if (mowingForm != null) mowingForm.changes,
        if (depositPercentController != null) depositPercentController,
        if (discount != null) discount!.changes,
      ]),
      builder: (context, _) {
        final rowsTotal = rows
            .where((row) => propertyId == null || row.propertyId == propertyId)
            .fold<double>(0, (sum, row) => sum + (row.computedPrice ?? 0));
        final details = fallCleanupForm?.liveDetails();
        final theme = Theme.of(context);

        String totalText;
        String? detail;
        final mowing = mowingForm?.liveDetails();
        if (mowing != null) {
          if (!mowing.hasFrequency) {
            totalText = '—';
            detail = 'No frequency picked: the client chooses weekly or every '
                'other week on their quote.';
          } else {
            totalText = '\$${mowing.perMow.toStringAsFixed(2)} per mow'
                '${mowing.hasUponRequestSelected ? ' + items priced later' : ''}';
            detail = 'Season ${mowing.seasonText}. Billed after each mow; last mow free.';
          }
          if (rowsTotal > 0) {
            detail = '$detail\nOne-time work: \$${rowsTotal.toStringAsFixed(2)}, '
                'billed with the first mow.';
          }
        } else if (details == null) {
          final liveDiscount = discount?.discount;
          final discountAmount = liveDiscount?.amountFor(rowsTotal) ?? 0;
          final total = rowsTotal - discountAmount;
          totalText = '\$${total.toStringAsFixed(2)}';
          final lines = <String>[
            if (discountAmount > 0)
              'Subtotal \$${rowsTotal.toStringAsFixed(2)} · '
                  '${liveDiscount!.label} -\$${discountAmount.toStringAsFixed(2)}',
          ];
          final percent =
              double.tryParse(depositPercentController?.text.trim() ?? '');
          if (requireDeposit && percent != null) {
            lines.add('Deposit (${percent.toStringAsFixed(0)}%): '
                '\$${(total * percent / 100).toStringAsFixed(2)}');
          }
          if (lines.isNotEmpty) detail = lines.join('\n');
        } else if (!details.hasPackage) {
          totalText = '—';
          final liveDiscount = discount?.discount;
          detail = 'No package picked: the client will choose, so the '
              'estimate shows "Your total depends on the options you choose."'
              '${liveDiscount == null ? '' : '\n${liveDiscount.offText} applies to whatever they pick.'}';
        } else {
          final known = details.selectedLines
                  .fold<double>(0, (sum, line) => sum + (line.price ?? 0)) +
              rowsTotal;
          final liveDiscount = discount?.discount;
          final discountAmount = liveDiscount?.amountFor(known) ?? 0;
          final total = known - discountAmount;
          totalText = '\$${total.toStringAsFixed(2)}'
              '${details.hasUponRequestSelected ? ' + items upon request' : ''}';
          final lines = <String>[
            if (discountAmount > 0)
              'Subtotal \$${known.toStringAsFixed(2)} · '
                  '${liveDiscount!.label} -\$${discountAmount.toStringAsFixed(2)}',
            if (details.isTwoVisit && !details.hasUponRequestSelected)
              'Billed 50% after each visit (\$${(total / 2).toStringAsFixed(2)} per visit)',
          ];
          if (lines.isNotEmpty) detail = lines.join('\n');
        }

        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Row(
                children: [
                  Text(title, style: theme.textTheme.titleSmall),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      totalText,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              if (detail != null) ...[
                const SizedBox(height: 4),
                Text(detail,
                    textAlign: TextAlign.end, style: theme.textTheme.bodySmall),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// the most a flat discount may take off: the services subtotal, or for a
/// fall cleanup the picked options plus additional work. Null (no cap
/// checked) for a fall cleanup with no package picked yet, since the client
/// hasn't chosen what the discount comes off of; [EstimateDiscount.amountFor]
/// still caps it at whatever they pick.
double? _discountCap({
  required List<InvoiceServiceItem> services,
  FallCleanupDetails? fallCleanup,
}) {
  if (fallCleanup == null) {
    return services.fold<double>(0, (sum, item) => sum + item.price);
  }
  return fallCleanup.hasPackage ? fallCleanup.knownTotal(services) : null;
}

/// form state for an estimate's optional discount: on/off, flat vs percent,
/// and the amount. [changes] drives the live total.
class _DiscountController {
  _DiscountController([EstimateDiscount? initial])
      : enabled = ValueNotifier(initial != null),
        type = ValueNotifier(initial?.type ?? EstimateDiscount.flat),
        valueController = TextEditingController(
            text: initial == null ? '' : _formatValue(initial.value));

  final ValueNotifier<bool> enabled;
  final ValueNotifier<String> type;
  final TextEditingController valueController;

  Listenable get changes => Listenable.merge([enabled, type, valueController]);

  static String _formatValue(double value) => value == value.roundToDouble()
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(2);

  /// the discount as currently entered; null when off or not a positive number
  EstimateDiscount? get discount {
    if (!enabled.value) return null;
    final value = double.tryParse(valueController.text.trim());
    if (value == null || value <= 0) return null;
    return EstimateDiscount(type: type.value, value: value);
  }

  /// an error message to show, or null if the discount is valid (or off)
  /// [subtotal] null skips the "more than the subtotal" check
  String? validate(double? subtotal) {
    if (!enabled.value) return null;
    final value = double.tryParse(valueController.text.trim());
    if (value == null || value <= 0) {
      return 'Enter a discount greater than 0, or uncheck "Apply a discount".';
    }
    if (type.value == EstimateDiscount.percent && value > 100) {
      return 'A percentage discount can\'t be more than 100%.';
    }
    if (subtotal != null &&
        type.value == EstimateDiscount.flat &&
        value > subtotal) {
      return 'The discount can\'t be more than the subtotal '
          '(\$${subtotal.toStringAsFixed(2)}).';
    }
    return null;
  }

  void reset() {
    enabled.value = false;
    type.value = EstimateDiscount.flat;
    valueController.clear();
  }

  void dispose() {
    enabled.dispose();
    type.dispose();
    valueController.dispose();
  }
}

/// "Apply a discount" checkbox plus a $ / % toggle and amount field
class _DiscountEditor extends StatelessWidget {
  const _DiscountEditor({required this.controller});

  final _DiscountController controller;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([controller.enabled, controller.type]),
      builder: (context, _) {
        final isPercent = controller.type.value == EstimateDiscount.percent;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: controller.enabled.value,
              onChanged: (value) => controller.enabled.value = value ?? false,
              title: const Text('Apply a discount'),
            ),
            if (controller.enabled.value) ...[
              Row(
                children: [
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(
                          value: EstimateDiscount.flat, label: Text('\$')),
                      ButtonSegment(
                          value: EstimateDiscount.percent, label: Text('%')),
                    ],
                    selected: {controller.type.value},
                    showSelectedIcon: false,
                    onSelectionChanged: (selection) =>
                        controller.type.value = selection.first,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: controller.valueController,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true),
                      decoration: InputDecoration(
                        labelText: isPercent
                            ? 'Discount percentage'
                            : 'Discount amount',
                        border: const OutlineInputBorder(),
                        prefixText: isPercent ? null : '\$',
                        suffixText: isPercent ? '%' : null,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ],
        );
      },
    );
  }
}

/// which property an estimate or invoice form is for: one of the client's,
/// or "several" with each line picking its own (standard line items only)
class _PropertyChoice {
  _PropertyChoice(
      {this.client,
      PropertyRef? property,
      List<InvoiceServiceItem> lines = const []})
      : _used = [property, for (final line in lines) line.property],
        _value =
            PropertySplit.hasSeveral(lines) ? severalProperties : property?.id;

  ClientProfile? client;

  /// already on the document, even if since removed from the client
  List<PropertyRef?> _used;
  String? _value;

  List<ClientProperty> get options =>
      PropertyDropdown.optionsFor(client, _used);

  String? valueFor({required bool allowSeveral}) {
    final options = this.options;
    if (allowSeveral && _value == severalProperties && options.length > 1) {
      return severalProperties;
    }
    if (options.any((o) => o.id == _value)) return _value;
    return options.isEmpty ? null : options.first.id;
  }

  /// the choices for each line's own picker; empty when lines don't have one
  List<ClientProperty> lineOptions({required bool allowSeveral}) =>
      valueFor(allowSeveral: allowSeveral) == severalProperties
          ? options
          : const [];

  void select(String? value, List<_ServiceRowController> rows) {
    if (value == severalProperties) {
      final before = valueFor(allowSeveral: false);
      for (final row in rows) {
        row.propertyId ??= before;
      }
    }
    _value = value;
  }

  void reset(ClientProfile? next, List<_ServiceRowController> rows) {
    client = next;
    _used = const [];
    _value = null;
    for (final row in rows) {
      row.propertyId = null;
    }
  }

  /// a blank line, for the same property as the one above it
  _ServiceRowController newRow(List<_ServiceRowController> rows) =>
      _ServiceRowController()
        ..propertyId = rows.isEmpty ? null : rows.last.propertyId;

  /// the lines and document property to save, or null after [onError]
  ({List<InvoiceServiceItem> lines, PropertyRef? property})? apply(
      List<InvoiceServiceItem> services,
      {required bool allowSeveral,
      required void Function(String error) onError}) {
    final options = this.options;
    PropertyRef? find(String? id) =>
        options.where((o) => o.id == id).firstOrNull?.ref;
    final value = valueFor(allowSeveral: allowSeveral);
    if (value == severalProperties) {
      final tagged = <InvoiceServiceItem>[];
      for (final item in services) {
        final ref = find(item.property?.id);
        if (ref == null) {
          onError('Pick a property for "${item.name}".');
          return null;
        }
        tagged.add(item.withProperty(ref));
      }
      return PropertySplit.normalize(tagged, null);
    }
    final needed = options.length > 1 ||
        (client?.hasSeparateBilling ?? false) ||
        _used.any((ref) => ref != null);
    return (
      lines: [for (final item in services) item.withProperty(null)],
      property: needed ? find(value) : null,
    );
  }
}

class _ServiceRowController {
  _ServiceRowController({
    String name = '',
    String description = '',
    String price = '',
    String quantity = '',
    String unit = '',
    bool isPerUnit = false,
  })  : _perUnit = ValueNotifier<bool>(isPerUnit),
        nameController = TextEditingController(text: name),
        descriptionController = TextEditingController(text: description),
        priceController = TextEditingController(text: price),
        quantityController = TextEditingController(text: quantity),
        unitController = TextEditingController(text: unit);

  /// reconstruct a row from an existing service item (used by the revise dialog)
  factory _ServiceRowController.fromItem(InvoiceServiceItem item) {
    return _ServiceRowController(
      name: item.name,
      description: item.description,
      price: item.isPerUnit
          ? item.unitPrice!.toStringAsFixed(2)
          : item.price.toStringAsFixed(2),
      quantity: item.quantity?.toString() ?? '',
      unit: item.unit ?? '',
      isPerUnit: item.isPerUnit,
    )..propertyId = item.property?.id;
  }

  final TextEditingController nameController;
  final TextEditingController descriptionController;

  /// which property this line is for, on a form covering several
  final ValueNotifier<String?> _property = ValueNotifier(null);
  String? get propertyId => _property.value;
  set propertyId(String? value) => _property.value = value;

  /// flat price, or price-per-unit when [isPerUnit] is true
  final TextEditingController priceController;
  final TextEditingController quantityController;
  final TextEditingController unitController;

  /// a notifier (not a plain bool) so the live total also updates when the
  /// flat/per-unit toggle flips, not just on typing
  final ValueNotifier<bool> _perUnit;
  bool get isPerUnit => _perUnit.value;
  set isPerUnit(bool value) => _perUnit.value = value;

  /// anything that changes this row's price
  Listenable get priceChanges =>
      Listenable.merge([_perUnit, _property, priceController, quantityController]);

  /// nothing typed in at all (an unused Additional Work row)
  bool get isBlank =>
      nameController.text.trim().isEmpty &&
      descriptionController.text.trim().isEmpty &&
      priceController.text.trim().isEmpty;

  double? get computedPrice {
    if (isPerUnit) {
      final unitPrice = double.tryParse(priceController.text.trim());
      final qty = double.tryParse(quantityController.text.trim());
      if (unitPrice == null || qty == null) return null;
      return unitPrice * qty;
    }
    return double.tryParse(priceController.text.trim());
  }

  /// populate this row's fields from a saved catalog entry
  void applyCatalogEntry(CommonService entry) {
    nameController.text = entry.name;
    descriptionController.text = entry.description;
    if (entry.isPerUnit) {
      isPerUnit = true;
      priceController.text = entry.unitPrice!.toStringAsFixed(2);
      unitController.text = entry.unit ?? '';
      quantityController.clear();
    } else {
      isPerUnit = false;
      priceController.text = (entry.flatPrice ?? 0).toStringAsFixed(2);
      unitController.clear();
      quantityController.clear();
    }
  }

  InvoiceServiceItem? toServiceItem() {
    final name = nameController.text.trim();
    final total = computedPrice;
    if (name.isEmpty || total == null || total < 0) return null;
    return InvoiceServiceItem(
      name: name,
      description: descriptionController.text.trim(),
      price: total,
      unitPrice:
          isPerUnit ? double.tryParse(priceController.text.trim()) : null,
      quantity:
          isPerUnit ? double.tryParse(quantityController.text.trim()) : null,
      unit: isPerUnit ? unitController.text.trim() : null,
      // the address is filled in by _PropertyChoice.apply
      property: PropertyRef.from(propertyId, ''),
    );
  }

  void dispose() {
    nameController.dispose();
    descriptionController.dispose();
    priceController.dispose();
    quantityController.dispose();
    unitController.dispose();
    _perUnit.dispose();
    _property.dispose();
  }
}

/// the service rows of an estimate form, each with move-up/move-down
/// buttons. The owner keeps [rows] and applies [onReorder] in its setState;
/// row order is the line-item order on the estimate, PDF, and invoice.
/// (Not a ReorderableListView: shrink-wrapped inside these scrolling forms,
/// its drag animation crashes the page's LayoutBuilder.)
class _ServiceRowList extends StatelessWidget {
  const _ServiceRowList({
    required this.rows,
    required this.catalog,
    required this.onRemove,
    required this.onReorder,
    this.properties = const [],
  });

  /// when not empty, each line picks which of these it's for
  final List<ClientProperty> properties;
  final List<_ServiceRowController> rows;
  final List<CommonService> catalog;
  final void Function(int index) onRemove;

  /// [newIndex] is the row's final position
  final void Function(int oldIndex, int newIndex) onReorder;

  /// move a row in place, for owners' onReorder handlers
  static void move(
      List<_ServiceRowController> rows, int oldIndex, int newIndex) {
    rows.insert(newIndex, rows.removeAt(oldIndex));
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < rows.length; i++)
          _ServiceRowEditor(
            key: ObjectKey(rows[i]),
            row: rows[i],
            onRemove: () => onRemove(i),
            catalog: catalog,
            properties: properties,
            reorderButtons: rows.length > 1
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        onPressed: i == 0 ? null : () => onReorder(i, i - 1),
                        icon: const Icon(Icons.keyboard_arrow_up),
                        tooltip: 'Move up',
                        visualDensity: VisualDensity.compact,
                      ),
                      IconButton(
                        onPressed: i == rows.length - 1
                            ? null
                            : () => onReorder(i, i + 1),
                        icon: const Icon(Icons.keyboard_arrow_down),
                        tooltip: 'Move down',
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  )
                : null,
          ),
      ],
    );
  }
}

/// shared per-row editor used by both the create-estimate form and the
/// revise dialog: name (with catalog-search autocomplete), description,
/// flat-vs-per-unit toggle, and a "save to catalog" shortcut.
class _ServiceRowEditor extends StatefulWidget {
  const _ServiceRowEditor({
    super.key,
    required this.row,
    required this.onRemove,
    required this.catalog,
    this.properties = const [],
    this.reorderButtons,
  });

  final List<ClientProperty> properties;

  final _ServiceRowController row;
  final VoidCallback onRemove;
  final List<CommonService> catalog;

  /// move-up/down buttons shown before the name field when there's more
  /// than one row
  final Widget? reorderButtons;

  @override
  State<_ServiceRowEditor> createState() => _ServiceRowEditorState();
}

class _ServiceRowEditorState extends State<_ServiceRowEditor> {
  Timer? _debounce;
  List<CommonService> _suggestions = const [];

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _onNameChanged(String value) {
    _debounce?.cancel();
    final query = value.trim();
    if (query.isEmpty) {
      setState(() => _suggestions = const []);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() {
        _suggestions = ServiceCatalogService.searchServices(
          services: widget.catalog,
          query: query,
          limit: 8,
        );
      });
    });
  }

  void _pickSuggestion(CommonService entry) {
    setState(() {
      widget.row.applyCatalogEntry(entry);
      _suggestions = const [];
    });
  }

  Future<void> _saveToCatalog() async {
    final name = widget.row.nameController.text.trim();
    final price = double.tryParse(widget.row.priceController.text.trim());
    if (name.isEmpty || price == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content:
                Text('Add a name and price before saving to common services.')),
      );
      return;
    }
    try {
      await ServiceCatalogService.saveService(
        name: name,
        description: widget.row.descriptionController.text.trim(),
        unit:
            widget.row.isPerUnit ? widget.row.unitController.text.trim() : null,
        unitPrice: widget.row.isPerUnit ? price : null,
        flatPrice: widget.row.isPerUnit ? null : price,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Saved "$name" to common services.')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Failed to save: $error')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).dividerColor),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PropertyDropdown(
            options: widget.properties,
            value: row.propertyId,
            onChanged: (value) => setState(() => row.propertyId = value),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (widget.reorderButtons != null) widget.reorderButtons!,
              Expanded(
                child: TextField(
                  controller: row.nameController,
                  decoration: const InputDecoration(
                      labelText: 'Service name', border: OutlineInputBorder()),
                  onChanged: _onNameChanged,
                ),
              ),
              IconButton(
                onPressed: _saveToCatalog,
                icon: const Icon(Icons.bookmark_add_outlined),
                tooltip: 'Save to common services',
              ),
              IconButton(
                onPressed: widget.onRemove,
                icon: const Icon(Icons.remove_circle_outline),
                tooltip: 'Remove service',
              ),
            ],
          ),
          if (_suggestions.isNotEmpty)
            Card(
              margin: EdgeInsets.zero,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _suggestions.length,
                  itemBuilder: (context, index) {
                    final entry = _suggestions[index];
                    return ListTile(
                      dense: true,
                      title: Text(entry.name),
                      subtitle: Text(
                        entry.isPerUnit
                            ? '\$${entry.unitPrice!.toStringAsFixed(2)} / ${entry.unit?.isEmpty ?? true ? 'unit' : entry.unit}'
                            : '\$${(entry.flatPrice ?? 0).toStringAsFixed(2)} flat',
                      ),
                      onTap: () => _pickSuggestion(entry),
                    );
                  },
                ),
              ),
            ),
          const SizedBox(height: 8),
          TextField(
            controller: row.descriptionController,
            maxLines: 2,
            minLines: 1,
            decoration: const InputDecoration(
                labelText: 'Description (optional)',
                border: OutlineInputBorder()),
          ),
          const SizedBox(height: 8),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('Flat price')),
              ButtonSegment(value: true, label: Text('Price per unit')),
            ],
            selected: {row.isPerUnit},
            onSelectionChanged: (selection) =>
                setState(() => row.isPerUnit = selection.first),
          ),
          const SizedBox(height: 8),
          if (row.isPerUnit)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: row.priceController,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                        labelText: 'Price per unit',
                        border: OutlineInputBorder()),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: row.quantityController,
                    keyboardType:
                        const TextInputType.numberWithOptions(decimal: true),
                    decoration: const InputDecoration(
                        labelText: 'Quantity', border: OutlineInputBorder()),
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: row.unitController,
                    decoration: const InputDecoration(
                        labelText: 'Unit (e.g. ft)',
                        border: OutlineInputBorder()),
                  ),
                ),
              ],
            )
          else
            TextField(
              controller: row.priceController,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(
                  labelText: 'Price', border: OutlineInputBorder()),
            ),
          if (row.isPerUnit) ...[
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: Text(
                row.computedPrice == null
                    ? 'Total: —'
                    : 'Total: \$${row.computedPrice!.toStringAsFixed(2)}',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
