import '../config/app_config.dart';
import 'api_client.dart';

/// Anchor's own password reset (backend/app/api/v1/routes/password_reset.py).
/// Emails come from noreply@rplandscaping.org via Resend, and the link opens
/// ResetPasswordPage. Replaces Firebase's sendPasswordResetEmail.
class PasswordResetApiService {
  PasswordResetApiService._();

  static const _base = '/api/v1/auth/password-reset';

  /// pre-auth "Forgot password?". The backend answers the same way whether
  /// or not the email has an account, so there's nothing to read back.
  static Future<void> request(String email) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl);
    await client.postJson('$_base/request', {'email': email.trim()});
  }

  /// pre-auth: whether a reset link is still usable, plus a masked email.
  static Future<({bool valid, String emailHint})> check(String token) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl);
    final response = await client.getJson('$_base/check?token=${Uri.encodeQueryComponent(token)}');
    return (
      valid: response['valid'] as bool? ?? false,
      emailHint: response['email_hint'] as String? ?? '',
    );
  }

  /// pre-auth: set the new password. Throws with the backend's message.
  static Future<void> confirm({required String token, required String newPassword}) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl);
    await client.postJson('$_base/confirm', {'token': token, 'new_password': newPassword});
  }

  /// owner: email a reset link to an employee or client. Also returns the
  /// link so the owner can text it if the email doesn't arrive.
  static Future<({String email, bool emailSent, String link})> ownerSend({
    required String role,
    required String profileId,
    required String authToken,
  }) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl, authToken: authToken);
    final response = await client.postJson('$_base/send', {'role': role, 'profile_id': profileId});
    return (
      email: response['email'] as String? ?? '',
      emailSent: response['email_sent'] as bool? ?? false,
      link: response['link'] as String? ?? '',
    );
  }
}
