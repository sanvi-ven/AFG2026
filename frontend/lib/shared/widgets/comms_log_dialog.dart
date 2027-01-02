import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../models/comms_entry.dart';
import 'app_selection.dart';

/// the texts, calls and emails with someone, as logged in Anchor. Read-only:
/// replies happen in Quo or the info@ inbox (or through Claude).
Future<void> showCommsLogDialog(
  BuildContext context, {
  required String title,
  required Stream<List<CommsEntry>> entries,
}) {
  return showAppDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 560,
        height: 520,
        child: StreamBuilder<List<CommsEntry>>(
          stream: entries,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(child: Text('Could not load the conversation: ${snapshot.error}'));
            }
            if (!snapshot.hasData) return const Center(child: CircularProgressIndicator());
            final list = snapshot.data!;
            if (list.isEmpty) {
              return const Center(
                child: Text('Nothing logged yet. Texts and calls on the Quo line and '
                    'emails in info@ show up here automatically.'),
              );
            }
            return ListView.separated(
              itemCount: list.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, i) => _EntryBubble(entry: list[i]),
            );
          },
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
      ],
    ),
  );
}

class _EntryBubble extends StatelessWidget {
  const _EntryBubble({required this.entry});

  final CommsEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final icon = switch (entry.channel) {
      'email' => Icons.email_outlined,
      'call' => Icons.call_outlined,
      _ => Icons.sms_outlined,
    };
    final color = entry.isInbound
        ? theme.colorScheme.surfaceContainerHighest
        : theme.colorScheme.primaryContainer;
    final tag = entry.kind == 'first_contact'
        ? ' · first reply'
        : entry.kind == 'follow_up'
            ? ' · follow-up'
            : '';
    return Align(
      alignment: entry.isInbound ? Alignment.centerLeft : Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(10)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 14),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      '${entry.senderLabel} · ${DateFormat('MMM d, h:mm a').format(entry.at)}$tag',
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                ],
              ),
              if (entry.subject.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(entry.subject, style: const TextStyle(fontWeight: FontWeight.w600)),
                ),
              const SizedBox(height: 4),
              SelectableText(entry.body.isEmpty ? '(no text)' : entry.body),
            ],
          ),
        ),
      ),
    );
  }
}
