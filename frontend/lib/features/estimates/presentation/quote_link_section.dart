import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/services/estimate_link_service.dart';
import '../../../core/services/estimate_pdf_service.dart';
import '../../../models/estimate.dart';
import '../../../shared/widgets/app_selection.dart';

final _when = DateFormat('MMM d, h:mm a');
final _day = DateFormat('MMM d');

/// owner only, on a sent estimate that's waiting on the client: the online
/// quote link (send it, copy it, preview it, replace it, turn it off) and
/// what the client has done with it so far
class QuoteLinkSection extends StatelessWidget {
  const QuoteLinkSection({required this.estimate, super.key});

  final Estimate estimate;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return StreamBuilder<EstimateLink?>(
      stream: EstimateLinkService.watch(estimate.id),
      builder: (context, snapshot) {
        final link = snapshot.data;
        final usable = link?.isUsable ?? false;
        final String status;
        if (link == null) {
          status =
              'Send a link so the client can pick their options, sign and approve online. No account needed.';
        } else if (usable) {
          final parts = <String>[
            if (link.sentAt != null)
              'Sent by ${link.sentVia == 'email' ? 'email' : 'text'} ${_when.format(link.sentAt!)}'
            else
              'Link made, not sent yet',
            link.views == 0
                ? 'not opened yet'
                : 'opened ${link.views} ${link.views == 1 ? 'time' : 'times'}'
                    '${link.lastViewedAt != null ? ' (last ${_when.format(link.lastViewedAt!)})' : ''}',
            if (link.expiresAt != null)
              'works until ${_day.format(link.expiresAt!)}',
          ];
          status = parts.join(' · ');
        } else {
          status =
              '${link.deadReason.isEmpty ? 'Link off' : link.deadReason}. Send a new link when you\'re ready.';
        }

        return Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            border: Border.all(color: theme.dividerColor),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.link,
                      size: 18,
                      color: usable
                          ? Colors.green.shade700
                          : theme.colorScheme.outline),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('Online quote',
                        style: theme.textTheme.titleSmall),
                  ),
                  if (link != null)
                    PopupMenuButton<String>(
                      tooltip: 'More',
                      icon: const Icon(Icons.more_horiz),
                      onSelected: (value) =>
                          _onMenu(context, value, link, usable),
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                            value: 'copy', child: Text('Copy link')),
                        if (usable)
                          const PopupMenuItem(
                              value: 'preview',
                              child: Text('Preview what they see')),
                        const PopupMenuItem(
                            value: 'new', child: Text('Make a new link')),
                        if (usable)
                          const PopupMenuItem(
                              value: 'off', child: Text('Turn off link')),
                      ],
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(status, style: theme.textTheme.bodySmall),
              if (estimate.groupId != null)
                Text(
                    'One link covers every property quoted together that\'s still waiting on the client.',
                    style: theme.textTheme.bodySmall),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () => showQuoteSendDialog(context,
                        estimate: estimate, newLink: link != null && !usable),
                    icon: const Icon(Icons.send_outlined, size: 18),
                    label: Text(link == null
                        ? 'Send quote link'
                        : usable
                            ? 'Send again'
                            : 'Send new link'),
                  ),
                  if (link == null)
                    OutlinedButton.icon(
                      onPressed: () => _copy(context, makeNew: true),
                      icon: const Icon(Icons.copy, size: 18),
                      label: const Text('Copy link'),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _onMenu(BuildContext context, String value, EstimateLink link,
      bool usable) async {
    switch (value) {
      case 'copy':
        await _copy(context, makeNew: !usable, existing: link.url);
      case 'preview':
        await launchUrl(Uri.parse('${link.url}?preview=1'),
            webOnlyWindowName: '_blank');
      case 'new':
        final ok = await _confirm(context,
            title: 'Make a new link?',
            body:
                'The link you sent before will stop working. You can copy or send the new one next.');
        if (ok && context.mounted) await _copy(context, makeNew: true);
      case 'off':
        final ok = await _confirm(context,
            title: 'Turn off this link?',
            body:
                'The client won\'t be able to open it anymore'
                '${estimate.groupId == null ? '' : ', for any of the properties on it'}. You can send a new one later.');
        if (!ok || !context.mounted) return;
        await _run(context, () => EstimateLinkService.revoke(estimate.id),
            'Link turned off.');
    }
  }

  Future<void> _copy(BuildContext context,
      {required bool makeNew, String? existing}) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final url = makeNew
          ? await EstimateLinkService.createLink(estimate.id)
          : existing ?? '';
      await Clipboard.setData(ClipboardData(text: url));
      messenger.showSnackBar(const SnackBar(
          content: Text(
              'Link copied. Paste it into a text or email to the client.')));
    } catch (error) {
      messenger.showSnackBar(SnackBar(content: Text('$error')));
    }
  }
}

