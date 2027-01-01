/// made with help of chatgpt 4.0, prompt: help me create a Flutter service that manages estimate data in Firestore with real-time updates and status tracking
library;

import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/client_property.dart';
import '../../models/estimate.dart';
import '../../models/fall_cleanup.dart';
import '../../models/mowing.dart';
import '../../models/property_quote.dart';
import '../../models/invoice.dart';
import 'invoice_service.dart';
import 'owner_settings_service.dart';
import 'estimate_link_service.dart';
import 'shared_snapshots.dart';

/// manages estimate data in firestore with real-time updates and status tracking
class EstimateService {
  EstimateService._();

  static final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  static final CollectionReference<Map<String, dynamic>> _collection =
      _firestore.collection('estimates');
  static final DocumentReference<Map<String, dynamic>> _ownerSettingsDoc =
      _firestore.collection('owner_settings').doc('default');

  /// standard: the sum of the line items; fall cleanup: selected options
  /// plus additional work rows. Either way, less any discount.
  static double _totalFor(List<InvoiceServiceItem> services,
      FallCleanupDetails? fallCleanup, EstimateDiscount? discount,
      [MowingDetails? mowing]) {
    // a mowing estimate's total is one mow; its line items are one-time
    // work billed with the first mow, and it takes no discount
    if (mowing != null) return mowing.perMow;
    final subtotal = fallCleanup != null
        ? fallCleanup.knownTotal(services)
        : services.fold<double>(
            0, (runningTotal, item) => runningTotal + item.price);
    return subtotal - (discount?.amountFor(subtotal) ?? 0);
  }

  /// the stored cleanup fields: a fall or spring cleanup's details go under
  /// its own field (`fallCleanup` / `springCleanup`); the other is cleared
  static Map<String, dynamic> _cleanupFields(FallCleanupDetails? details) => {
        for (final season in CleanupSeason.all)
          season.detailsField:
              details?.season == season ? details!.toMap() : null,
      };

  /// which property it's for; null clears it (see PropertySplit.normalize)
  static Map<String, dynamic> _propertyFields(PropertyRef? property) =>
      {'propertyId': property?.id, 'propertyAddress': property?.address};

  static String _formatEstimateNumber(int n) =>
      'EST-${n.toString().padLeft(4, '0')}';

  /// preview the next estimate number without consuming it (used to prefill the create form)
  static Future<String> peekNextEstimateNumber() async {
    final snapshot = await _ownerSettingsDoc.get();
    final current =
        (snapshot.data()?['next_estimate_number'] as num?)?.toInt() ?? 1;
    return _formatEstimateNumber(current);
  }

  /// atomically read-and-increment the next estimate number counter
  static Future<String> consumeNextEstimateNumber() async =>
      _formatEstimateNumber(await _consumeNumbers(1));

  /// takes [count] numbers in a row; returns the first
  static Future<int> _consumeNumbers(int count) {
    return _firestore.runTransaction<int>((transaction) async {
      final snapshot = await transaction.get(_ownerSettingsDoc);
      final current =
          (snapshot.data()?['next_estimate_number'] as num?)?.toInt() ?? 1;
      transaction.set(
        _ownerSettingsDoc,
        {'next_estimate_number': current + count},
        SetOptions(merge: true),
      );
      return current;
    });
  }

  /// every status a sent (non-draft) estimate can have. A non-owner's query
  /// must filter on these: firestore.rules only lets the owner read drafts,
  /// and a list query that could return one is rejected as a whole.
  static const sentStatuses = <String>[
    InvoiceStatus.pending,
    InvoiceStatus.sent,
    InvoiceStatus.approved,
    InvoiceStatus.denied,
    InvoiceStatus.changesRequested,
    InvoiceStatus.paid,
  ];

  /// listen to real-time estimate updates, filtered by role and clientId.
  /// Drafts (owner-only, not sent yet) are left out unless [includeDrafts],
  /// so stats, reports and job lists never count them.
  static Stream<List<Estimate>> watchEstimates(
      {required String role, String? clientId, bool includeDrafts = false}) {
    Query<Map<String, dynamic>> query = _collection;
    if (role == 'client' && clientId != null && clientId.trim().isNotEmpty) {
      query = query.where('clientId', isEqualTo: clientId.trim());
    }
    if (role != 'owner') {
      query = query.where('status', whereIn: sentStatuses);
    }

    return query.sharedSnapshots().map((snapshot) {
      final estimates = snapshot.docs
          .map((doc) {
            final data = doc.data();
            return Estimate.fromMap({...data, 'id': doc.id});
          })
          .where((e) => role == 'owner' || !e.isArchived)
          .where((e) => includeDrafts || !e.isDraft)
          .toList();
      estimates.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return estimates;
    });
  }

