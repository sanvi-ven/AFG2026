import '../../../models/client_property.dart';
import 'fall_cleanup_widgets.dart';
import 'mowing_widgets.dart';

/// The create form's state for a cleanup or mowing estimate when the client
/// has several properties: which are ticked, and one price form each, since
/// every property gets its own estimate (they're sent as one link).
class PropertyForms {
  final Set<String> _ticked = {};
  final Map<String, FallCleanupFormController> _cleanup = {};
  final Map<String, MowingFormController> _mowing = {};

  /// the last form shown, whose prices a newly ticked property starts from
  FallCleanupFormController? _lastCleanup;
  MowingFormController? _lastMowing;

  /// the ticked properties, in the client's order; the first one when
  /// nothing is ticked, so there's always at least one
  List<ClientProperty> chosen(List<ClientProperty> options) {
    final ticked = [for (final o in options) if (_ticked.contains(o.id)) o];
    return ticked.isEmpty ? options.take(1).toList() : ticked;
  }

  void toggle(List<ClientProperty> options, String id, bool on) {
    final now = {for (final o in chosen(options)) o.id};
    on ? now.add(id) : now.remove(id);
    if (now.isEmpty) return;
    _ticked
      ..clear()
      ..addAll(now);
  }

  FallCleanupFormController cleanup(
      String propertyId, FallCleanupFormController seed) {
    final last = _lastCleanup?.season == seed.season ? _lastCleanup! : seed;
    return _lastCleanup = _cleanup.putIfAbsent('${seed.season.type}|$propertyId',
        () => FallCleanupFormController(last.liveDetails()));
  }

  MowingFormController mowing(String propertyId, MowingFormController seed) =>
      _lastMowing = _mowing.putIfAbsent(propertyId,
          () => MowingFormController((_lastMowing ?? seed).liveDetails()));

  /// nothing ticked, no prices (another client, or after sending)
  void reset() {
    for (final form in _cleanup.values) {
      form.dispose();
    }
    for (final form in _mowing.values) {
      form.dispose();
    }
    _cleanup.clear();
    _mowing.clear();
    _ticked.clear();
    _lastCleanup = null;
    _lastMowing = null;
  }
}