Future<bool> _confirm(BuildContext context,
    {required String title, required String body}) async {
  final result = await showAppDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel')),
        FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue')),
      ],
    ),
  );
  return result ?? false;
}

Future<void> _run(
    BuildContext context, Future<void> Function() action, String done) async {
  final messenger = ScaffoldMessenger.of(context);
  try {
    await action();
    messenger.showSnackBar(SnackBar(content: Text(done)));
  } catch (error) {
    messenger.showSnackBar(SnackBar(content: Text('$error')));
  }
}

/// "Approved online by Jane Doe" on an estimate the client approved through
/// their link, with the signed copy
class ClientApprovalBanner extends StatefulWidget {
  const ClientApprovalBanner(
      {required this.estimate,
      required this.isOwner,
      this.signedGroup = const [],
      super.key});

  final Estimate estimate;

  /// everything quoted together that the client has signed, this included
  final List<Estimate> signedGroup;
  final bool isOwner;

  @override
  State<ClientApprovalBanner> createState() => _ClientApprovalBannerState();
}

class _ClientApprovalBannerState extends State<ClientApprovalBanner> {
  bool _downloading = false;

  Future<void> _download() async {
    setState(() => _downloading = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      // the normal estimate PDF, which carries the signature and approval
      // details for an estimate approved online
      await EstimatePdfService.generateAndDownloadEstimatePdf(
          estimate: widget.estimate, group: widget.signedGroup);
    } catch (error) {
      messenger.showSnackBar(SnackBar(content: Text('$error')));
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final approval = widget.estimate.clientApproval!;
    final details = [
      _when.format(approval.at),
      approval.signMethod == 'drawn' ? 'drew their signature' : 'typed their name',
      if (approval.agreedToPolicy) 'agreed to the policy',
    ].join(' · ');
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.green.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Approved online by ${approval.name}',
              style: const TextStyle(
                  color: Colors.green, fontWeight: FontWeight.w600)),
          Text(details, style: Theme.of(context).textTheme.bodySmall),
          if (widget.isOwner)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: _downloading ? null : _download,
                icon: _downloading
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.draw_outlined, size: 18),
                label: Text(widget.signedGroup.length > 1
                    ? 'Download signed PDF (${widget.signedGroup.length} properties)'
                    : 'Download signed PDF'),
              ),
            ),
        ],
      ),
    );
  }
}

/// pick text or email (defaulting to the channel the conversation is on),
/// edit the wording, send
Future<void> showQuoteSendDialog(BuildContext context,
    {required Estimate estimate, bool newLink = false}) async {
  final sent = await showAppDialog<String>(
    context: context,
    builder: (_) => _QuoteSendDialog(estimate: estimate, newLink: newLink),
  );
  if (sent != null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Quote link sent by $sent.')));
  }
}

class _QuoteSendDialog extends StatefulWidget {
  const _QuoteSendDialog({required this.estimate, required this.newLink});

  final Estimate estimate;
  final bool newLink;

  @override
  State<_QuoteSendDialog> createState() => _QuoteSendDialogState();
}

class _QuoteSendDialogState extends State<_QuoteSendDialog> {
  final _message = TextEditingController();
  final _subject = TextEditingController();
  QuoteSendOptions? _options;
  String? _loadError;
  String? _channel;
  bool _sending = false;
  String? _sendError;