  /// owner: send a draft to the client. Saves the reviewed contents first,
  /// then flips status to pending, which is when the client can first read
  /// it. Links the source request, if any, the same way converting a request
  /// in the app does.
  static Future<void> sendDraft({
    required Estimate draft,
    required String type,
    required List<InvoiceServiceItem> services,
    required String notes,
    required String terms,
    double? depositPercent,
    FallCleanupDetails? fallCleanup,
    EstimateDiscount? discount,
    MowingDetails? mowing,
    PropertyRef? property,
  }) async {
    final now = DateTime.now();
    final cashDiscount = draft.cashDiscountPercent ??
        await OwnerSettingsService.cashDiscountNow();
    await _collection.doc(draft.id).set(
      {
        'cashDiscountPercent': cashDiscount,
        'type': type,
        ..._propertyFields(property),
        'services': services.map((item) => item.toMap()).toList(),
        'total': _totalFor(services, fallCleanup, discount, mowing),
        'mowing': mowing?.toMap(),
        'notes': notes.trim(),
        'terms': terms.trim(),
        'depositPercent': depositPercent,
        ..._cleanupFields(fallCleanup),
        'discount': discount?.toMap(),
        'status': InvoiceStatus.pending,
        'sentAt': now,
        'updatedAt': now,
      },
      SetOptions(merge: true),
    );
    final requestId = draft.sourceRequestId;
    if (requestId != null && requestId.isNotEmpty) {
      await _firestore.collection('requests').doc(requestId).set(
        {'status': 'converted', 'convertedEstimateId': draft.id},
        SetOptions(merge: true),
      );
    }
  }

  /// owner: send drafts that are quoted together (same [Estimate.groupId])
  /// exactly as saved, all or none. The caller then sends their one link.
  static Future<void> sendDraftGroup(List<Estimate> drafts) async {
    final cashDiscount = await OwnerSettingsService.cashDiscountNow();
    final now = DateTime.now();
    final batch = _firestore.batch();
    for (final draft in drafts) {
      batch.update(_collection.doc(draft.id), {
        'cashDiscountPercent': draft.cashDiscountPercent ?? cashDiscount,
        'status': InvoiceStatus.pending,
        'sentAt': now,
        'updatedAt': now,
      });
    }
    final requests = {
      for (final draft in drafts.reversed)
        if (draft.sourceRequestId?.isNotEmpty ?? false)
          draft.sourceRequestId!: draft.id,
    };
    for (final MapEntry(key: requestId, value: estimateId)
        in requests.entries) {
      batch.set(
        _firestore.collection('requests').doc(requestId),
        {'status': 'converted', 'convertedEstimateId': estimateId},
        SetOptions(merge: true),
      );
    }
    await batch.commit();
  }

  /// owner: "New Invoice" for work that never had an estimate (contract
  /// work and the like). Takes the next number from the shared counter, so
  /// the invoice is INV-#### in sequence with everything else, and writes an
  /// already-approved, already-converted backing estimate (EST-####, origin
  /// direct_invoice) in the same batch, so "View Estimate", the number
  /// sequence and reports all keep working. Returns the invoice id.
  static Future<String> createDirectInvoice({
    required String clientId,
    required List<InvoiceServiceItem> services,
    String notes = '',
    String terms = '',
    EstimateDiscount? discount,
    bool notifyClient = true,
    PropertyRef? property,
  }) async {
    final estimateNumber = await consumeNextEstimateNumber();
    return _writeDirectInvoice(
      estimateRef: _collection.doc(),
      estimateNumber: estimateNumber,
      clientId: clientId,
      services: services,
      notes: notes,
      terms: terms,
      discount: discount,
      notifyClient: notifyClient,
      property: property,
    );
  }

