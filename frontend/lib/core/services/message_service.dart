import 'package:cloud_firestore/cloud_firestore.dart';

import '../../models/message.dart';
import 'shared_snapshots.dart';

/// manages client messages and owner broadcast communications
class MessageService {
  MessageService._();

  static final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  static final CollectionReference<Map<String, dynamic>> _collection =
      _firestore.collection('client_messages');

  /// listen to real-time messages sent to a specific client
  static Stream<List<MessageLog>> watchClientMessages({required String clientId}) {
    return _collection.where('targetClientId', isEqualTo: clientId.trim()).sharedSnapshots().map((snapshot) {
      final messages = snapshot.docs.map((doc) {
        final data = doc.data();
        return MessageLog.fromMap({...data, 'id': doc.id});
      }).toList();
      messages.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return messages;
    });
  }

  /// listen to owner broadcast summaries grouped and counted by broadcast id
  static Stream<List<OwnerBroadcastSummary>> watchOwnerBroadcasts() {
    return _collection.where('senderRole', isEqualTo: 'owner').sharedSnapshots().map((snapshot) {
      final grouped = <String, List<MessageLog>>{};
      for (final doc in snapshot.docs) {
        final message = MessageLog.fromMap({...doc.data(), 'id': doc.id});
        grouped.putIfAbsent(message.broadcastId, () => <MessageLog>[]).add(message);
      }

      final summaries = grouped.entries.map((entry) {
        final logs = entry.value;
        logs.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        final first = logs.first;
        final readCount = logs.where((item) => item.read).length;
        return OwnerBroadcastSummary(
          broadcastId: entry.key,
          title: first.title,
          body: first.body,
          createdAt: first.createdAt,
          recipientCount: logs.length,
          readCount: readCount,
        );
      }).toList();

      summaries.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return summaries;
    });
  }
  /// owner-side view: one thread summary per client that has any message
  /// (owner-authored or client-authored), sorted by most recent activity.
  static Stream<List<ClientThreadSummary>> watchClientThreads() {
    return _collection.sharedSnapshots().map((snapshot) {
      final grouped = <String, List<MessageLog>>{};
      for (final doc in snapshot.docs) {
        final message = MessageLog.fromMap({...doc.data(), 'id': doc.id});
        grouped.putIfAbsent(message.targetClientId, () => <MessageLog>[]).add(message);
      }

      final summaries = grouped.entries.map((entry) {
        final logs = entry.value..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        final unreadFromClient = logs.where((m) => m.senderRole == 'client' && m.isUnread).length;
        return ClientThreadSummary(
          clientId: entry.key,
          lastMessage: logs.first,
          unreadFromClientCount: unreadFromClient,
        );
      }).toList();

      summaries.sort((a, b) => b.lastMessage.createdAt.compareTo(a.lastMessage.createdAt));
      return summaries;
    });
  }

  /// single-doc reply, used for both owner and client two-way messages
  /// (unlike [sendBroadcast], which fans out to multiple clients at once).
  static Future<void> sendReply({
    required String senderRole,
    required String targetClientId,
    required String title,
    required String body,
  }) async {
    final doc = _collection.doc();
    final message = MessageLog(
      id: doc.id,
      broadcastId: targetClientId.trim(),
      senderRole: senderRole.trim(),
      targetClientId: targetClientId.trim(),
      title: title.trim(),
      body: body.trim(),
      read: false,
      createdAt: DateTime.now(),
    );
    await doc.set(message.toMap());
  }

//learned through chatgpt prompt: i have a list of firestore message documents in flutter. how can i group them by a category (broadcastId) and create a summary object with counts
  static Future<int> sendBroadcast({
    required String title,
    required String body,
    required List<String> clientIds,
  }) async {
    final normalized = clientIds.map((id) => id.trim()).where((id) => id.isNotEmpty).toSet().toList();
    if (normalized.isEmpty) {
      throw Exception('At least one valid client ID is required.');
    }

    final now = DateTime.now();
    final broadcastId = _collection.doc().id;
    final batch = _firestore.batch();

    for (final clientId in normalized) {
      final doc = _collection.doc();
      final message = MessageLog(
        id: doc.id,
        broadcastId: broadcastId,
        senderRole: 'owner',
        targetClientId: clientId,
        title: title.trim(),
        body: body.trim(),
        read: false,
        createdAt: now,
      );
      batch.set(doc, message.toMap());
    }

    await batch.commit();
    return normalized.length;
  }

  /// mark a single message as read
  static Future<void> markAsRead({required String messageId}) async {
    await _collection.doc(messageId).set(
      {
        'read': true,
        'readAt': DateTime.now(),
      },
      SetOptions(merge: true),
    );
  }

  /// mark all unread messages for a client as read
  static Future<void> markAllAsRead({required String clientId}) async {
    final snapshot = await _collection
        .where('targetClientId', isEqualTo: clientId.trim())
        .where('read', isEqualTo: false)
        .get();

    if (snapshot.docs.isEmpty) {
      return;
    }

    final now = DateTime.now();
    final batch = _firestore.batch();
    for (final doc in snapshot.docs) {
      batch.set(
        doc.reference,
        {
          'read': true,
          'readAt': now,
        },
        SetOptions(merge: true),
      );
    }
    await batch.commit();
  }
}
