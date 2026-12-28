import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../config/app_config.dart';
import 'api_client.dart';
import 'shared_snapshots.dart';

/// what happened when an invoice was sent. [configured] false = online
/// payment isn't set up, so nothing was sent and the caller falls back to
/// the plain text/email it used before pay links existed
typedef InvoiceSendResult = ({
  bool configured,
  bool sent,
  String channel,
  String reason
});

/// one autopay agreement a client made (backend autopay_consents, never
/// changed or deleted): the proof a bank asks for in a dispute
typedef AutopayAgreement = ({
  String text,
  String label,
  String invoiceNumber,
  DateTime? agreedAt,
  DateTime? endedAt,
  DateTime? copySentAt,
  String copyVia,
  String ip,
});

/// paying invoices online and autopay (backend services/payment_service.py,
/// which is the only thing that talks to Stripe or marks an invoice paid
/// from an online payment)
class InvoicePaymentService {
  InvoicePaymentService._();

  static Future<ApiClient> _client() async {
    final token = await FirebaseAuth.instance.currentUser?.getIdToken();
    return ApiClient(baseUrl: AppConfig.apiBaseUrl, authToken: token);
  }

  static bool? _enabled;

  /// whether online payment is set up; the pay buttons stay hidden until it
  /// is. Remembered once known, and asked again after a failed request.
  static Future<bool> isEnabled() async {
    final known = _enabled;
    if (known != null) return known;
    try {
      final client = await _client();
      final result = await client.getJson('/api/v1/payments/status');
      return _enabled = result['configured'] == true;
    } catch (_) {
      return false;
    }
  }

  /// the invoice's no-login pay link, or null when it can't be paid online
  /// (paid already, archived, or Stripe isn't set up)
  static Future<String?> payLink(String invoiceId) async {
    final client = await _client();
    final result = await client.postJson('/api/v1/invoice-links/$invoiceId', {});
    final url = (result['url'] as String? ?? '').trim();
    return url.isEmpty ? null : url;
  }

  /// owner: send the invoice with its pay link, on the channel the client
  /// uses. [automatic] respects the client's "send automatically" switch.
  static Future<InvoiceSendResult> send(String invoiceId,
      {bool reminder = false, bool automatic = true}) async {
    final client = await _client();
    final result =
        await client.postJson('/api/v1/invoice-links/$invoiceId/send', {
      'kind': reminder ? 'reminder' : 'invoice',
      'automatic': automatic,
    });
    return (
      configured: result['configured'] == true,
      sent: result['sent'] == true,
      channel: (result['channel'] as String? ?? '').trim(),
      reason: (result['reason'] as String? ?? '').trim(),
    );
  }

  /// owner: "Visa ending 4242" while this client's autopay is on, else null
  static Stream<String?> watchAutopay(String clientId) {
    return FirebaseFirestore.instance
        .collection('client_autopay')
        .doc(clientId)
        .sharedSnapshots()
        .map((snap) {
      final data = snap.data();
      if (data == null || data['status'] != 'on') return null;
      return (data['label'] as String? ?? 'saved payment method').trim();
    });
  }

  /// owner: every autopay agreement this client has made, newest first
  static Future<List<AutopayAgreement>> fetchAgreements(
      String clientId) async {
    final snap = await FirebaseFirestore.instance
        .collection('autopay_consents')
        .where('clientId', isEqualTo: clientId)
        .get();
    DateTime? date(Object? v) => v is Timestamp ? v.toDate() : null;
    String str(Object? v) => (v as String? ?? '').trim();
    final list = <AutopayAgreement>[
      for (final d in snap.docs.map((doc) => doc.data()))
        (
          text: str(d['text']),
          label: str(d['label']),
          invoiceNumber: str(d['invoiceNumber']),
          agreedAt: date(d['at']),
          endedAt: date(d['endedAt']),
          copySentAt: date(d['copySentAt']),
          copyVia: str(d['copyVia']),
          ip: str(d['ip']),
        ),
    ];
    list.sort((a, b) =>
        (b.agreedAt ?? DateTime(0)).compareTo(a.agreedAt ?? DateTime(0)));
    return list;
  }

  static Future<void> turnOffAutopay(String clientId) async {
    final client = await _client();
    await client.postJson('/api/v1/autopay/$clientId/off', {});
  }
}
