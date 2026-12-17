import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

/// One live Firestore listener per distinct query, shared by every widget
/// that watches it.
///
/// Why: the Firebase project is on the free plan (50k document reads a
/// day). Most pages create their stream inside `build()`, so every redraw,
/// keystroke in a search box, or page change used to start a brand-new
/// listener, and each new listener re-reads the whole result set. With this,
/// a repeat listen to the same query (same path and filters; query
/// equality is by value) reuses the running listener and replays its latest
/// result for free. A listener is closed [_idleTimeout] after nothing is
/// using it.
///
/// Entries are per signed-in user: on any sign-in/out the whole cache is
/// dropped, so one account can never be handed results fetched under
/// another account's permissions.
extension SharedQuerySnapshots on Query<Map<String, dynamic>> {
  Stream<QuerySnapshot<Map<String, dynamic>>> sharedSnapshots() =>
      _SharedListeners.instance.stream<QuerySnapshot<Map<String, dynamic>>>(this, snapshots);
}

extension SharedDocumentSnapshots on DocumentReference<Map<String, dynamic>> {
  Stream<DocumentSnapshot<Map<String, dynamic>>> sharedSnapshots() =>
      _SharedListeners.instance.stream<DocumentSnapshot<Map<String, dynamic>>>(this, snapshots);
}

const _idleTimeout = Duration(minutes: 10);

class _Entry<T> {
  _Entry(this.source);

  final Stream<T> Function() source;
  final StreamController<T> controller = StreamController<T>.broadcast();
  StreamSubscription<T>? subscription;
  Timer? idleTimer;
  T? latest;
  bool hasLatest = false;
  int listeners = 0;

  void close() {
    idleTimer?.cancel();
    subscription?.cancel();
    controller.close();
  }
}

class _SharedListeners {
  _SharedListeners._() {
    FirebaseAuth.instance.authStateChanges().listen((user) {
      if (user?.uid != _uid) {
        _uid = user?.uid;
        _clear();
      }
    });
    _uid = FirebaseAuth.instance.currentUser?.uid;
  }

  static final instance = _SharedListeners._();

  String? _uid;
  final Map<Object, _Entry<dynamic>> _entries = {};

  void _clear() {
    for (final entry in _entries.values) {
      entry.close();
    }
    _entries.clear();
  }

  Stream<T> stream<T>(Object key, Stream<T> Function() source) {
    return Stream<T>.multi((sink) {
      final uidAtListen = _uid;
      var entry = _entries[key] as _Entry<T>?;
      if (entry == null) {
        final created = _Entry<T>(source);
        entry = created;
        _entries[key] = created;
        created.subscription = created.source().listen(
          (value) {
            created.latest = value;
            created.hasLatest = true;
            created.controller.add(value);
          },
          onError: (Object error, StackTrace stack) {
            // a failed listener isn't kept: the next listen starts over
            created.controller.addError(error, stack);
            if (identical(_entries[key], created)) _entries.remove(key);
            created.close();
          },
        );
      }
      final active = entry;
      active.listeners++;
      active.idleTimer?.cancel();
      if (active.hasLatest) sink.add(active.latest as T);
      final forward = active.controller.stream.listen(sink.add,
          onError: sink.addError, onDone: sink.close);
      sink.onCancel = () {
        forward.cancel();
        active.listeners--;
        if (active.listeners <= 0 && identical(_entries[key], active) && _uid == uidAtListen) {
          active.idleTimer = Timer(_idleTimeout, () {
            if (active.listeners <= 0 && identical(_entries[key], active)) {
              _entries.remove(key);
              active.close();
            }
          });
        }
      };
    });
  }
}
