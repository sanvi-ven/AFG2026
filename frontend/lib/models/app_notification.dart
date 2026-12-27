import 'package:cloud_firestore/cloud_firestore.dart';

/// an in-app notification (reminder, alert) for a specific recipient
class AppNotification {
  const AppNotification({
    required this.id,
    required this.recipientRole,
    required this.recipientId,
    required this.type,
    required this.title,
    required this.body,
    this.relatedId,
    required this.createdAt,
    this.isRead = false,
  });

  final String id;
  /// 'owner', 'client', or 'employee'
  final String recipientRole;
  /// clientId/employeeId for client/employee recipients; a constant id for the owner
  final String recipientId;
  final String type;
  final String title;
  final String body;
  /// the workId/invoiceId this notification deep-links to, if any
  final String? relatedId;
  final DateTime createdAt;
  final bool isRead;

  /// create notification instance from firestore map data
  factory AppNotification.fromMap(Map<String, dynamic> map) {
    DateTime readDate(dynamic value) {
      if (value is Timestamp) return value.toDate();
      if (value is String) return DateTime.tryParse(value) ?? DateTime.now();
      return DateTime.now();
    }

    return AppNotification(
      id: (map['id'] as String? ?? '').trim(),
      recipientRole: (map['recipientRole'] as String? ?? '').trim(),
      recipientId: (map['recipientId'] as String? ?? '').trim(),
      type: (map['type'] as String? ?? '').trim(),
      title: (map['title'] as String? ?? '').trim(),
      body: (map['body'] as String? ?? '').trim(),
      relatedId: (map['relatedId'] as String?)?.trim(),
      createdAt: readDate(map['createdAt']),
      isRead: map['isRead'] as bool? ?? false,
    );
  }

  /// convert notification instance to firestore map for storage
  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'recipientRole': recipientRole,
      'recipientId': recipientId,
      'type': type,
      'title': title,
      'body': body,
      'relatedId': relatedId,
      'createdAt': createdAt,
      'isRead': isRead,
    };
  }
}

/// plain string constants for notification types, matching this codebase's
/// InvoiceStatus/ScheduledWorkStatus convention
class NotificationType {
  static const appointmentReminder = 'appointmentReminder';
  static const invoiceOverdue = 'invoiceOverdue';
  static const serviceDue = 'serviceDue';
  static const lowStock = 'lowStock';

  /// self-filed by a client/employee via "Request Account Deletion" — the
  /// only notification type a non-owner is allowed to create (see
  /// firestore.rules' notifications create rule).
  static const deletionRequest = 'deletionRequest';

  /// an employee's employment contract (or an amendment to it) is still
  /// waiting on their signature/initial — owner-created, in-app only (no
  /// email needed since they already have app access; contrast with the
  /// guardian, who gets an email instead since they have no app session).
  static const contractPending = 'contractPending';

  /// Claude drafted an estimate (backend assistant_estimate_service.py);
  /// relatedId is the estimate id, tapping opens Estimates on it.
  static const estimateDraft = 'estimateDraft';

  /// Claude queued a message to a lead (backend lead_outbox_service.py); it
  /// sends unless the owner cancels it. relatedId is the request id.
  static const leadMessageQueued = 'leadMessageQueued';

  /// a queued lead message was held back or failed to send
  static const leadMessageProblem = 'leadMessageProblem';

  /// Claude's auto-reply flagged a lead for the owner (a price question, a
  /// complaint...), or couldn't answer (backend lead_autoreply_service.py)
  static const leadNeedsYou = 'leadNeedsYou';

  /// online quotes (backend quote_link_service.py); relatedId is the
  /// estimate id. Viewed fires on the client's first open only.
  static const quoteViewed = 'quoteViewed';

  /// the client approved online: tapping opens the estimate and starts
  /// scheduling it
  static const quoteApproved = 'quoteApproved';
  static const quoteChangesRequested = 'quoteChangesRequested';

  /// an online approval still isn't scheduled the next day; also opens
  /// scheduling
  static const quoteScheduleReminder = 'quoteScheduleReminder';

  /// mowing contracts (backend mowing_service.py). Invoice / problem:
  /// relatedId is the invoice id (an invoice wasn't auto-sent, or sending
  /// it failed). Schedule held: relatedId is the estimate id. Interest: no
  /// relatedId; lists clients interested in a seasonal service.
  static const mowingInvoice = 'mowingInvoice';
  static const mowingProblem = 'mowingProblem';
  static const mowingScheduleHeld = 'mowingScheduleHeld';
  static const mowingInterest = 'mowingInterest';

  /// a mow is held for 2 unpaid invoices; relatedId is the job id (opens
  /// Appointments on it)
  static const mowingPaymentHold = 'mowingPaymentHold';

  /// online payments (backend payment_service.py); relatedId is the invoice
  /// id. Problem: failed, disputed, paid twice, or an invoice that couldn't
  /// be sent.
  static const paymentReceived = 'paymentReceived';
  static const paymentProblem = 'paymentProblem';

  /// an employee or client sent "what held you back" feedback; relatedId is
  /// the app_feedback doc id. Self-filed, like deletionRequest (see rules).
  static const appFeedback = 'appFeedback';
}

/// constant recipientId used for owner-targeted notifications (the owner has
/// no per-user id anywhere else in this app either — see the hardcoded owner
/// password/session pattern)
const String ownerNotificationRecipientId = 'owner';
