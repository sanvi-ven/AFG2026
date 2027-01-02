import 'package:flutter/material.dart';

import '../../core/router/app_router.dart';
import '../../core/services/feedback_service.dart';
import 'app_selection.dart';

/// the "Send feedback" button's dialog: what got in the way or what the app
/// couldn't do. Open to every signed-in role; the owner reads them all on
/// the Feedback page.
Future<void> showFeedbackDialog(
  BuildContext context, {
  required String role,
  required String area,
  String? authToken,
}) {
  return showAppDialog<void>(
    context: context,
    builder: (_) => _FeedbackDialog(role: role, area: area, authToken: authToken),
  );
}

class _FeedbackDialog extends StatefulWidget {
  const _FeedbackDialog({required this.role, required this.area, this.authToken});

  final String role;
  final String area;
  final String? authToken;

  @override
  State<_FeedbackDialog> createState() => _FeedbackDialogState();
}

class _FeedbackDialogState extends State<_FeedbackDialog> {
  final _text = TextEditingController();
  late final _area = TextEditingController(text: widget.area);
  bool _sending = false;
  String? _error;

  @override
  void dispose() {
    _text.dispose();
    _area.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_text.text.trim().isEmpty) {
      setState(() => _error = 'Tell us what happened first.');
      return;
    }
    setState(() {
      _sending = true;
      _error = null;
    });
    try {
      await FeedbackService.submit(
          role: widget.role, text: _text.text, area: _area.text);
      if (!mounted) return;
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Thanks! Your feedback was sent.')));
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _error = error.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isOwner = widget.role == 'owner';
    return AlertDialog(
      title: const Text('Send feedback'),
      content: SizedBox(
        width: 440,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                  'Was something hard to do, missing, or not possible in the app? Tell us what you were trying to do.'),
              const SizedBox(height: 12),
              TextField(
                controller: _text,
                autofocus: true,
                maxLines: 6,
                minLines: 4,
                maxLength: 2000,
                decoration: const InputDecoration(
                  labelText: 'What got in your way?',
                  hintText: 'e.g. I wanted to reschedule but couldn\'t pick a time',
                  border: OutlineInputBorder(),
                ),
              ),
              TextField(
                controller: _area,
                maxLength: 100,
                decoration: const InputDecoration(
                  labelText: 'Where in the app? (optional)',
                  border: OutlineInputBorder(),
                ),
              ),
              if (_error != null)
                Text(_error!,
                    style: TextStyle(color: Theme.of(context).colorScheme.error)),
            ],
          ),
        ),
      ),
      actions: [
        if (isOwner)
          TextButton(
            onPressed: () {
              Navigator.of(context).pop();
              Navigator.pushNamed(context, AppRouter.feedback,
                  arguments: {'role': widget.role, 'authToken': widget.authToken});
            },
            child: const Text('See all feedback'),
          ),
        TextButton(
          onPressed: _sending ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _sending ? null : _send,
          child: _sending
              ? const SizedBox(
                  width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Send'),
        ),
      ],
    );
  }
}
