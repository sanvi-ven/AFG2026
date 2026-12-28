import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:intl/intl.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/app_notification.dart';
import '../../models/client_profile.dart';
import '../../models/employment_contract.dart';
import '../../models/equipment.dart' show EquipmentItem, equipmentServiceDueLeadTime;
import '../../models/equipment_service.dart' show EquipmentMeter, ServiceSeason, ServiceTask;
import '../../models/service_due.dart';
import '../../models/service_record.dart' show ServiceRecord;
import '../../models/invoice.dart';
import 'client_profile_service.dart';
import 'comms_service.dart';
import 'contract_api_service.dart';
import 'contract_service.dart';
import 'employee_profile_service.dart';
import 'equipment_meter_service.dart';
import 'equipment_service.dart';
import 'equipment_service_task_service.dart';
import 'invoice_payment_service.dart';
import 'invoice_service.dart';
import 'local_notification_service.dart';
import 'notification_service.dart';
import 'owner_settings_service.dart';
import 'scheduled_work_service.dart';
import 'service_record_service.dart';

/// scans for jobs/invoices that need a reminder and creates the
/// corresponding in-app notifications. Not a real background job — it's
/// triggered client-side (see DashboardPage) whenever anyone loads the
/// dashboard, which is a pragmatic stand-in until real scheduled delivery
/// (email/SMS via a server) is built. The scan itself is isolated in this one
/// function so a real scheduled backend could call the same logic later.
class ReminderCheckService {
  ReminderCheckService._();

  static const _appointmentLookahead = Duration(hours: 48);
  static const invoiceOverdueAfter = Duration(days: 7);
  static const _serviceDueLeadTime = equipmentServiceDueLeadTime;
  static const _guardianLinkResendAfter = Duration(days: 5);
  static const _guardianLinkMaxReminders = 3;

  /// an unpaid invoice counts as overdue once it's been sent and gone
  /// [invoiceOverdueAfter] without payment, measured from its last reminder
  /// (or its creation date if no reminder has gone out yet).
  static bool isInvoiceOverdue(Invoice invoice) {
    if (!invoice.isApproved) return false;
    final since = invoice.lastReminderSentAt ?? invoice.createdAt;
    return DateTime.now().difference(since) >= invoiceOverdueAfter;
  }

  /// re-entrancy guard: DashboardPage remounts (and re-triggers this scan)
  /// every time a user navigates back to the Dashboard tab, since AppScaffold
  /// uses pushReplacementNamed. Rapid tab-switching could otherwise overlap
  /// two scans that both read a notified-flag as unset before either write
  /// lands, double-firing a notification.
  static bool _isRunning = false;

  static ClientProfile? _findClient(List<ClientProfile> clients, String clientId) {
    for (final client in clients) {
      if (client.signupId == clientId) return client;
    }
    return null;
  }

  /// The Firebase project is on the free plan (50k reads a day), and each
  /// check reads every job, invoice, client, employee, piece of equipment
  /// and contract. The dashboard calls this every time it opens, so it runs
  /// at most once per [_minInterval] (remembered across reloads), and each
  /// list is read once per check.
  static const _minInterval = Duration(hours: 2);
  static const _lastRunKey = 'reminder_check_last_run_ms';
  static List<ClientProfile>? _clientsMemo;
  static List<EquipmentItem>? _equipmentMemo;
  static List<ServiceTask>? _serviceTasksMemo;
  static List<ServiceRecord>? _serviceRecordsMemo;
  static Map<String, EquipmentMeter>? _metersMemo;

  static Future<List<ServiceTask>> _serviceTasks() async =>
      _serviceTasksMemo ??= await EquipmentServiceTaskService.watchAll().first;

  static Future<List<ServiceRecord>> _serviceRecords() async =>
      _serviceRecordsMemo ??= await ServiceRecordService.watchAll().first;

  static Future<Map<String, EquipmentMeter>> _meters() async =>
      _metersMemo ??= await EquipmentMeterService.watchAll().first;

  static void _resetServiceMemos() {
    _serviceTasksMemo = null;
    _serviceRecordsMemo = null;
    _metersMemo = null;
  }