  /// owner: turn an invoice draft (drafted by Claude, origin
  /// direct_invoice) into the real invoice, keeping the number it was given.
  static Future<String> finalizeDirectInvoiceDraft({
    required Estimate draft,
    required List<InvoiceServiceItem> services,
    String notes = '',
    String terms = '',
    EstimateDiscount? discount,
    bool notifyClient = true,
    PropertyRef? property,
  }) {
    return _writeDirectInvoice(
      estimateRef: _collection.doc(draft.id),
      estimateNumber: draft.estimateNumber,
      clientId: draft.clientId,
      services: services,
      notes: notes,
      terms: terms,
      discount: discount,
      notifyClient: notifyClient,
      property: property,
      existing: draft,
    );
  }

  static Future<String> _writeDirectInvoice({
    required DocumentReference<Map<String, dynamic>> estimateRef,
    required String estimateNumber,
    required String clientId,
    required List<InvoiceServiceItem> services,
    required String notes,
    required String terms,
    required EstimateDiscount? discount,
    required bool notifyClient,
    Estimate? existing,
    PropertyRef? property,
  }) async {
    if (services.isEmpty) {
      throw Exception('Add at least one line item.');
    }
    final now = DateTime.now();
    final cashDiscount = existing?.cashDiscountPercent ??
        await OwnerSettingsService.cashDiscountNow();
    final invoiceRef = _firestore.collection('invoices').doc();
    final estimate = Estimate(
      id: estimateRef.id,
      estimateNumber: estimateNumber,
      clientId: clientId.trim(),
      services: services,
      total: _totalFor(services, null, discount),
      status: InvoiceStatus.approved,
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
      convertedToInvoice: true,
      convertedInvoiceId: invoiceRef.id,
      convertedAt: now,
      approvedByOwner: true,
      ownerApprovalMethod: EstimateOrigin.directInvoice,
      ownerApprovedAt: now,
      notes: notes.trim(),
      terms: terms.trim(),
      discount: discount,
      createdBy: existing?.createdBy,
      sourceRequestId: existing?.sourceRequestId,
      sentAt: now,
      origin: EstimateOrigin.directInvoice,
      cashDiscountPercent: cashDiscount,
      property: property,
    );
    // billableServices carries the discount as a trailing negative line, so
    // the invoice totals to exactly the estimate's discounted total
    final lines = estimate.billableServices;
    final invoice = Invoice(
      id: invoiceRef.id,
      invoiceNumber: Invoice.numberFromEstimate(estimateNumber),
      clientId: clientId.trim(),
      services: lines,
      total: lines.fold<double>(0, (runningTotal, item) => runningTotal + item.price),
      status: InvoiceStatus.sent,
      createdAt: now,
      updatedAt: now,
      sourceEstimateId: estimateRef.id,
      notes: notes.trim(),
      terms: terms.trim(),
      origin: EstimateOrigin.directInvoice,
      cashDiscountPercent: cashDiscount,
      property: property,
    );

    final batch = _firestore.batch()
      ..set(estimateRef, estimate.toMap())
      ..set(invoiceRef, invoice.toMap());
    final requestId = existing?.sourceRequestId;
    if (requestId != null && requestId.isNotEmpty) {
      batch.set(
        _firestore.collection('requests').doc(requestId),
        {'status': 'converted', 'convertedEstimateId': estimateRef.id},
        SetOptions(merge: true),
      );
    }
    await batch.commit();
    // the owner ticked "send", so it isn't automatic
    if (notifyClient) {
      InvoiceService.notifyInvoiceReady(invoice, automatic: false);
    }
    return invoiceRef.id;
  }

  /// owner: take a sent estimate the client hasn't answered back to a draft,
  /// which hides it from the client again. Callers gate on isPending.
  static Future<void> moveBackToDraft(String estimateId) async {
    await _collection.doc(estimateId).set(
      {'status': InvoiceStatus.draft, 'updatedAt': DateTime.now()},
      SetOptions(merge: true),
    );
    // the client's quote link shows the old version: turn it off
    await EstimateLinkService.markOutdated(estimateId);
  }

  /// archive an estimate to hide it from active lists

  static Future<void> archiveEstimate(String estimateId) async {
    await _collection.doc(estimateId).set(
      {'archived': true, 'updatedAt': DateTime.now()},
      SetOptions(merge: true),
    );
  }

