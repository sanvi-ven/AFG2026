import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/services/lead_outbox_service.dart';
import '../../../models/queued_lead_message.dart';
import '../../../shared/widgets/app_selection.dart';

/// messages Claude wrote to leads, waiting for the owner. Each one sends at
/// its time unless the owner cancels it here.
class QueuedMessagesSection extends StatelessWidget {
  const QueuedMessagesSection({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<List<QueuedLeadMessage>>(
      stream: LeadOutboxService.watchQueued(),
      builder: (context, snapshot) {
        final messages = snapshot.data ?? const <QueuedLeadMessage>[];
        if (messages.isEmpty) return const SizedBox.shrink();
        final theme = Theme.of(context);
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Queued to send (${messages.length})',
                  style: theme.textTheme.titleMedium),
              const SizedBox(height: 2),
              Text(
                'Claude wrote these. Each one sends at its time unless you cancel it.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: 8),
              for (final message in messages) _QueuedCard(message: message),
            ],
          ),
        );
      },
    );
  }
}

class _QueuedCard extends StatelessWidget {
  const _QueuedCard({required this.message});

  final QueuedLeadMessage message;

  String _when(DateTime sendAt) {
    final now = DateTime.now();
    final local = sendAt.toLocal();
    final sameDay = local.year == now.year &&
        local.month == now.month &&
        local.day == now.day;
    final time = DateFormat('h:mm a').format(local);
    if (!local.isAfter(now)) return 'Sending shortly';
    if (!sameDay) return 'Sends ${DateFormat('EEE').format(local)} $time';
    final minutes = local.difference(now).inMinutes;
    return 'Sends $time (in ${minutes < 1 ? 'under a minute' : '$minutes min'})';
  }

  Future<void> _run(
      BuildContext context, Future<void> Function() action, String done) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await action();
      messenger.showSnackBar(SnackBar(content: Text(done)));
    } catch (_) {
      messenger.showSnackBar(const SnackBar(
          content: Text('It may have just sent. Check the conversation.')));
    }
  }

  Future<void> _edit(BuildContext context) async {
    final body = TextEditingController(text: message.body);
    final subject = TextEditingController(text: message.subject);
    final saved = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Edit message to ${message.leadName}'),
        content: SizedBox(
          width: 480,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (message.isEmail) ...[
                TextField(
                  controller: subject,
                  decoration: const InputDecoration(
                    labelText: 'Subject (blank continues the thread)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
              ],
              TextField(
                controller: body,
                minLines: 4,
                maxLines: 12,
                maxLength: message.isEmail ? null : 1600,
                decoration: const InputDecoration(border: OutlineInputBorder()),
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
              child: const Text('Save')),
        ],
      ),
    );
    if (saved != true || !context.mounted) return;
    if (body.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('The message can\'t be empty.')));
      return;
    }
    await _run(
      context,
      () => LeadOutboxService.edit(message.id,
          body: body.text, subject: message.isEmail ? subject.text : null),
      'Saved. It still sends at its time.',
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                    message.isEmail ? Icons.email_outlined : Icons.sms_outlined,
                    size: 18),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '${message.kindLabel} to ${message.leadName} by ${message.isEmail ? 'email' : 'text'}',
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                Text(_when(message.sendAt), style: theme.textTheme.bodySmall),
              ],
            ),
            if (message.isEmail && message.subject.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('Subject: ${message.subject}',
                  style: theme.textTheme.bodySmall),
            ],
            const SizedBox(height: 6),
            SelectableText(message.body),
            if (message.note.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('Claude\'s note: ${message.note}',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(fontStyle: FontStyle.italic)),
            ],
            if (message.editedByOwner) ...[
              const SizedBox(height: 4),
              Text('Edited by you', style: theme.textTheme.bodySmall),
            ],
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  onPressed: () => _run(
                      context,
                      () => LeadOutboxService.cancel(message.id),
                      'Cancelled. It won\'t be sent.'),
                  icon: const Icon(Icons.close, size: 16),
                  label: const Text('Cancel'),
                ),
                TextButton.icon(
                  onPressed: () => _edit(context),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('Edit'),
                ),
                TextButton.icon(
                  onPressed: () => _run(
                    context,
                    () => LeadOutboxService.sendNow(message.id),
                    'Sending within 5 minutes (8am–8pm).',
                  ),
                  icon: const Icon(Icons.send, size: 16),
                  label: const Text('Send now'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
