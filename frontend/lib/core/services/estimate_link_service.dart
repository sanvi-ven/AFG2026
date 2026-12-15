import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:http/http.dart' as http;

import '../config/app_config.dart';
import 'api_client.dart';

/// an estimate's online quote link (`estimate_links/{estimateId}`), written
/// by the backend (services/quote_link_service.py). The client opens it with
/// no login, picks options, signs, and approves or asks for changes.
class EstimateLink {
  const EstimateLink({
    required this.estimateId,
    required this.url,
    required this.status,
    required this.createdAt,
    this.expiresAt,
    this.views = 0,
    this.lastViewedAt,
    this.sentAt,
    this.sentVia,
    this.approvedAt,
  });

  final String estimateId;
  final String url;

  /// active | approved | revoked | outdated, as stored. Expiry and a
  /// revised estimate are worked out from the dates/backend, see [isUsable]
  final String status;
  final DateTime createdAt;
  final DateTime? expiresAt;
  final int views;
  final DateTime? lastViewedAt;
  final DateTime? sentAt;

  /// 'text' or 'email'
  final String? sentVia;
  final DateTime? approvedAt;

  bool get isExpired =>
      expiresAt != null && DateTime.now().isAfter(expiresAt!);

  /// still works for the client, as far as the app can tell (the backend
  /// also refuses a link whose estimate changed since it was made)
  bool get isUsable => status == 'active' && !isExpired;

  /// why it doesn't work, for the card
  String get deadReason => switch (status) {
        'approved' => 'Approved',
        'revoked' => 'Turned off',
        'outdated' => 'Turned off because the estimate changed',
        _ => isExpired ? 'Expired' : '',
      };

  static DateTime? _date(dynamic value) {
    if (value is Timestamp) return value.toDate();
    if (value is String) return DateTime.tryParse(value);
    return null;
  }

  factory EstimateLink.fromMap(String id, Map<String, dynamic> map) {
    return EstimateLink(
      estimateId: id,
      url: (map['url'] as String? ?? '').trim(),
      status: (map['status'] as String? ?? 'active').trim(),
      createdAt: _date(map['createdAt']) ?? DateTime.now(),
      expiresAt: _date(map['expiresAt']),
      views: (map['views'] as num?)?.toInt() ?? 0,
      lastViewedAt: _date(map['lastViewedAt']),
      sentAt: _date(map['sentAt']),
      sentVia: (map['sentVia'] as String?)?.trim(),
      approvedAt: _date(map['approvedAt']),
    );
  }
}

/// one way to send the link, as the backend sees it
class QuoteChannel {
  const QuoteChannel(
      {required this.available, required this.reason, required this.to});
  final bool available;
  final String reason;
  final String to;

  factory QuoteChannel.fromMap(Map<String, dynamic>? map) => QuoteChannel(
        available: map?['available'] == true,
        reason: (map?['reason'] as String? ?? '').trim(),
        to: (map?['to'] as String? ?? '').trim(),
      );
}

/// what the Send dialog needs: how the link can go out, the default (the
/// channel the conversation is already on), and the suggested wording
class QuoteSendOptions {
  const QuoteSendOptions({
    required this.text,
    required this.email,
    required this.defaultChannel,
    required this.why,
    required this.clientName,
    required this.message,
    required this.subject,
  });

  final QuoteChannel text;
  final QuoteChannel email;
  final String? defaultChannel;
  final String why;
  final String clientName;

  /// contains "{link}", replaced by the backend
  final String message;
  final String subject;

  factory QuoteSendOptions.fromMap(Map<String, dynamic> map) {
    final channels = (map['channels'] as Map?)?.cast<String, dynamic>() ?? {};
    return QuoteSendOptions(
      text: QuoteChannel.fromMap(
          (channels['text'] as Map?)?.cast<String, dynamic>()),
      email: QuoteChannel.fromMap(
          (channels['email'] as Map?)?.cast<String, dynamic>()),
      defaultChannel: channels['default'] as String?,
      why: (channels['why'] as String? ?? '').trim(),
      clientName: (map['clientName'] as String? ?? '').trim(),
      message: (map['message'] as String? ?? '').trim(),
      subject: (map['subject'] as String? ?? '').trim(),
    );
  }
}

class EstimateLinkService {
  EstimateLinkService._();

  static final _collection =
      FirebaseFirestore.instance.collection('estimate_links');

  /// the owner can read any link (estimate_links is owner-only in
  /// firestore.rules, and the rule doesn't read resource, so a missing doc
  /// is just null here)
  static Stream<EstimateLink?> watch(String estimateId) {
    return _collection.doc(estimateId).snapshots().map((snap) {
      final data = snap.data();
      return snap.exists && data != null
          ? EstimateLink.fromMap(snap.id, data)
          : null;
    });
  }

  /// the estimate was edited, revised or pulled back: the link the client
  /// has now shows something that no longer exists, so turn it off right
  /// away (the backend also refuses it). Best effort, never throws.
  static Future<void> markOutdated(String estimateId) async {
    try {
      final ref = _collection.doc(estimateId);
      final snap = await ref.get();
      if (!snap.exists || snap.data()?['status'] != 'active') return;
      await ref.update({'status': 'outdated', 'outdatedAt': DateTime.now()});
    } catch (_) {}
  }

  static Future<ApiClient> _client() async {
    final token = await FirebaseAuth.instance.currentUser?.getIdToken();
    return ApiClient(baseUrl: AppConfig.apiBaseUrl, authToken: token);
  }

  static Future<QuoteSendOptions> sendOptions(String estimateId) async {
    final client = await _client();
    return QuoteSendOptions.fromMap(
        await client.getJson('/api/v1/estimate-links/$estimateId'));
  }

  /// a new link (the old one stops working); returns its URL
  static Future<String> createLink(String estimateId) async {
    final client = await _client();
    final result =
        await client.postJson('/api/v1/estimate-links/$estimateId', {});
    return (result['url'] as String? ?? '').trim();
  }

  static Future<void> send({
    required String estimateId,
    required String channel,
    required String message,
    String subject = '',
    bool newLink = false,
  }) async {
    final client = await _client();
    await client.postJson('/api/v1/estimate-links/$estimateId/send', {
      'channel': channel,
      'message': message,
      'subject': subject,
      'new_link': newLink,
    });
  }

  static Future<void> revoke(String estimateId) async {
    final client = await _client();
    await client.postJson('/api/v1/estimate-links/$estimateId/revoke', {});
  }

  /// the signed copy of an estimate approved online
  static Future<Uint8List> signedPdf(String estimateId) async {
    final token = await FirebaseAuth.instance.currentUser?.getIdToken();
    final response = await http.get(
      Uri.parse(
          '${AppConfig.apiBaseUrl}/api/v1/estimate-links/$estimateId/signed-pdf'),
      headers: {if (token != null) 'Authorization': 'Bearer $token'},
    );
    if (response.statusCode != 200) {
      throw Exception('Could not load the signed copy (${response.statusCode}).');
    }
    return response.bodyBytes;
  }
}
