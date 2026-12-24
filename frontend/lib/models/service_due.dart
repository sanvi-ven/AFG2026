import 'equipment_service.dart';

/// What's due on a piece of equipment: one pure, tested function that every
/// screen and the owner's reminder check use. Nothing here is stored; it's
/// worked out from the plan ([ServiceTask]), the unit's service records
/// (reduced to [ServiceDone] entries) and the hour meter.
///
/// The backend's MCP tools use a Python mirror,
/// `backend/app/services/equipment_service_due.py`. Both are tested against
/// the same table, `backend/tests/service_due_cases.json`: change all three
/// together.
///
/// Dates are calendar days (no time of day). Callers pass the business's
/// today (America/New_York; the app runs on the owner's and crew's phones).

/// statuses, most urgent first
class ServiceDueStatus {
  static const overdue = 'overdue';
  static const dueSoon = 'due_soon';
  static const needsBaseline = 'needs_baseline';
  static const ok = 'ok';

  /// baseline-only tasks, and tasks with no interval once they've been done
  static const notScheduled = 'not_scheduled';

  static const order = [overdue, dueSoon, needsBaseline, ok, notScheduled];

  static int rank(String status) {
    final i = order.indexOf(status);
    return i < 0 ? order.length : i;
  }

  static String label(String status) => switch (status) {
        overdue => 'Overdue',
        dueSoon => 'Due soon',
        needsBaseline => 'Needs baseline',
        notScheduled => 'Not scheduled',
        _ => 'OK',
      };
}

/// how close counts as "due soon"
const double serviceDueSoonHours = 10;
const int serviceDueSoonDays = 14;

/// hours older than this during the season show "update hours"
const int serviceHoursStaleDays = 30;

/// one time a task was done (or inspected OK), taken from a service record
class ServiceDone {
  const ServiceDone({required this.date, this.hours});

  final DateTime date;
  final double? hours;
}

/// what [evaluateServiceTask] works out for one task
class ServiceTaskDue {
  const ServiceTaskDue({
    required this.status,
    this.nextDueHours,
    this.nextDueDate,
    this.lastDone,
    this.paused = false,
    this.reason = '',
  });

  final String status;
  final double? nextDueHours;
  final DateTime? nextDueDate;
  final ServiceDone? lastDone;

  /// the day interval is paused for the off-season
  final bool paused;

  /// a short explanation for the UI ("No interval set", "Due at 500 h", ...)
  final String reason;

  bool get isDue =>
      status == ServiceDueStatus.overdue || status == ServiceDueStatus.dueSoon;
}

DateTime dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

DateTime _addDays(DateTime d, int days) => DateTime(d.year, d.month, d.day + days);

int _daysBetween(DateTime from, DateTime to) =>
    DateTime.utc(to.year, to.month, to.day)
        .difference(DateTime.utc(from.year, from.month, from.day))
        .inDays;

/// the newest time [taskId] was marked done or inspected OK across a unit's
/// records (each record is `(date, hours, {taskId: result})`). A
/// `needs_attention` result doesn't count: the task stays due.
ServiceDone? lastServiceDone(
  String taskId,
  Iterable<({DateTime date, double? hours, Map<String, String> results})>
      records,
) {
  ServiceDone? best;
  for (final r in records) {
    final result = r.results[taskId];
    if (result == null || !ServiceResult.resets.contains(result)) continue;
    final day = dateOnly(r.date);
    if (best == null ||
        day.isAfter(best.date) ||
        (day == best.date && (r.hours ?? -1) > (best.hours ?? -1))) {
      best = ServiceDone(date: day, hours: r.hours);
    }
  }
  return best;
}

/// work out one task's status.
///
/// - Next due hours = hours at last service + the hour interval; next due date
///   = date of last service + the day interval; whichever comes first wins.
/// - Never done: `needs_baseline`, unless the task has first-due hours, which
///   then act as its next due hours.
/// - Overdue once either is reached; due soon within 10 hours or 14 days.
/// - `pauseOffSeason`: outside the season only the day interval is ignored;
///   hours still count.
ServiceTaskDue evaluateServiceTask({
  required ServiceTask task,
  required ServiceDone? lastDone,
  required double? currentHours,
  required DateTime today,
  required ServiceSeason season,
}) {
  final day = dateOnly(today);
  if (task.isBaselineOnly) {
    return ServiceTaskDue(
        status: ServiceDueStatus.notScheduled,
        lastDone: lastDone,
        reason: 'Baseline only');
  }

  double? nextHours;
  DateTime? nextDate;
  if (lastDone == null) {
    if (task.firstDueHours == null) {
      return const ServiceTaskDue(
          status: ServiceDueStatus.needsBaseline, reason: 'Never logged');
    }
    nextHours = task.firstDueHours;
  } else {
    if (task.intervalHours != null && lastDone.hours != null) {
      nextHours = lastDone.hours! + task.intervalHours!;
    }
    if (task.intervalDays != null) {
      nextDate = _addDays(lastDone.date, task.intervalDays!);
    }
    if (task.intervalHours == null && task.intervalDays == null) {
      return ServiceTaskDue(
          status: ServiceDueStatus.notScheduled,
          lastDone: lastDone,
          reason: 'No interval set');
    }
  }

  // an hours-only task last done with no hour reading has nothing to count
  // from: treat it like a fresh baseline so it doesn't sit "OK" forever
  if (nextHours == null && nextDate == null) {
    return ServiceTaskDue(
        status: ServiceDueStatus.needsBaseline,
        lastDone: lastDone,
        reason: 'Last done without hours');
  }

  final paused =
      task.pauseOffSeason && nextDate != null && !season.contains(day);
  final dateCounts = nextDate != null && !paused;
  final hoursCount = nextHours != null && currentHours != null;

  var status = ServiceDueStatus.ok;
  if ((hoursCount && currentHours >= nextHours) ||
      (dateCounts && !day.isBefore(nextDate))) {
    status = ServiceDueStatus.overdue;
  } else if ((hoursCount && nextHours - currentHours <= serviceDueSoonHours) ||
      (dateCounts && _daysBetween(day, nextDate) <= serviceDueSoonDays)) {
    status = ServiceDueStatus.dueSoon;
  }

  final reason = paused
      ? 'Paused for winter'
      : (nextHours != null && currentHours == null)
          ? 'Enter hours to check'
          : '';
  return ServiceTaskDue(
    status: status,
    nextDueHours: nextHours,
    nextDueDate: nextDate,
    lastDone: lastDone,
    paused: paused,
    reason: reason,
  );
}

