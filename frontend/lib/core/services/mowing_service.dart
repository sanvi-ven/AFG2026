import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../../models/mowing.dart';
import '../../models/scheduled_work.dart';
import '../config/app_config.dart';
import 'api_client.dart';
import 'shared_snapshots.dart';

/// mowing contracts after approval. The backend (services/mowing_service.py)
/// sends the schedule message and the "on the way" heads-up, and bills each
/// finished mow by itself; the app only marks skips and client settings.
class MowingService {
  MowingService._();

  static final _firestore = FirebaseFirestore.instance;

  static Future<ApiClient> _client() async {
    final token = await FirebaseAuth.instance.currentUser?.getIdToken();
    return ApiClient(baseUrl: AppConfig.apiBaseUrl, authToken: token);
  }

  /// owner: text or email the client their season schedule (the channel
  /// they use). Returns how it went out: 'text', 'email', or 'held' (no way
  /// to reach them yet; the owner gets a notification with the wording).
  /// [others]: contracts scheduled along with it, told in the same message
  static Future<String> sendScheduleNotice(String estimateId,
      {List<String> others = const []}) async {
    final client = await _client();
    final result =
        await client.postJson('/api/v1/mowing/$estimateId/schedule-notice', {'others': others});
    return (result['channel'] as String? ?? 'held').trim();
  }

  /// staff: after finishing a job, tell the crew's next client they're on
  /// the way, about [minutes] out. Returns a short result for a snackbar.
  static Future<({bool sent, String reason})> onTheWay({
    required String jobId,
    required int minutes,
  }) async {
    final client = await _client();
    final result = await client
        .postJson('/api/v1/jobs/$jobId/on-the-way', {'minutes': minutes});
    return (
      sent: result['sent'] as bool? ?? false,
      reason: (result['reason'] as String? ?? '').trim(),
    );
  }

  /// owner: skip one mow. [reason] 'client' (they asked, 72 hours ahead; the
  /// next mow is billed at the every-other-week rate) or 'weather' (drought
  /// or slow growth; nothing changes). The visit is archived, never billed.
  static Future<void> skipMow({required String workId, required String reason}) {
    return _firestore.collection('scheduled_work').doc(workId).set({
      'archived': true,
      'skipReason': reason,
      'skippedAt': DateTime.now(),
      'updatedAt': DateTime.now(),
    }, SetOptions(merge: true));
  }

  /// the policy's limit on skips the client asks for (weather skips don't count)
  static const maxClientSkips = 3;

  /// how many mows in this job's season the client already asked to skip
  static Future<int> clientSkipsInSeries(ScheduledWork work) async {
    final group = work.recurringGroupId;
    if (group == null || group.isEmpty) return 0;
    final snap = await _firestore
        .collection('scheduled_work')
        .where('recurringGroupId', isEqualTo: group)
        .get();
    return snap.docs.where((d) => d.data()['skipReason'] == 'client').length;
  }

  /// owner: per-client billing settings for mowing contracts.
  /// [monthly]: one invoice at the end of each month instead of one per mow.
  /// [autoSend]: false = invoices are still made, but nothing is sent to the
  /// client (the owner gets a notification to send it).
  static Future<void> updateClientBilling({
    required String clientId,
    bool? monthly,
    bool? autoSend,
  }) {
    return _firestore.collection('client_signups').doc(clientId).set({
      if (monthly != null) 'mowing_billing': monthly ? 'monthly' : 'per_mow',
      if (autoSend != null) 'auto_send_invoices': autoSend,
    }, SetOptions(merge: true));
  }

  static Stream<({bool monthly, bool autoSend})> watchClientBilling(
      String clientId) {
    return _firestore
        .collection('client_signups')
        .doc(clientId)
        .sharedSnapshots()
        .map((snap) {
      final data = snap.data() ?? const <String, dynamic>{};
      return (
        monthly: data['mowing_billing'] == 'monthly',
        autoSend: data['auto_send_invoices'] as bool? ?? true,
      );
    });
  }

  /// owner: the seasonal services this client said they're interested in,
  /// across their mowing estimates (names, in catalog order)
  static Stream<List<String>> watchClientInterests(String clientId) {
    return _firestore
        .collection('estimates')
        .where('clientId', isEqualTo: clientId)
        .where('type', isEqualTo: 'mowing')
        .sharedSnapshots()
        .map((snap) {
      final keys = <String>{};
      for (final doc in snap.docs) {
        final mowing = doc.data()['mowing'];
        if (mowing is! Map) continue;
        final selection = mowing['selection'];
        if (selection is! Map) continue;
        for (final k in (selection['interested'] as List? ?? const [])) {
          keys.add(k.toString());
        }
      }
      return [
        for (final o in MowingCatalog.seasonal)
          if (keys.contains(o.key)) o.name,
      ];
    });
  }
}
