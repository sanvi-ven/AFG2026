import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/services/assistant_connection_service.dart';
import '../../../shared/widgets/app_logo.dart';

/// Consent page for connecting an assistant (Claude) to Anchor over OAuth:
/// `/assistant/authorize?request=<id>`. The backend's /authorize sends the
/// browser here; reached only through app.dart's _resolveInitialHome()
/// carve-out. The owner always re-enters their password (the backend
/// refuses an approval from a login older than 15 minutes), then Allow sends
/// the browser back to Claude with a one-time code.
class AssistantAuthorizePage extends StatefulWidget {
  const AssistantAuthorizePage({required this.requestId, super.key});

  final String requestId;

  @override
  State<AssistantAuthorizePage> createState() => _AssistantAuthorizePageState();
}

class _AssistantAuthorizePageState extends State<AssistantAuthorizePage> {
  final _formKey = GlobalKey<FormState>();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  late final Future<AssistantConnectRequest> _requestFuture;
  bool _obscure = true;
  bool _busy = false;
  bool _leaving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _emailController.text = FirebaseAuth.instance.currentUser?.email ?? '';
    _requestFuture = widget.requestId.isEmpty
        ? Future.error(Exception('This connection link is incomplete. Start again from Claude.'))
        : AssistantConnectionService.describe(widget.requestId);
  }

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  String _message(Object error) {
    if (error is FirebaseAuthException) {
      return switch (error.code) {
        'wrong-password' || 'invalid-credential' || 'user-not-found' => 'Wrong email or password.',
        'too-many-requests' => 'Too many attempts. Wait a minute and try again.',
        _ => 'Could not sign in (${error.code}).',
      };
    }
    return error.toString().replaceFirst('Exception: ', '');
  }

  Future<void> _goTo(String url) async {
    setState(() => _leaving = true);
    await launchUrl(Uri.parse(url), webOnlyWindowName: '_self');
  }

  Future<void> _allow() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final credential = await FirebaseAuth.instance.signInWithEmailAndPassword(
        email: _emailController.text.trim(),
        password: _passwordController.text,
      );
      final tokenResult = await credential.user!.getIdTokenResult(true);
      if (tokenResult.claims?['role'] != 'owner') {
        throw Exception('Only the business owner can connect an assistant to Anchor.');
      }
      final redirectUrl = await AssistantConnectionService.approve(widget.requestId, tokenResult.token!);
      await _goTo(redirectUrl);
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deny() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _goTo(await AssistantConnectionService.deny(widget.requestId));
    } catch (error) {
      if (mounted) setState(() => _error = _message(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: FutureBuilder<AssistantConnectRequest>(
                  future: _requestFuture,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const SizedBox(height: 160, child: Center(child: CircularProgressIndicator()));
                    }
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Center(child: AppLogo(size: 72)),
                        const SizedBox(height: 12),
                        Text('Connect an assistant', style: Theme.of(context).textTheme.headlineSmall),
                        const SizedBox(height: 12),
                        if (_leaving)
                          const Text('Returning you to Claude…')
                        else if (snapshot.hasError)
                          Text(_message(snapshot.error!))
                        else
                          ..._consentView(snapshot.data!),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _consentView(AssistantConnectRequest request) {
    final theme = Theme.of(context);
    return [
      Text.rich(TextSpan(children: [
        TextSpan(text: request.clientName, style: const TextStyle(fontWeight: FontWeight.bold)),
        const TextSpan(text: ' wants to connect to your Anchor account'),
        if (request.redirectHost.isNotEmpty) ...[
          const TextSpan(text: ' and will return you to '),
          TextSpan(text: request.redirectHost, style: const TextStyle(fontWeight: FontWeight.bold)),
        ],
        const TextSpan(text: '.'),
      ])),
      const SizedBox(height: 12),
      const Text('If you allow it, the assistant can:'),
      const SizedBox(height: 4),
      const Text('• See your clients, quote requests, jobs, estimates and invoices\n'
          '• Add staff-only notes, log new quote requests, decline requests, '
          'and flag things in your notifications'),
      const SizedBox(height: 4),
      Text('It cannot text or email clients, send estimates or invoices, or delete anything. '
          'You can disconnect it any time in Owner Settings → Connected Assistants.',
          style: theme.textTheme.bodySmall),
      const SizedBox(height: 12),
      Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.errorContainer.withValues(alpha: 0.4),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Text('Only allow this if you just clicked "Connect" in Claude yourself. '
            'If someone sent you this link, click Deny.'),
      ),
      const SizedBox(height: 16),
      const Text('Sign in with your owner account to allow:'),
      const SizedBox(height: 12),
      Form(
        key: _formKey,
        child: Column(
          children: [
            TextFormField(
              controller: _emailController,
              keyboardType: TextInputType.emailAddress,
              autofillHints: const [AutofillHints.email],
              decoration: const InputDecoration(labelText: 'Email', border: OutlineInputBorder()),
              validator: (value) => (value ?? '').trim().isEmpty ? 'Enter your email.' : null,
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _passwordController,
              obscureText: _obscure,
              autofillHints: const [AutofillHints.password],
              decoration: InputDecoration(
                labelText: 'Password',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                  tooltip: _obscure ? 'Show password' : 'Hide password',
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
              validator: (value) => (value ?? '').isEmpty ? 'Enter your password.' : null,
              onFieldSubmitted: (_) => _busy ? null : _allow(),
            ),
          ],
        ),
      ),
      if (_error != null) ...[
        const SizedBox(height: 12),
        Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
      ],
      const SizedBox(height: 16),
      Row(
        children: [
          Expanded(
            child: OutlinedButton(onPressed: _busy ? null : _deny, child: const Text('Deny')),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton(
              onPressed: _busy ? null : _allow,
              child: _busy
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Text('Sign in and allow'),
            ),
          ),
        ],
      ),
    ];
  }
}
