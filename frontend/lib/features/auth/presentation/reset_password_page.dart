import 'package:flutter/material.dart';

import '../../../core/services/password_reset_api_service.dart';
import '../../../shared/widgets/app_logo.dart';
import 'login_page.dart';

/// pre-auth page the emailed reset link opens (/reset-password?token=...).
/// Reached only through app.dart's _resolveInitialHome() cold-link
/// carve-out. The token is the whole credential here, checked and spent by
/// the backend (routes/password_reset.py).
class ResetPasswordPage extends StatefulWidget {
  const ResetPasswordPage({required this.token, super.key});

  final String token;

  @override
  State<ResetPasswordPage> createState() => _ResetPasswordPageState();
}

class _ResetPasswordPageState extends State<ResetPasswordPage> {
  final _formKey = GlobalKey<FormState>();
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  late final Future<({bool valid, String emailHint})> _checkFuture;
  bool _obscure = true;
  bool _isSaving = false;
  bool _done = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _checkFuture = widget.token.isEmpty
        ? Future.value((valid: false, emailHint: ''))
        : PasswordResetApiService.check(widget.token);
  }

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _isSaving = true;
      _error = null;
    });
    try {
      await PasswordResetApiService.confirm(token: widget.token, newPassword: _passwordController.text);
      if (mounted) setState(() => _done = true);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  void _goToLogin() {
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute<void>(builder: (_) => const LoginPage()),
      (_) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: FutureBuilder<({bool valid, String emailHint})>(
                  future: _checkFuture,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const SizedBox(height: 160, child: Center(child: CircularProgressIndicator()));
                    }
                    final result = snapshot.data;
                    final valid = !snapshot.hasError && (result?.valid ?? false);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Center(child: AppLogo(size: 72)),
                        const SizedBox(height: 12),
                        Text('Reset password', style: Theme.of(context).textTheme.headlineSmall),
                        const SizedBox(height: 12),
                        if (_done) ..._doneView() else if (!valid) ..._invalidView(snapshot.hasError)
                        else ..._formView(result!.emailHint),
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

  List<Widget> _doneView() => [
        const Text('Your password was updated. Sign in with your new password.'),
        const SizedBox(height: 16),
        FilledButton(onPressed: _goToLogin, child: const Text('Go to sign in')),
      ];

  List<Widget> _invalidView(bool networkError) => [
        Text(networkError
            ? 'Could not check this link. Check your connection and reload the page.'
            : 'This reset link is invalid, has already been used, or has expired. '
                'Go to sign in, enter your email, and tap "Forgot password?" to get a new one.'),
        const SizedBox(height: 16),
        FilledButton(onPressed: _goToLogin, child: const Text('Go to sign in')),
      ];

  List<Widget> _formView(String emailHint) => [
        if (emailHint.isNotEmpty) Text('Choose a new password for $emailHint.'),
        const SizedBox(height: 16),
        Form(
          key: _formKey,
          child: Column(
            children: [
              TextFormField(
                controller: _passwordController,
                obscureText: _obscure,
                autofillHints: const [AutofillHints.newPassword],
                decoration: InputDecoration(
                  labelText: 'New password',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                    tooltip: _obscure ? 'Show password' : 'Hide password',
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
                validator: (value) =>
                    (value ?? '').length < 8 ? 'Use at least 8 characters.' : null,
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _confirmController,
                obscureText: _obscure,
                autofillHints: const [AutofillHints.newPassword],
                decoration: const InputDecoration(
                  labelText: 'Confirm new password',
                  border: OutlineInputBorder(),
                ),
                validator: (value) =>
                    value != _passwordController.text ? 'Passwords do not match.' : null,
                onFieldSubmitted: (_) => _isSaving ? null : _save(),
              ),
            ],
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ],
        const SizedBox(height: 16),
        FilledButton(
          onPressed: _isSaving ? null : _save,
          child: _isSaving
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Text('Save new password'),
        ),
      ];
}
