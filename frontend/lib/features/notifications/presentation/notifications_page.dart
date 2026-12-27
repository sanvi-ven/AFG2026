import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/notification_service.dart';
import '../../../core/state/client_session.dart';
import '../../../core/state/employee_session.dart';
import '../../../models/app_notification.dart';
import '../../../shared/widgets/app_scaffold.dart';

/// resolve the current user's notification recipient id for [role]; null if
/// no session is available yet (e.g. still logging in)
String? recipientIdFor(String role) {
  if (role == 'owner') return ownerNotificationRecipientId;
  if (role == 'client') return ClientSession.profile.value?.signupId;
  if (role == 'employee') return EmployeeSession.profile.value?.employeeId;
  return null;
}

class NotificationsPage extends StatelessWidget {
  const NotificationsPage({required this.role, this.authToken, super.key});

  final String role;
  final String? authToken;

  void _open(BuildContext context, AppNotification notification) {
    if (!notification.isRead) {
      NotificationService.markRead(notification.id);
    }
    final relatedId = notification.relatedId;
    if (relatedId == null || relatedId.isEmpty) return;

    // equipment notifications deep-link to the equipment detail page, which
    // reads its target from an 'equipmentId' argument (see AppRouter).
    if (notification.type == NotificationType.serviceDue ||
        notification.type == NotificationType.lowStock) {
      Navigator.pushNamed(
        context,
        AppRouter.equipmentDetail,
        arguments: {
          'role': role,
          'authToken': authToken,
          'equipmentId': relatedId,
        },
      );
      return;
    }

    // contractPending's relatedId is the employment_contracts doc id, which
    // is always the employeeId (see ContractService — doc id == employeeId).
    if (notification.type == NotificationType.contractPending) {
      Navigator.pushNamed(
        context,
        AppRouter.contractDetail,
        arguments: {
          'role': role,
          'authToken': authToken,
          'employeeId': relatedId,
        },
      );
      return;
    }

    // an online quote was approved: open it on the estimate and go straight
    // into scheduling it
    if (notification.type == NotificationType.quoteApproved ||
        notification.type == NotificationType.quoteScheduleReminder) {
      Navigator.pushNamed(
        context,
        AppRouter.estimates,
        arguments: {
          'role': role,
          'authToken': authToken,
          'highlightId': relatedId,
          'scheduleEstimateId': relatedId,
        },
      );
      return;
    }

    final route = switch (notification.type) {
      NotificationType.invoiceOverdue ||
      NotificationType.mowingInvoice ||
      NotificationType.paymentReceived ||
      NotificationType.paymentProblem ||
      NotificationType.mowingProblem =>
        AppRouter.invoices,
      NotificationType.mowingInterest => AppRouter.clients,
      NotificationType.appFeedback => AppRouter.feedback,
      NotificationType.mowingScheduleHeld ||
      NotificationType.estimateDraft ||
      NotificationType.quoteViewed ||
      NotificationType.quoteChangesRequested =>
        AppRouter.estimates,
      NotificationType.leadMessageQueued ||
      NotificationType.leadMessageProblem ||
      NotificationType.leadNeedsYou =>
        AppRouter.requests,
      _ => AppRouter.appointments,
    };
    Navigator.pushNamed(
      context,
      route,
      arguments: {'role': role, 'authToken': authToken, 'highlightId': relatedId},
    );
  }

  @override
  Widget build(BuildContext context) {
    final recipientId = recipientIdFor(role);

    return AppScaffold(
      title: 'Notifications',
      role: role,
      authToken: authToken,
      selectedRoute: AppRouter.notifications,
      body: recipientId == null
          ? const Center(child: Text('Log in to see your notifications.'))
          : StreamBuilder<List<AppNotification>>(
              stream: NotificationService.watchForRecipient(role, recipientId),
              builder: (context, snapshot) {
                final notifications = snapshot.data ?? const <AppNotification>[];
                if (notifications.isEmpty) {
                  return const Center(child: Text('No notifications yet.'));
                }

                return ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: notifications.length,
                  itemBuilder: (context, index) {
                    final notification = notifications[index];
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      color: notification.isRead ? null : Theme.of(context).colorScheme.primaryContainer,
                      child: ListTile(
                        title: Text(notification.title),
                        subtitle: Text(
                          '${notification.body}\n${DateFormat('MMM d, h:mm a').format(notification.createdAt)}',
                        ),
                        isThreeLine: true,
                        onTap: () => _open(context, notification),
                      ),
                    );
                  },
                );
              },
            ),
    );
  }
}