  /// owner action: permanently remove a draft, refusing if it somehow has an
  /// invoice or job. Anything sent goes through LinkedDeleteService.
  static Future<void> deleteEstimatePermanently(String estimateId) async {
    final normalizedId = estimateId.trim();
    final firestore = FirebaseFirestore.instance;

    final guards = {
      'invoices': const MapEntry('sourceEstimateId', 'an invoice'),
      'scheduled_work': const MapEntry('estimateId', 'a scheduled job'),
    };
    for (final entry in guards.entries) {
      final match = await firestore
          .collection(entry.key)
          .where(entry.value.key, isEqualTo: normalizedId)
          .limit(1)
          .get();
      if (match.docs.isNotEmpty) {
        throw Exception(
          "This estimate still has ${entry.value.value} on file and can't be permanently deleted.",
        );
      }
    }

    await _collection.doc(normalizedId).delete();
  }

  /// create a new estimate with services and auto-calculated total

  static Future<String> createEstimate({
    required String estimateNumber,
    required String clientId,
    required List<InvoiceServiceItem> services,
    String notes = '',
    String terms = '',
    double? depositPercent,
    FallCleanupDetails? fallCleanup,
    EstimateDiscount? discount,
    MowingDetails? mowing,
    PropertyRef? property,
  }) async {
    final now = DateTime.now();
    final total = _totalFor(services, fallCleanup, discount, mowing);
    final doc = _collection.doc();

    final estimate = Estimate(
      id: doc.id,
      estimateNumber: estimateNumber.trim(),
      clientId: clientId.trim(),
      services: services,
      total: total,
      status: InvoiceStatus.pending,
      createdAt: now,
      updatedAt: now,
      convertedToInvoice: false,
      revisionNumber: 1,
      notes: notes.trim(),
      terms: terms.trim(),
      depositPercent: depositPercent,
      type: mowing != null
          ? EstimateType.mowing
          : fallCleanup == null
              ? EstimateType.standard
              : fallCleanup.season.type,
      fallCleanup: fallCleanup,
      mowing: mowing,
      discount: discount,
      cashDiscountPercent: await OwnerSettingsService.cashDiscountNow(),
      property: property,
    );

    await doc.set(estimate.toMap());
    return doc.id;
  }

  /// owner: one estimate per property, all sent (pending) and sharing a
  /// groupId so they go out as one link (quote_link_service.py). Written
  /// together, each with the next number. Returns them in the same order.
  static Future<List<Estimate>> createGroup({
    required String clientId,
    required List<PropertyQuote> quotes,
    String notes = '',
    String terms = '',
  }) async {
    final cashDiscount = await OwnerSettingsService.cashDiscountNow();
    final first = await _consumeNumbers(quotes.length);
    final now = DateTime.now();
    final groupId = _collection.doc().id;
    final batch = _firestore.batch();
    final estimates = <Estimate>[];
    for (final (i, quote) in quotes.indexed) {
      final doc = _collection.doc();
      final estimate = Estimate(
        id: doc.id,
        estimateNumber: _formatEstimateNumber(first + i),
        clientId: clientId.trim(),
        services: quote.services,
        total: _totalFor(
            quote.services, quote.fallCleanup, quote.discount, quote.mowing),
        status: InvoiceStatus.pending,
        createdAt: now,
        updatedAt: now,
        convertedToInvoice: false,
        notes: notes.trim(),
        terms: terms.trim(),
        type: quote.mowing != null
            ? EstimateType.mowing
            : quote.fallCleanup?.season.type ?? EstimateType.standard,
        fallCleanup: quote.fallCleanup,
        mowing: quote.mowing,
        discount: quote.discount,
        cashDiscountPercent: cashDiscount,
        property: quote.property,
        groupId: groupId,
      );
      batch.set(doc, estimate.toMap());
      estimates.add(estimate);
    }
    await batch.commit();
    return estimates;
  }

  /// owner action: create an estimate that's already approved, with no client
  /// review step — used by the "Quick Add Job" flow for work the owner is
  /// scheduling directly (already agreed with the client outside the app, or
  /// approved on the fly). This still creates a real estimate doc so the rest
  /// of the app (invoice conversion, "View Estimate" links, delete guards)
  /// works exactly as it does for a normal estimate-approved-by-client.
  static Future<String> createApprovedEstimate({
    required String estimateNumber,
    required String clientId,
    required List<InvoiceServiceItem> services,
    PropertyRef? property,
  }) async {
    final now = DateTime.now();
    final total = services.fold<double>(
        0, (runningTotal, item) => runningTotal + item.price);
    final doc = _collection.doc();

    final estimate = Estimate(
      id: doc.id,
      estimateNumber: estimateNumber.trim(),
      clientId: clientId.trim(),
      services: services,
      total: total,
      status: InvoiceStatus.approved,
      createdAt: now,
      updatedAt: now,
      convertedToInvoice: false,
      revisionNumber: 1,
      cashDiscountPercent: await OwnerSettingsService.cashDiscountNow(),
      property: property,
    );

    await doc.set(estimate.toMap());
    return doc.id;
  }

