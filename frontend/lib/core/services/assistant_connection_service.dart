import 'package:cloud_firestore/cloud_firestore.dart';

import '../config/app_config.dart';
import 'api_client.dart';
import 'shared_snapshots.dart';

/// a connected assistant (one owner approval), from `mcp_oauth_grants`
class AssistantConnection {
  const AssistantConnection({
    required this.id,
    required this.clientName,
    required this.redirectHost,
    required this.createdAt,
    required this.lastActiveAt,
    required this.revokedAt,
  });

  final String id;
  final String clientName;
  final String redirectHost;
  final DateTime? createdAt;
  final DateTime? lastActiveAt;
  final DateTime? revokedAt;

  bool get isActive => revokedAt == null;

  static DateTime? _date(Object? value) => value is Timestamp ? value.toDate() : null;

  factory AssistantConnection.fromMap(String id, Map<String, dynamic> map) => AssistantConnection(
        id: id,
        clientName: (map['clientName'] as String?)?.trim().isNotEmpty == true
            ? map['clientName'] as String
            : 'Assistant',
        redirectHost: map['redirectHost'] as String? ?? '',
        createdAt: _date(map['createdAt']),
        lastActiveAt: _date(map['lastActiveAt']),
        revokedAt: _date(map['revokedAt']),
      );
}

/// details of a pending "connect Claude to Anchor" request
class AssistantConnectRequest {
  const AssistantConnectRequest({required this.clientName, required this.redirectHost});

  final String clientName;
  final String redirectHost;
}

/// The owner's side of the assistant connector's OAuth flow
/// (backend routes/assistant_oauth.py + app/assistant/oauth_provider.py).
class AssistantConnectionService {
  AssistantConnectionService._();

  static const _base = '/api/v1/assistant-oauth';

  static Future<AssistantConnectRequest> describe(String requestId) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl);
    final response = await client.getJson('$_base/requests/${Uri.encodeComponent(requestId)}');
    return AssistantConnectRequest(
      clientName: response['client_name'] as String? ?? 'An assistant',
      redirectHost: response['redirect_host'] as String? ?? '',
    );
  }

  /// owner approves; returns the URL to send the browser back to Claude with
  static Future<String> approve(String requestId, String ownerIdToken) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl, authToken: ownerIdToken);
    final response = await client.postJson('$_base/requests/${Uri.encodeComponent(requestId)}/approve', {});
    return response['redirect_url'] as String;
  }

  static Future<String> deny(String requestId) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl);
    final response = await client.postJson('$_base/requests/${Uri.encodeComponent(requestId)}/deny', {});
    return response['redirect_url'] as String;
  }

  static Future<void> revoke(String grantId, String ownerIdToken) async {
    final client = ApiClient(baseUrl: AppConfig.apiBaseUrl, authToken: ownerIdToken);
    await client.postJson('$_base/grants/${Uri.encodeComponent(grantId)}/revoke', {});
  }

  /// owner only (firestore.rules), newest first
  static Stream<List<AssistantConnection>> watchConnections() {
    return FirebaseFirestore.instance
        .collection('mcp_oauth_grants')
        .orderBy('createdAt', descending: true)
        .sharedSnapshots()
        .map((snapshot) => snapshot.docs
            .map((doc) => AssistantConnection.fromMap(doc.id, doc.data()))
            .toList());
  }
}