/// what [evaluateServiceUnit] works out for one unit
class ServiceUnitDue {
  const ServiceUnitDue({
    required this.status,
    required this.tasks,
    this.nextTask,
    this.hoursStale = false,
    this.nextServiceDueDate,
    this.lastServiceDate,
  });

  /// the most urgent status across active tasks (`not_scheduled` if none)
  final String status;

  /// active tasks with their due info, most urgent first, then plan order
  final List<(ServiceTask, ServiceTaskDue)> tasks;

  /// the task to show as "next up"
  final (ServiceTask, ServiceTaskDue)? nextTask;

  /// in season and the hours are over 30 days old (or never entered)
  final bool hoursStale;

  /// mirrors the unit's legacy `nextServiceDueDate`: the earliest date a task
  /// is due by days, or today when something is overdue by hours
  final DateTime? nextServiceDueDate;

  /// mirrors the unit's legacy `lastServiceDate`: the newest record date
  final DateTime? lastServiceDate;

  int countOf(String status) => tasks.where((t) => t.$2.status == status).length;
}

/// work out a whole unit: every active task, the unit's worst status, whether
/// the hours look stale, and the legacy date fields kept in sync.
ServiceUnitDue evaluateServiceUnit({
  required List<ServiceTask> tasks,
  required Map<String, ServiceDone?> lastDoneByTask,
  required bool hasHourMeter,
  required double? currentHours,
  required DateTime? hoursUpdatedAt,
  required DateTime today,
  required ServiceSeason season,
  DateTime? lastRecordDate,
}) {
  final day = dateOnly(today);
  final rows = <(ServiceTask, ServiceTaskDue)>[
    for (final t in tasks.where((t) => t.active))
      (
        t,
        evaluateServiceTask(
          task: t,
          lastDone: lastDoneByTask[t.id],
          currentHours: currentHours,
          today: day,
          season: season,
        )
      ),
  ];
  rows.sort((a, b) {
    final byStatus = ServiceDueStatus.rank(a.$2.status)
        .compareTo(ServiceDueStatus.rank(b.$2.status));
    if (byStatus != 0) return byStatus;
    return a.$1.sortOrder.compareTo(b.$1.sortOrder);
  });

  final status = rows.isEmpty ? ServiceDueStatus.notScheduled : rows.first.$2.status;

  DateTime? nextDate;
  for (final (_, due) in rows) {
    if (due.status == ServiceDueStatus.overdue &&
        due.nextDueHours != null &&
        currentHours != null &&
        currentHours >= due.nextDueHours!) {
      nextDate = day;
      break;
    }
    final d = due.paused ? null : due.nextDueDate;
    if (d != null && (nextDate == null || d.isBefore(nextDate))) nextDate = d;
  }

  final stale = hasHourMeter &&
      season.contains(day) &&
      (hoursUpdatedAt == null ||
          _daysBetween(dateOnly(hoursUpdatedAt), day) > serviceHoursStaleDays);

  final next = rows.where((r) =>
      r.$2.status != ServiceDueStatus.notScheduled);
  return ServiceUnitDue(
    status: status,
    tasks: rows,
    nextTask: next.isEmpty ? null : next.first,
    hoursStale: stale,
    nextServiceDueDate: nextDate,
    lastServiceDate: lastRecordDate == null ? null : dateOnly(lastRecordDate),
  );
}

/// check a new meter reading. Returns an error message, or null if it's fine.
/// A reading lower than the last one is refused for crew, and needs the owner
/// to confirm it's a correction.
String? validateMeterReading({
  required double? previousHours,
  required double newHours,
  required bool isOwner,
  required bool correction,
}) {
  if (newHours.isNaN || newHours < 0) return 'Enter the hours on the meter.';
  if (newHours > 100000) return "That's more hours than a meter shows.";
  if (previousHours != null && newHours < previousHours) {
    if (!isOwner) {
      return "Hours can't go below the last reading "
          '(${formatServiceHours(previousHours)}). Ask the owner to correct it.';
    }
    if (!correction) {
      return 'That is lower than the last reading '
          '(${formatServiceHours(previousHours)}). Confirm it is a correction.';
    }
  }
  return null;
}

/// "630 h", "630.5 h"
String formatServiceHours(double hours) {
  final text = hours == hours.roundToDouble()
      ? hours.toStringAsFixed(0)
      : hours.toStringAsFixed(1);
  return '$text h';
}