  static Future<List<ClientProfile>> _clients() async =>
      _clientsMemo ??= await ClientProfileService.watchAllProfiles().first;

  static Future<List<EquipmentItem>> _equipment() async =>
      _equipmentMemo ??= await EquipmentService.watchAll().first;

  static Future<void> checkAndCreateReminders() async {
    if (_isRunning) return;
    _isRunning = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final last = prefs.getInt(_lastRunKey) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - last < _minInterval.inMilliseconds) return;
      await prefs.setInt(_lastRunKey, now);
      _clientsMemo = null;
      _equipmentMemo = null;
      _resetServiceMemos();
      await _checkAppointmentReminders();
      await _checkInvoiceReminders();
      await _checkServiceDueSoon();
      await _checkLowStock();
      await _checkContractReminders();
    } finally {
      _clientsMemo = null;
      _equipmentMemo = null;
      _resetServiceMemos();
      _isRunning = false;
    }
  }

  static Future<void> _checkAppointmentReminders() async {
    final jobs = await ScheduledWorkService.watchScheduledWork(role: 'owner').first;
    final now = DateTime.now();
    final cutoff = now.add(_appointmentLookahead);
    // fetched once and reused below — matches the invoice-reminder loop's
    // own reasoning: the SMS text has to match the sample registered with
    // Twilio's A2P campaign ("This is a reminder that your appointment is
    // scheduled for [MM/DD/YYYY] at [HH:MM AM/PM]...") exactly.
    final ownerSettings = await OwnerSettingsService.fetch();
    final businessName =
        ownerSettings.companyName.trim().isEmpty ? 'Your service provider' : ownerSettings.companyName.trim();
    // fetched once, filtered per-job below by teamId/employeeIds — the
    // roster doesn't change mid-scan, so no need to re-fetch per job the
    // way the client lookup below does.
    final employees = await EmployeeProfileService.watchAllProfiles().first;

    for (final job in jobs) {
      if (job.reminderSentAt != null) continue;
      if (job.isArchived || !job.isScheduled) continue;
      if (job.paymentHold) continue; // not coming until an invoice is paid
      if (job.scheduledDate.isBefore(now) || job.scheduledDate.isAfter(cutoff)) continue;

      final clients = await _clients();
      final clientName = ClientProfileService.displayNameFor(clients, job.clientId);
      final client = _findClient(clients, job.clientId);

      await NotificationService.create(
        recipientRole: 'client',
        recipientId: job.clientId,
        type: NotificationType.appointmentReminder,
        title: 'Upcoming appointment',
        body: 'Your appointment for Est #${job.estimateNumber} is coming up soon.',
        relatedId: job.id,
      );
      await NotificationService.create(
        recipientRole: 'owner',
        recipientId: ownerNotificationRecipientId,
        type: NotificationType.appointmentReminder,
        title: 'Upcoming appointment',
        body: '$clientName has an appointment coming up (Est #${job.estimateNumber}).',
        relatedId: job.id,
      );
      await LocalNotificationService.showMessageNotification(
        id: job.id.hashCode,
        title: 'Upcoming appointment',
        body: '$clientName — Est #${job.estimateNumber}',
      );
      if (client != null && client.email.trim().isNotEmpty) {
        unawaited(CommsService.sendEmail(
          to: client.email.trim(),
          template: 'appointment-reminder',
          params: {'client_name': clientName, 'estimate_number': job.estimateNumber},
        ));
      }
      if (client != null && client.phoneNumber.trim().isNotEmpty && client.smsOptIn) {
        unawaited(CommsService.sendSms(
          to: client.phoneNumber.trim(),
          body: '$businessName: This is a reminder that your appointment${job.atAddress} is scheduled for '
              '${DateFormat('MM/dd/yyyy').format(job.scheduledDate)} at '
              '${DateFormat('h:mm a').format(job.scheduledDate)}. Reply STOP to opt out.',
        ));
      }
      final assignedEmployees = (job.teamId != null && job.teamId!.trim().isNotEmpty)
          ? employees.where((e) => e.teamId == job.teamId && !e.archived)
          : employees.where((e) => job.employeeIds.contains(e.employeeId));
      for (final employee in assignedEmployees) {
        if (employee.phoneNumber.trim().isNotEmpty && employee.smsOptIn) {
          unawaited(CommsService.sendSms(
            to: employee.phoneNumber.trim(),
            audience: 'employee',
            body: '$businessName: Reminder — you have a job (Est #${job.estimateNumber}) scheduled for '
                '${DateFormat('MM/dd/yyyy').format(job.scheduledDate)} at '
                '${DateFormat('h:mm a').format(job.scheduledDate)}. Reply STOP to opt out.',
          ));
        }
      }
      await ScheduledWorkService.markReminderSent(job.id);
    }
  }

  static Future<void> _checkInvoiceReminders() async {
    final invoices = await InvoiceService.watchInvoices(role: 'owner').first;
    final now = DateTime.now();
    // fetched once and reused for every overdue invoice below — the SMS
    // sample registered with Twilio's A2P campaign leads with the business
    // name and a "Reply STOP" opt-out line, so the real message needs to
    // match that exactly rather than the bare text it used to send.
    final ownerSettings = await OwnerSettingsService.fetch();
    final businessName =
        ownerSettings.companyName.trim().isEmpty ? 'Your service provider' : ownerSettings.companyName.trim();
    final businessPhone = ownerSettings.phone.trim();

    for (final invoice in invoices) {
      if (invoice.isArchived || invoice.status != InvoiceStatus.sent) continue;
      final lastSent = invoice.lastReminderSentAt;
      final dueForReminder = lastSent == null
          ? now.difference(invoice.createdAt) >= invoiceOverdueAfter
          : now.difference(lastSent) >= invoiceOverdueAfter;
      if (!dueForReminder) continue;
      // a bank payment is clearing, or autopay is about to charge it
      if (invoice.isSettling) continue;

      final clients = await _clients();
      final clientName = ClientProfileService.displayNameFor(clients, invoice.clientId);
      final client = _findClient(clients, invoice.clientId);

      // automatic sending off (or this invoice is from before it was turned
      // on): only the owner hears about it
      final tellClient = ownerSettings.mayAutoSend(invoice.createdAt);
      if (tellClient) {
        await NotificationService.create(
          recipientRole: 'client',
          recipientId: invoice.clientId,
          type: NotificationType.invoiceOverdue,
          title: 'Invoice reminder',
          body: 'Invoice ${invoice.invoiceNumber} for \$${invoice.total.toStringAsFixed(2)} is still outstanding.',
          relatedId: invoice.id,
        );
      }
      await NotificationService.create(
        recipientRole: 'owner',
        recipientId: ownerNotificationRecipientId,
        type: NotificationType.invoiceOverdue,
        title: 'Invoice still unpaid',
        body: '$clientName has not paid ${invoice.invoiceNumber} (\$${invoice.total.toStringAsFixed(2)}).',
        relatedId: invoice.id,
      );
      // the reminder with a pay link, once online payment is set up;
      // otherwise the plain email and text
      var sentWithLink = false;
      if (tellClient) {
        try {
          sentWithLink = (await InvoicePaymentService.send(invoice.id, reminder: true)).configured;
        } catch (_) {}
      }
      if (tellClient && !sentWithLink && client != null && client.email.trim().isNotEmpty) {
        unawaited(CommsService.sendEmail(
          to: client.email.trim(),
          template: 'invoice-reminder',
          params: {
            'client_name': clientName,
            'invoice_number': invoice.invoiceNumber,
            'total': invoice.total.toStringAsFixed(2),
          },
        ));
      }
      if (tellClient && !sentWithLink && client != null && client.phoneNumber.trim().isNotEmpty && client.smsOptIn) {
        final phoneLine = businessPhone.isEmpty ? '' : ' Questions? Call $businessPhone.';
        unawaited(CommsService.sendSms(
          to: client.phoneNumber.trim(),
          body: '$businessName: Reminder — invoice ${invoice.invoiceNumber} for '
              '\$${invoice.total.toStringAsFixed(2)} is still outstanding.$phoneLine '
              'Reply STOP to opt out.',
        ));
      }
      await LocalNotificationService.showMessageNotification(
        id: invoice.id.hashCode,
        title: 'Invoice reminder',
        body: '$clientName — ${invoice.invoiceNumber}',
      );
      await InvoiceService.markReminderSent(invoice.id);
    }
  }

  /// scan Equipment units whose next-service date falls within the lead time
  /// (or is already past) and alert the owner once per due window. Dedupe uses
  /// the unit's serviceDueNotifiedAt stamp; snoozed units are skipped until the
  /// snooze passes.
  static Future<void> _checkServiceDueSoon() async {
    final items = await _equipment();
    final now = DateTime.now();
    final cutoff = now.add(_serviceDueLeadTime);

    // the plan, records and meters are read once per run, and only when a
    // unit actually has plan tasks to evaluate
    final tasks = await _serviceTasks();
    List<ServiceRecord>? records;
    Map<String, EquipmentMeter>? meters;
    ServiceSeason? season;

    for (final item in items) {
      if (!item.isEquipment || item.isArchived) continue;
      for (final unit in item.units) {
        final snoozedUntil = unit.serviceDueSnoozedUntil;
        if (snoozedUntil != null && snoozedUntil.isAfter(now)) continue;
        if (unit.serviceDueNotifiedAt != null) continue;

        final hasPlan = tasks.any((t) =>
            t.equipmentId == item.id && t.unitNumber == unit.unitNumber);
        final String title;
        final String body;
        if (hasPlan) {
          records ??= await _serviceRecords();
          meters ??= await _meters();
          season ??= (await OwnerSettingsService.fetch()).serviceSeason;
          final due = EquipmentServiceTaskService.evaluateUnit(
            unit: unit,
            tasks: tasks.where((t) => t.equipmentId == item.id).toList(),
            records: records.where((r) => r.equipmentId == item.id).toList(),
            meter: meters[EquipmentMeter.docId(item.id, unit.unitNumber)],
            season: season,
          );
          final dueTasks = due.tasks.where((t) => t.$2.isDue).toList();
          if (dueTasks.isEmpty) continue;
          final (first, firstDue) = dueTasks.first;
          final name = item.units.length > 1
              ? '${item.name} #${unit.unitNumber}'
              : item.name;
          final state = firstDue.status == ServiceDueStatus.overdue
              ? 'overdue'
              : 'due soon';
          final more = dueTasks.length - 1;
          title = firstDue.status == ServiceDueStatus.overdue
              ? 'Service overdue'
              : 'Service due soon';
          body = '$name: ${first.name} $state'
              '${more > 0 ? ' (+$more more due)' : ''}';
        } else {
          // no plan on this unit: the old date-based behavior
          final due = unit.nextServiceDueDate;
          if (due == null) continue;
          if (due.isAfter(cutoff)) continue;
          title = 'Service due soon';
          body = '${item.name} (unit #${unit.unitNumber}) is due for service '
              'on ${DateFormat('MMM d').format(due)}.';
        }

        await NotificationService.create(
          recipientRole: 'owner',
          recipientId: ownerNotificationRecipientId,
          type: NotificationType.serviceDue,
          title: title,
          body: body,
          relatedId: item.id,
        );
        await LocalNotificationService.showMessageNotification(
          id: '${item.id}_${unit.unitNumber}'.hashCode,
          title: title,
          body: body,
        );
        await EquipmentService.stampUnitServiceDueNotified(
          equipmentId: item.id,
          unitNumber: unit.unitNumber,
        );
      }
    }
  }

  /// scan Supply items that are at/below their low-stock threshold (or manually
  /// flagged) and alert the owner once per low-stock episode. Dedupe uses the
  /// item's lowStockNotifiedAt stamp, which restock/flag changes clear again
  /// once the item is no longer low.
  static Future<void> _checkLowStock() async {
    final items = await _equipment();

    for (final item in items) {
      if (!item.isSupply || item.isArchived) continue;
      if (!item.isLowStock) continue;
      if (item.lowStockNotifiedAt != null) continue;

      await NotificationService.create(
        recipientRole: 'owner',
        recipientId: ownerNotificationRecipientId,
        type: NotificationType.lowStock,
        title: 'Running low: ${item.name}',
        body: 'Only ${item.quantity} ${item.unitOfMeasure} left.'.trim(),
        relatedId: item.id,
      );
      await LocalNotificationService.showMessageNotification(
        id: 'lowstock_${item.id}'.hashCode,
        title: 'Running low: ${item.name}',
        body: 'Only ${item.quantity} ${item.unitOfMeasure} left.'.trim(),
      );
      await EquipmentService.stampLowStockNotified(item.id);
    }
  }

  /// nudge an owner to resend the guardian co-sign link for a minor
  /// employee's contract that's been waiting a while, and let the employee
  /// know in-app that their own contract is still unsigned. There's no
  /// scheduled backend job anywhere in this app (see this class's own doc
  /// comment) and no in-app presence for a guardian to notify directly, so
  /// resending their email is the only real lever here — capped so an
  /// ignored link doesn't resend forever.
  static Future<void> _checkContractReminders() async {
    final contracts = await ContractService.watchAllContracts().first;
    final now = DateTime.now();

    for (final contract in contracts) {
      if (contract.status == ContractStatus.pendingEmployeeSignature) {
        if (contract.employeeSignature != null) continue; // shouldn't happen, but stay safe
        await NotificationService.create(
          recipientRole: 'employee',
          recipientId: contract.employeeId,
          type: NotificationType.contractPending,
          title: 'Employment contract needs your signature',
          body: 'Your employment contract is still waiting on your signature.',
          relatedId: contract.id,
        );
        // SMS is capped to the same resend cadence as the guardian link
        // below — unlike the in-app notification above, re-sending this
        // every scan would text the employee once per dashboard load.
        final smsSentAt = contract.employeeSmsReminderSentAt;
        if (smsSentAt == null || now.difference(smsSentAt) >= _guardianLinkResendAfter) {
          final employee = await EmployeeProfileService.fetchBySignupId(contract.employeeId);
          final phone = employee?.phoneNumber.trim() ?? '';
          if (employee != null && phone.isNotEmpty && employee.smsOptIn) {
            final ownerSettings = await OwnerSettingsService.fetch();
            final businessName =
                ownerSettings.companyName.trim().isEmpty ? 'Your employer' : ownerSettings.companyName.trim();
            unawaited(CommsService.sendSms(
              to: phone,
              audience: 'employee',
              body: '$businessName: Your employment contract is still waiting on your signature. '
                  'Log in to your account to review and sign it. Reply STOP to opt out.',
            ));
            await ContractService.markEmployeeSmsReminderSent(contract.employeeId);
          }
        }
        continue;
      }

      if (contract.status != ContractStatus.pendingGuardianSignature) continue;
      if (contract.guardianEmail.trim().isEmpty) continue;
      if (contract.guardianReminderCount >= _guardianLinkMaxReminders) continue;
      final sentAt = contract.guardianSignTokenSentAt;
      if (sentAt != null && now.difference(sentAt) < _guardianLinkResendAfter) continue;

      final token = await FirebaseAuth.instance.currentUser?.getIdToken();
      if (token == null) continue;
      try {
        await ContractApiService.sendGuardianLink(recordId: contract.id, authToken: token);
      } catch (_) {
        // best-effort — a failed resend here shouldn't block the rest of
        // the dashboard's reminder scan, same as every other check above
      }

      final employee = await EmployeeProfileService.fetchBySignupId(contract.employeeId);
      await NotificationService.create(
        recipientRole: 'owner',
        recipientId: ownerNotificationRecipientId,
        type: NotificationType.contractPending,
        title: 'Guardian signature still pending',
        body:
            '${employee?.fullName ?? 'An employee'}\'s guardian hasn\'t signed their contract yet — resent the link.',
        relatedId: contract.id,
      );
    }
  }
}