  @override
  void initState() {
    super.initState();
    EstimateLinkService.sendOptions(widget.estimate.id).then((options) {
      if (!mounted) return;
      setState(() {
        _options = options;
        _channel = options.defaultChannel;
        _message.text = options.message;
        _subject.text = options.subject;
      });
    }).catchError((Object error) {
      if (mounted) setState(() => _loadError = '$error');
    });
  }

  @override
  void dispose() {
    _message.dispose();
    _subject.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final channel = _channel;
    if (channel == null) return;
    setState(() {
      _sending = true;
      _sendError = null;
    });
    try {
      await EstimateLinkService.send(
        estimateId: widget.estimate.id,
        channel: channel,
        message: _message.text.trim(),
        subject: _subject.text.trim(),
        newLink: widget.newLink,
      );
      if (mounted) Navigator.pop(context, channel);
    } catch (error) {
      if (mounted) {
        setState(() {
          _sending = false;
          _sendError = '$error'.replaceFirst('Exception: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final options = _options;
    final theme = Theme.of(context);
    Widget body;
    if (_loadError != null) {
      body = Text(_loadError!, style: TextStyle(color: theme.colorScheme.error));
    } else if (options == null) {
      body = const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    } else {
      final selected = _channel == 'email' ? options.email : options.text;
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SegmentedButton<String>(
            segments: [
              ButtonSegment(
                value: 'text',
                label: const Text('Text'),
                icon: const Icon(Icons.sms_outlined),
                enabled: options.text.available,
              ),
              ButtonSegment(
                value: 'email',
                label: const Text('Email'),
                icon: const Icon(Icons.email_outlined),
                enabled: options.email.available,
              ),
            ],
            selected: {if (_channel != null) _channel!},
            emptySelectionAllowed: true,
            onSelectionChanged: (value) =>
                setState(() => _channel = value.isEmpty ? null : value.first),
          ),
          const SizedBox(height: 8),
          if (_channel == null)
            Text(
              'This client can\'t be reached right now. '
              '${options.text.reason} ${options.email.reason}'
              ' Use Copy link and send it yourself.',
              style: TextStyle(color: theme.colorScheme.error),
            )
          else ...[
            Text('To ${selected.to}', style: theme.textTheme.bodySmall),
            if (_channel == options.defaultChannel && options.why.isNotEmpty)
              Text('Sending by $_channel because ${options.why}.',
                  style: theme.textTheme.bodySmall),
          ],
          for (final unavailable in [
            if (!options.text.available) 'Text: ${options.text.reason}',
            if (!options.email.available) 'Email: ${options.email.reason}',
          ])
            Text(unavailable,
                style: theme.textTheme.bodySmall
                    ?.copyWith(color: theme.colorScheme.outline)),
          const SizedBox(height: 12),
          if (_channel == 'email') ...[
            TextField(
              controller: _subject,
              decoration: const InputDecoration(
                labelText: 'Subject',
                helperText: 'Replies in your existing email thread use its subject instead.',
              ),
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            controller: _message,
            minLines: 3,
            maxLines: 6,
            maxLength: 1200,
            decoration: const InputDecoration(
              labelText: 'Message',
              helperText: '{link} becomes the quote link.',
              alignLabelWithHint: true,
            ),
          ),
          if (widget.newLink)
            Text('This sends a new link. Any older link stops working.',
                style: theme.textTheme.bodySmall),
          if (_sendError != null) ...[
            const SizedBox(height: 8),
            Text(_sendError!,
                style: TextStyle(color: theme.colorScheme.error)),
          ],
        ],
      );
    }

    return AlertDialog(
      title: Text(
          'Send ${options != null && options.numbers.length > 1 ? '${options.numbers.length} quotes (${options.numbers.join(', ')})' : widget.estimate.estimateNumber}'
          '${options != null && options.clientName.isNotEmpty ? ' to ${options.clientName}' : ''}'),
      content: SizedBox(width: 460, child: SingleChildScrollView(child: body)),
      actions: [
        TextButton(
            onPressed: _sending ? null : () => Navigator.pop(context),
            child: const Text('Cancel')),
        FilledButton.icon(
          onPressed:
              _sending || _channel == null || options == null ? null : _send,
          icon: _sending
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.send, size: 18),
          label: const Text('Send'),
        ),
      ],
    );
  }
}
