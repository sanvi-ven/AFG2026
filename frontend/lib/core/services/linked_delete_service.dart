import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:intl/intl.dart';

import '../../models/estimate.dart';
import '../../models/invoice.dart';
import '../../models/scheduled_work.dart';

/// everything that goes when an estimate or invoice is permanently deleted.
/// The estimate, its invoices and its jobs point at each other, so they're
/// deleted together; the owner sees the whole list first.
class LinkedDelete {
  const LinkedDelete({
    required this.title,
    this.estimate,
    this.keptEstimateNumber,
    this.invoices = const [],
    this.jobs = const [],
    this.formJobIds = const {},
  });

  /// the number of the one the owner picked
  final String title;

  /// null when it's already gone, or stays ([keptEstimateNumber])
  final Estimate? estimate;

  /// a mowing invoice is one of many on its contract, so the contract stays
  final String? keptEstimateNumber;
  final List<Invoice> invoices;
  final List<ScheduledWork> jobs;

  /// jobs with a completion form (its id is the job's)
  final Set<String> formJobIds;

  /// why it can't be deleted right now, or null
  String? get blocker {
    for (final invoice in invoices) {
      if (invoice.isPaymentProcessing) return _processing(invoice);
    }
    final ids = {for (final i in invoices) i.id};
    // one monthly mowing invoice can bill several contracts
    if (estimate != null) {
      for (final job in jobs) {
        final billedOn = job.invoiceId ?? '';
        if (job.estimateId != estimate!.id ||
            (billedOn.isNotEmpty && !ids.contains(billedOn))) {
          return 'One of its invoices also bills another estimate. '
              'Delete that invoice first.';
        }
      }
    }
    return null;
  }

  static String _processing(Invoice invoice) =>
      'A payment for ${invoice.invoiceNumber} is still processing. '
      'Try again once it has gone through.';

  /// the other things that go with it, one line each
  List<String> get alsoDeleted {
    final day = DateFormat('MMM d, yyyy');
    final sorted = [...jobs]
      ..sort((a, b) => a.scheduledDate.compareTo(b.scheduledDate));
    return [
      if (estimate != null && estimate!.estimateNumber != title)
        'Estimate ${estimate!.estimateNumber}',
      for (final invoice in invoices)
        if (invoice.invoiceNumber != title) 'Invoice ${invoice.invoiceNumber}',
      if (sorted.length > 3)
        '${sorted.length} jobs, ${day.format(sorted.first.scheduledDate)} to '
            '${day.format(sorted.last.scheduledDate)}'
            '${formJobIds.isEmpty ? '' : ', and their completion forms'}'
      else
        for (final job in sorted)
          'The job on ${day.format(job.scheduledDate)}'
              '${formJobIds.contains(job.id) ? ' and its completion form' : ''}',
    ];
  }

  /// things worth knowing before saying yes
  List<String> get warnings => [
        for (final invoice in invoices)
          if (invoice.status == InvoiceStatus.paid)
            '${invoice.invoiceNumber} is marked paid. Deleting it removes it '
                "from your reports and doesn't refund the client."
          else if (invoice.isAutopayScheduled)
            "${invoice.invoiceNumber} won't be charged by autopay.",
        if (keptEstimateNumber != null)
          'The mowing contract $keptEstimateNumber stays.',
      ];
}

class LinkedDeleteService {
  static final _db = FirebaseFirestore.instance;

  static Future<LinkedDelete> forEstimate(Estimate estimate) async {
    final found = await Future.wait([
      _db
          .collection('invoices')
          .where('sourceEstimateId', isEqualTo: estimate.id)
          .get(),
      _jobs('estimateId', estimate.id),
    ]);
    final invoices = [
      for (final doc in found[0].docs)
        Invoice.fromMap({...doc.data(), 'id': doc.id})
    ];
    final billed =
        await Future.wait(invoices.map((i) => _jobs('invoiceId', i.id)));
    return _plan(estimate.estimateNumber,
        estimate: estimate,
        invoices: invoices,
        jobs: [found[1], ...billed]);
  }

  static Future<LinkedDelete> forInvoice(Invoice invoice) async {
    final estimateId = invoice.sourceEstimateId ?? '';
    final doc = estimateId.isEmpty
        ? null
        : await _db.collection('estimates').doc(estimateId).get();
    final data = doc?.data();
    final estimate = data == null
        ? null
        : Estimate.fromMap({...data, 'id': estimateId});
    if (estimate != null && !estimate.isMowing) {
      final all = await forEstimate(estimate);
      return LinkedDelete(
          title: invoice.invoiceNumber,
          estimate: estimate,
          invoices: all.invoices,
          jobs: all.jobs,
          formJobIds: all.formJobIds);
    }
    return _plan(invoice.invoiceNumber,
        kept: estimate?.estimateNumber,
        invoices: [invoice],
        jobs: [await _jobs('invoiceId', invoice.id)]);
  }

  static Future<QuerySnapshot<Map<String, dynamic>>> _jobs(
          String field, String id) =>
      _db.collection('scheduled_work').where(field, isEqualTo: id).get();

  static Future<LinkedDelete> _plan(
    String title, {
    Estimate? estimate,
    String? kept,
    required List<Invoice> invoices,
    required List<QuerySnapshot<Map<String, dynamic>>> jobs,
  }) async {
    final byId = {
      for (final snapshot in jobs)
        for (final doc in snapshot.docs)
          doc.id: ScheduledWork.fromMap({...doc.data(), 'id': doc.id})
    };
    final forms = await Future.wait(byId.keys
        .map((id) => _db.collection('job_completion_forms').doc(id).get()));
    return LinkedDelete(
      title: title,
      estimate: estimate,
      keptEstimateNumber: kept,
      invoices: invoices,
      jobs: byId.values.toList(),
      formJobIds: {
        for (final form in forms)
          if (form.exists) form.id
      },
    );
  }

  /// deletes all of it or none of it, unless a payment has started since
  static Future<void> delete(LinkedDelete plan) =>
      _db.runTransaction((transaction) async {
        for (final invoice in plan.invoices) {
          final now = await transaction
              .get(_db.collection('invoices').doc(invoice.id));
          final data = now.data();
          if (data == null) continue;
          final current = Invoice.fromMap({...data, 'id': invoice.id});
          if (current.isPaymentProcessing) {
            throw Exception(LinkedDelete._processing(current));
          }
          if (current.status != invoice.status) {
            throw Exception('${current.invoiceNumber} just changed. '
                'Check it, then try again.');
          }
        }
        for (final id in plan.formJobIds) {
          transaction.delete(_db.collection('job_completion_forms').doc(id));
        }
        for (final job in plan.jobs) {
          transaction.delete(_db.collection('scheduled_work').doc(job.id));
        }
        for (final invoice in plan.invoices) {
          transaction.delete(_db.collection('invoices').doc(invoice.id));
        }
        if (plan.estimate != null) {
          transaction
              .delete(_db.collection('estimates').doc(plan.estimate!.id));
        }
      });
}
