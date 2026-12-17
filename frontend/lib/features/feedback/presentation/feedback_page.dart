import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/feedback_service.dart';
import '../../../models/app_feedback.dart';
import '../../../shared/widgets/app_scaffold.dart';

/// owner-only: everything people said held them back in the app, to build
/// from later. Mark items done once they're handled.
class FeedbackPage extends StatefulWidget {
  const FeedbackPage({required this.role, this.authToken, super.key});

  final String role;
  final String? authToken;

  @override
  State<FeedbackPage> createState() => _FeedbackPageState();
}

class _FeedbackPageState extends State<FeedbackPage> {
  String _filter = 'new';

  static const _roleLabels = {'owner': 'You', 'employee': 'Employee', 'client': 'Client'};

  @override
  Widget build(BuildContext context) {
    if (widget.role != 'owner') return const SizedBox.shrink();
    return AppScaffold(
      title: 'Feedback',
      role: widget.role,
      authToken: widget.authToken,
      selectedRoute: AppRouter.feedback,
      body: StreamBuilder<List<AppFeedback>>(
        stream: FeedbackService.watchAll(),
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(child: Text('Failed to load feedback: ${snapshot.error}'));
          }
          final all = snapshot.data ?? const <AppFeedback>[];
          final shown = all.where((f) {
            if (_filter == 'new') return !f.isDone;
            if (_filter == 'done') return f.isDone;
            return true;
          }).toList();
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              SegmentedButton<String>(
                segments: [
                  ButtonSegment(
                      value: 'new',
                      label: Text('Open (${all.where((f) => !f.isDone).length})')),
                  const ButtonSegment(value: 'done', label: Text('Done')),
                  const ButtonSegment(value: 'all', label: Text('All')),
                ],
                selected: {_filter},
                onSelectionChanged: (s) => setState(() => _filter = s.first),
              ),
              const SizedBox(height: 12),
              if (shown.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: Text('Nothing here yet.')),
                ),
              for (final item in shown)
                Card(
                  margin: const EdgeInsets.only(bottom: 10),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${item.authorName} · ${_roleLabels[item.role] ?? item.role}',
                                style: const TextStyle(fontWeight: FontWeight.w700),
                              ),
                            ),
                            Text(DateFormat('MMM d, y · h:mm a').format(item.createdAt),
                                style: Theme.of(context).textTheme.bodySmall),
                          ],
                        ),
                        if (item.area.isNotEmpty)
                          Text('On: ${item.area}',
                              style: Theme.of(context).textTheme.bodySmall),
                        const SizedBox(height: 6),
                        SelectableText(item.text),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            TextButton.icon(
                              onPressed: () => FeedbackService.setDone(item.id, !item.isDone),
                              icon: Icon(item.isDone ? Icons.undo : Icons.check, size: 18),
                              label: Text(item.isDone ? 'Reopen' : 'Mark done'),
                            ),
                            IconButton(
                              tooltip: 'Delete',
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () => FeedbackService.delete(item.id),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
