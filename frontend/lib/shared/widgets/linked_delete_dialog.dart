import 'package:flutter/material.dart';

import '../../core/services/linked_delete_service.dart';
import 'app_selection.dart';

/// "Delete INV-0042?" with everything that will also be deleted. True = yes.
Future<bool> confirmLinkedDelete(
    BuildContext context, LinkedDelete plan) async {
  final also = plan.alsoDeleted;
  final blocker = plan.blocker;
  final confirmed = await showAppDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(blocker == null
          ? 'Delete ${plan.title} permanently?'
          : "Can't delete ${plan.title} yet"),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: blocker != null
              ? [Text(blocker)]
              : [
                  if (also.isNotEmpty) ...[
                    const Text('This will also be deleted:'),
                    const SizedBox(height: 8),
                    for (final line in also)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text('• $line',
                            style:
                                const TextStyle(fontWeight: FontWeight.w600)),
                      ),
                    const SizedBox(height: 8),
                  ],
                  for (final warning in plan.warnings)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(warning),
                    ),
                  const Text("This can't be undone."),
                ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(blocker == null ? 'Cancel' : 'OK')),
        if (blocker == null)
          FilledButton(
              style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                  foregroundColor: Theme.of(context).colorScheme.onError),
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(also.isEmpty ? 'Delete' : 'Delete all')),
      ],
    ),
  );
  return confirmed == true;
}
