import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import '../../../shared/widgets/app_selection.dart';

/// the owner's notes for Claude's automatic replies to leads. Every reply
/// includes this text (backend lead_autoreply_service.py reads
/// assistant_config/lead_replies). Owner-only in firestore.rules.
class AutoReplyInstructionsDialog extends StatefulWidget {
  const AutoReplyInstructionsDialog({super.key});

  static Future<void> show(BuildContext context) =>
      showAppDialog(context: context, builder: (_) => const AutoReplyInstructionsDialog());

  @override
  State<AutoReplyInstructionsDialog> createState() => _AutoReplyInstructionsDialogState();
}

class _AutoReplyInstructionsDialogState extends State<AutoReplyInstructionsDialog> {
  static final _doc = FirebaseFirestore.instance.collection('assistant_config').doc('lead_replies');
  final _controller = TextEditingController();
  bool _loading = true;
  bool _saving = false;
  String? _error;

  static const _example = '''Example:
- We serve Holden, Worcester, Paxton, Rutland and Princeton.
- Estimates are free. Ryan comes out to walk the property, usually within a few days.
- We don't do tree removal or hardscaping (patios, walls).
- Spring cleanups start in late March. Mowing is weekly or biweekly, April through October.
- If someone asks about price, say Ryan will put together a free estimate after seeing the property.''';

  @override
  void initState() {
    super.initState();
    _doc.get().then((snap) {
      if (!mounted) return;
      setState(() {
        _controller.text = (snap.data()?['instructions'] as String?) ?? '';
        _loading = false;
      });
    }).catchError((_) {
      if (mounted) setState(() => _loading = false);
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await _doc.set({'instructions': _controller.text.trim(), 'updatedAt': FieldValue.serverTimestamp()});
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Couldn\'t save. Try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Auto-reply instructions'),
      content: SizedBox(
        width: 560,
        child: _loading
            ? const SizedBox(height: 120, child: Center(child: CircularProgressIndicator()))
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Claude reads this before every reply it writes to a lead. Tell it what it should know about '
                    'the business: where you work, what you do and don\'t do, how estimates work, what to say '
                    'about pricing. Clients never see this.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _controller,
                    minLines: 10,
                    maxLines: 18,
                    maxLength: 8000,
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      hintText: _example,
                    ),
                  ),
                  if (_error != null)
                    Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                ],
              ),
      ),
      actions: [
        TextButton(onPressed: _saving ? null : () => Navigator.of(context).pop(), child: const Text('Cancel')),
        FilledButton(onPressed: _saving || _loading ? null : _save, child: const Text('Save')),
      ],
    );
  }
}
