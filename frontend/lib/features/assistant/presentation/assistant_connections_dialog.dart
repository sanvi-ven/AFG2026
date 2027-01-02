import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/services/assistant_connection_service.dart';
import '../../../shared/widgets/app_selection.dart';

/// Owner Settings → Connected Assistants: every assistant the owner has
/// approved through AssistantAuthorizePage, with a Disconnect button that
/// ends its access immediately (the backend deletes its tokens).
class AssistantConnectionsDialog extends StatelessWidget {
  const AssistantConnectionsDialog({super.key});

  static Future<void> show(BuildContext context) =>
      showAppDialog<void>(context: context, builder: (_) => const AssistantConnectionsDialog());

  @override
  Widget build(BuildContext context) {
    final format = DateFormat('MMM d, y h:mm a');
    return AlertDialog(
      title: const Text('Connected Assistants'),
      content: SizedBox(
        width: 480,
        child: StreamBuilder<List<AssistantConnection>>(
          stream: AssistantConnectionService.watchConnections(),
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return const Text('Could not load connections.');
            }
            if (!snapshot.hasData) {
              return const SizedBox(height: 80, child: Center(child: CircularProgressIndicator()));
            }
            final active = snapshot.data!.where((c) => c.isActive).toList();
            if (active.isEmpty) {
              return const Text('No assistants are connected. To connect Claude, add Anchor as a '
                  'custom connector in Claude and approve it when Anchor asks.');
            }
            return ListView(
              shrinkWrap: true,
              children: [
                for (final connection in active)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.smart_toy_outlined),
                    title: Text(connection.clientName),
                    subtitle: Text([
                      if (connection.redirectHost.isNotEmpty) connection.redirectHost,
                      if (connection.createdAt != null) 'Connected ${format.format(connection.createdAt!)}',
                      if (connection.lastActiveAt != null)
                        'Last signed in ${format.format(connection.lastActiveAt!)}',
                    ].join('\n')),
                    isThreeLine: true,
                    trailing: TextButton(
                      onPressed: () => _disconnect(context, connection),
                      style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
                      child: const Text('Disconnect'),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
      ],
    );
  }

  Future<void> _disconnect(BuildContext context, AssistantConnection connection) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Disconnect ${connection.clientName}?'),
        content: const Text('It will lose access to Anchor right away. You can connect it again '
            'later from Claude.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final token = await FirebaseAuth.instance.currentUser?.getIdToken();
      if (token == null) throw Exception('Sign in again and retry.');
      await AssistantConnectionService.revoke(connection.id, token);
      messenger.showSnackBar(SnackBar(content: Text('${connection.clientName} disconnected.')));
    } catch (error) {
      messenger.showSnackBar(SnackBar(
          content: Text('Could not disconnect: ${error.toString().replaceFirst('Exception: ', '')}')));
    }
  }
}
