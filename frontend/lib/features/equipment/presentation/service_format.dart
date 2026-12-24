import 'package:intl/intl.dart';

import '../../../models/equipment_service.dart';
import '../../../models/service_due.dart';

/// plain-text helpers for the equipment service screens. Pure (no widgets) so
/// they're unit tested in `test/service_format_test.dart`.

String _num(double v) =>
    v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(1);

/// "Every 50 h or 365 days", "Every 100 h", "Due at 500 h, then no interval"
String serviceIntervalText(ServiceTask task) {
  if (task.isBaselineOnly) return 'Baseline only';
  final parts = <String>[
    if (task.intervalHours != null) '${_num(task.intervalHours!)} h',
    if (task.intervalDays != null)
      task.intervalDays == 1 ? '1 day' : '${task.intervalDays} days',
  ];
  if (parts.isNotEmpty) return 'Every ${parts.join(' or ')}';
  if (task.firstDueHours != null) {
    return 'Due at ${_num(task.firstDueHours!)} h';
  }
  return 'No interval set';
}

/// "May 8", or "May 8, 2027" when it isn't this year
String serviceDateText(DateTime date, {DateTime? today}) {
  final now = today ?? DateTime.now();
  return date.year == now.year
      ? DateFormat('MMM d').format(date)
      : DateFormat('MMM d, yyyy').format(date);
}

/// when a task is next due: "at 650 h", "May 8", "at 650 h or May 8". Falls
/// back to the due logic's reason ("Never logged", "Paused for winter").
String serviceNextText(ServiceTaskDue due, {DateTime? today}) {
  if (due.paused && due.nextDueHours == null) return due.reason;
  final parts = <String>[
    if (due.nextDueHours != null) 'at ${formatServiceHours(due.nextDueHours!)}',
    if (due.nextDueDate != null && !due.paused)
      serviceDateText(due.nextDueDate!, today: today),
  ];
  if (parts.isEmpty) return due.reason;
  final text = parts.join(' or ');
  return due.reason.isNotEmpty && due.paused ? '$text (${due.reason})' : text;
}

/// "Last done Jun 3 at 600 h", or "Never logged"
String serviceLastDoneText(ServiceDone? done, {DateTime? today}) {
  if (done == null) return 'Never logged';
  final hours = done.hours == null ? '' : ' at ${formatServiceHours(done.hours!)}';
  return 'Last done ${serviceDateText(done.date, today: today)}$hours';
}

/// "today", "1 day ago", "12 days ago"
String serviceAgoText(DateTime then, {DateTime? now}) {
  final today = dateOnly(now ?? DateTime.now());
  final days = today.difference(dateOnly(then)).inDays;
  if (days <= 0) return 'today';
  return days == 1 ? '1 day ago' : '$days days ago';
}