  /// request changes on estimate from client with a message

  static Future<void> requestChanges({
    required String estimateId,
    required String message,
  }) async {
    await _collection.doc(estimateId).set(
      {
        'status': InvoiceStatus.changesRequested,
        'changeRequestMessage': message.trim(),
        'changeRequestedAt': DateTime.now(),
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );

    /// revise estimate with new services and increase revision number for re-sending
  }

  static Future<void> reviseAndResendEstimate({
    required Estimate estimate,
    required List<InvoiceServiceItem> services,
    String? notes,
    String? terms,
    FallCleanupDetails? fallCleanup,
    EstimateDiscount? discount,
    MowingDetails? mowing,
    PropertyRef? property,
  }) async {
    final now = DateTime.now();
    final total = _totalFor(services, fallCleanup ?? estimate.fallCleanup,
        discount, mowing ?? estimate.mowing);
    final currentSnapshot = EstimateVersionSnapshot(
      version: estimate.revisionNumber,
      // a fall cleanup's options aren't in `services`, so snapshot the full
      // billable list for the side-by-side revision comparison
      services: estimate.billableServices,
      total: estimate.total,
      status: estimate.status,
      updatedAt: estimate.updatedAt,
    );

    final originalVersionPayload =
        (estimate.originalVersion ?? currentSnapshot).toMap();

    await _collection.doc(estimate.id).set(
      {
        'services': services.map((item) => item.toMap()).toList(),
        'total': total,
        ..._propertyFields(property),
        'status': InvoiceStatus.pending,
        'revisionNumber': estimate.revisionNumber + 1,
        'resentAt': now,
        'updatedAt': now,
        'changeRequestMessage': null,
        'changeRequestedAt': null,
        'originalVersion': originalVersionPayload,
        'notes': (notes ?? estimate.notes).trim(),
        'terms': (terms ?? estimate.terms).trim(),
        if (fallCleanup != null) fallCleanup.season.detailsField: fallCleanup.toMap(),
        if (mowing != null) 'mowing': mowing.toMap(),
        'discount': discount?.toMap(),
      },
      SetOptions(merge: true),

      /// update estimate status to pending, approved, rejected, etc
    );
    // the client's quote link shows the old version: turn it off
    await EstimateLinkService.markOutdated(estimate.id);
  }

  /// owner action: edit notes/terms without triggering a revision or
  /// resetting approval state — these fields are supplementary, not part of
  /// the economic terms tracked by revisionNumber/approvedByOwner.
  static Future<void> updateNotesAndTerms({
    required String estimateId,
    required String notes,
    required String terms,
  }) async {
    await _collection.doc(estimateId).set(
      {
        'notes': notes.trim(),
        'terms': terms.trim(),
        'updatedAt': DateTime.now()
      },
      SetOptions(merge: true),
    );
    // the client's quote link shows the old version: turn it off
    await EstimateLinkService.markOutdated(estimateId);
  }

  /// owner action: edit a still-pending estimate's services/notes/terms/deposit
  /// in place — unlike [reviseAndResendEstimate], this does not bump
  /// revisionNumber or snapshot originalVersion, since the client hasn't seen
  /// or acted on the estimate yet. Only valid while status is still pending;
  /// callers should gate on estimate.isPending before offering this action.
  static Future<void> updateEstimate({
    required String estimateId,
    required List<InvoiceServiceItem> services,
    required String notes,
    required String terms,
    double? depositPercent,
    FallCleanupDetails? fallCleanup,
    EstimateDiscount? discount,
    String? type,
    MowingDetails? mowing,
    PropertyRef? property,
  }) async {
    final total = _totalFor(services, fallCleanup, discount, mowing);
    await _collection.doc(estimateId).set(
      {
        'services': services.map((item) => item.toMap()).toList(),
        'total': total,
        ..._propertyFields(property),
        'notes': notes.trim(),
        'terms': terms.trim(),
        'depositPercent': depositPercent,
        // a template switch (drafts only) also clears the old template's fields
        if (type != null) 'type': type,
        if (type != null) ..._cleanupFields(fallCleanup)
        else if (fallCleanup != null)
          fallCleanup.season.detailsField: fallCleanup.toMap(),
        if (type != null || mowing != null) 'mowing': mowing?.toMap(),
        'discount': discount?.toMap(),
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
    // the client's quote link shows the old version: turn it off
    await EstimateLinkService.markOutdated(estimateId);
  }

  /// owner action: approve a pending estimate on the client's behalf after
  /// getting confirmation by phone or text outside the app
  static Future<void> approveByOwner({
    required String estimateId,
    required String method,
    String note = '',
    FallCleanupSelection? fallCleanupSelection,
    CleanupSeason cleanupSeason = CleanupSeason.fall,
    MowingDetails? mowing,
  }) async {
    await _collection.doc(estimateId).set(
      {
        'status': InvoiceStatus.approved,
        if (fallCleanupSelection != null)
          cleanupSeason.detailsField: {'selection': fallCleanupSelection.toMap()},
        if (mowing != null) ...{
          'mowing': {'selection': mowing.selection.toMap()},
          'total': mowing.perMow,
        },
        'approvedByOwner': true,
        'ownerApprovalMethod': method,
        'ownerApprovalNote': note.trim(),
        'ownerApprovedAt': DateTime.now(),
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
  }

  /// client action: approve a fall cleanup estimate with their chosen
  /// package, disposal, and extras. Writes only `fallCleanup.selection` (via a
  /// field-path update, so the prices are untouched) — the Firestore rules
  /// reject a client write to anything else in `fallCleanup`.
  static Future<void> approveFallCleanup({
    required String estimateId,
    required FallCleanupSelection selection,
    CleanupSeason season = CleanupSeason.fall,
  }) async {
    await _collection.doc(estimateId).update({
      'status': InvoiceStatus.approved,
      '${season.detailsField}.selection': selection.toMap(),
      'updatedAt': DateTime.now(),
    });
  }

  /// client action: approve a mowing contract with their frequency, add-ons
  /// and interests. Writes only `mowing.selection` (the rules reject any
  /// other change to `mowing`); the total is derived from it on read.
  static Future<void> approveMowing({
    required String estimateId,
    required MowingSelection selection,
  }) async {
    await _collection.doc(estimateId).update({
      'status': InvoiceStatus.approved,
      'mowing.selection': selection.toMap(),
      'updatedAt': DateTime.now(),
    });
  }

  /// owner action: link the visit-2 invoice of a two-visit fall cleanup
  static Future<void> markSecondVisitInvoiced({
    required String estimateId,
    required String invoiceId,
  }) async {
    await _collection.doc(estimateId).set(
      {'secondVisitInvoiceId': invoiceId, 'updatedAt': DateTime.now()},
      SetOptions(merge: true),
    );
  }

  static Future<void> updateStatus(
      {required String estimateId, required String status}) async {
    await _collection.doc(estimateId).set(
      {
        'status': status,
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),

      /// mark estimate as converted to invoice with the linked invoice id
    );
  }

  static Future<void> markConverted({
    required String estimateId,
    required String invoiceId,
  }) async {
    await _collection.doc(estimateId).set(
      {
        'convertedToInvoice': true,
        'convertedInvoiceId': invoiceId,
        'convertedAt': DateTime.now(),
        'updatedAt': DateTime.now(),
      },

      /// fetch a single estimate by id
      SetOptions(merge: true),
    );
  }

  static Future<Estimate?> fetchById(String estimateId) async {
    final normalizedId = estimateId.trim();
    if (normalizedId.isEmpty) return null;
    final snapshot = await _collection.doc(normalizedId).get();
    final data = snapshot.data();

    /// mark estimate as scheduled to a work order
    if (!snapshot.exists || data == null) return null;
    return Estimate.fromMap({...data, 'id': snapshot.id});
  }

  static Future<void> markScheduled({
    required String estimateId,
    required String scheduledWorkId,
  }) async {
    await _collection.doc(estimateId).set(
      {
        'isScheduled': true,
        'scheduledWorkId': scheduledWorkId,
        'updatedAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
  }
}
