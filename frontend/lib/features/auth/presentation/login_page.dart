//made with help of chatgpt 4.0: to create a login page scaffold & how to call backedend api to login client

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../../../core/router/app_router.dart';
import '../../../core/services/client_profile_service.dart';
import '../../../core/services/employee_profile_service.dart';
import '../../../core/services/password_reset_api_service.dart';
import '../../../core/state/client_session.dart';
import '../../../core/state/employee_session.dart';
import '../../../models/legal_document.dart';
import '../../../shared/widgets/app_logo.dart';
import '../../../shared/widgets/legal_link.dart';

/// login page for client email/password authentication
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  bool _isSubmitting = false;
  bool _isSendingReset = false;
  String? _error;
  String _selectedRole = 'client';

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _goToSignup() {
    Navigator.pushNamed(
      context,
      _selectedRole == 'employee' ? AppRouter.employeeSignup : AppRouter.clientSignup,
    );
  }

  void _goToOwnerSignin() {
    Navigator.pushNamed(context, AppRouter.ownerSignin);
  }

  void _goToClaimAccount() {
    Navigator.pushNamed(context, AppRouter.claimAccount);
  }

  /// Plain-language text for the FirebaseAuthException codes users actually hit.
  ///
  /// Firebase's own `error.message` for a simply-wrong password is "The supplied
  /// auth credential is incorrect, malformed or has expired." — which reads like a
  /// system fault rather than "wrong password," and has been reported as a bug on
  /// that basis. Anything unrecognised still falls through to Firebase's message.
  String _authErrorMessage(
    FirebaseAuthException error, {
    required String fallback,
  }) {
    switch (error.code) {
      case 'user-not-found':
      case 'invalid-credential':
      case 'invalid-login-credentials':
      case 'wrong-password':
        return 'Incorrect email or password. If you have forgotten your password, '
            'use "Forgot password?" below.';
      case 'invalid-email':
        return 'That email address does not look valid. Check it and try again.';
      case 'user-disabled':
        return 'This account has been disabled. Contact your manager for help.';
      case 'too-many-requests':
        return 'Too many attempts. Wait a few minutes and try again, or reset your '
            'password using "Forgot password?" below.';
      case 'network-request-failed':
        return 'Could not reach the server. Check your connection and try again.';
      default:
        return error.message ?? fallback;
    }
  }

  Future<void> _login() async {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    setState(() {
      _isSubmitting = true;
      _error = null;
    });

    try {
      final credential = await FirebaseAuth.instance.signInWithEmailAndPassword(
        email: _emailController.text.trim(),
        password: _passwordController.text,
      );
      final user = credential.user!;
      final tokenResult = await user.getIdTokenResult(true);
      final role = tokenResult.claims?['role'] as String?;

      if (role != _selectedRole) {
        await FirebaseAuth.instance.signOut();
        if (!mounted) return;
        setState(() {
          _error = role == null
              ? 'This account has not finished signing up.'
              : "That account is registered as ${role == 'employee' ? 'an employee' : 'a client'}, not ${_selectedRole == 'employee' ? 'an employee' : 'a client'}.";
        });
        return;
      }

      if (role == 'employee') {
        final profile = await EmployeeProfileService.fetchByUid(user.uid);
        if (profile == null) throw Exception('Employee profile not found.');
        EmployeeSession.setProfile(profile);
      } else {
        final profile = await ClientProfileService.fetchByUid(user.uid);
        if (profile == null) throw Exception('Client profile not found.');
        ClientSession.setProfile(profile);
      }

      final authToken = await user.getIdToken();
      if (!mounted) return;
      Navigator.pushReplacementNamed(
        context,
        AppRouter.dashboard,
        arguments: {'role': role, 'authToken': authToken},
      );
    } on FirebaseAuthException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = _authErrorMessage(error, fallback: 'Could not sign in.');
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _error = error.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) {
        setState(() => _isSubmitting = false);
      }
    }
  }

  Future<void> _forgotPassword() async {
    if (_isSendingReset) return;
    final email = _emailController.text.trim();
    if (email.isEmpty) {
      setState(() => _error = 'Enter your email above first, then tap "Forgot password?" again.');
      return;
    }

    setState(() {
      _isSendingReset = true;
      _error = null;
    });

    try {
      // Anchor's own reset (backend routes/password_reset.py), sent from
      // noreply@rplandscaping.org. The backend answers the same way whether
      // or not the email has an account, so the message can't say which.
      await PasswordResetApiService.request(email);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 8),
          content: Text(
            'If an account exists for $email, a reset link is on its way. '
            'It expires in 60 minutes. Check your spam folder if you don\'t see it.',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _error = error.toString().contains('email')
          ? 'That email address does not look valid. Check it and try again.'
          : 'Could not send the reset email. Check your connection and try again.');
    } finally {
      if (mounted) setState(() => _isSendingReset = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Center(child: AppLogo(size: 72)),
                  const SizedBox(height: 12),
                  Text('Anchor', style: Theme.of(context).textTheme.headlineSmall),
                  const SizedBox(height: 8),
                  Text(
                    'Enter your email and password to continue.',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 16),
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: 'client', label: Text('Client')),
                      ButtonSegment(value: 'employee', label: Text('Employee')),
                    ],
                    selected: {_selectedRole},
                    onSelectionChanged: (selection) {
                      setState(() => _selectedRole = selection.first);
                    },
                  ),
                  const SizedBox(height: 16),
                  Form(
                    key: _formKey,
                    child: Column(
                      children: [
                        TextFormField(
                          controller: _emailController,
                          decoration: const InputDecoration(
                            labelText: 'Email',
                            border: OutlineInputBorder(),
                          ),
                          keyboardType: TextInputType.emailAddress,
                          validator: (value) {
                            final input = value?.trim() ?? '';
                            if (input.isEmpty) {
                              return 'Email is required';
                            }
                            if (!input.contains('@')) {
                              return 'Enter a valid email';
                            }
                            return null;
                          },
                        ),
                        const SizedBox(height: 12),
                        TextFormField(
                          controller: _passwordController,
                          obscureText: true,
                          decoration: const InputDecoration(
                            labelText: 'Password',
                            border: OutlineInputBorder(),
                          ),
                          validator: (value) {
                            if ((value ?? '').isEmpty) {
                              return 'Password is required';
                            }
                            return null;
                          },
                          onFieldSubmitted: (_) => _isSubmitting ? null : _login(),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: _isSubmitting ? null : _login,
                    child: _isSubmitting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Log in'),
                  ),
                  const SizedBox(height: 8),
                  TextButton(
                    onPressed: (_isSubmitting || _isSendingReset) ? null : _forgotPassword,
                    child: _isSendingReset
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Forgot password?'),
                  ),
                  const SizedBox(height: 4),
                  OutlinedButton(
                    onPressed: _goToSignup,
                    child: Text(_selectedRole == 'employee' ? 'Create Employee Profile' : 'Create Client Profile'),
                  ),
                  if (_selectedRole == 'employee') ...[
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _goToOwnerSignin,
                      child: const Text('Business Owner Sign In'),
                    ),
                  ],
                  if (_selectedRole == 'client') ...[
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _goToClaimAccount,
                      child: const Text('Have work done already? Claim your account'),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: () => Navigator.pushNamed(context, AppRouter.requestWork),
                      child: const Text('New here? Request a Quote'),
                    ),
                  ],
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Text(
                      _error!,
                      style: TextStyle(color: Theme.of(context).colorScheme.error),
                    ),
                  ],
                  const SizedBox(height: 20),
                  Center(
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      children: [
                        const LegalLink(label: 'Privacy Policy', documentId: LegalDocumentIds.privacyPolicy),
                        const Text('  ·  '),
                        const LegalLink(label: 'Terms of Service', documentId: LegalDocumentIds.termsOfService),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
