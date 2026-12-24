import 'package:flutter_test/flutter_test.dart';

import 'package:anchor/features/equipment/presentation/service_format.dart';
import 'package:anchor/models/equipment_service.dart';
import 'package:anchor/models/service_due.dart';

ServiceTask _task({double? h, int? d, double? first, String type = 'service'}) =>
    ServiceTask(
      id: 't',
      equipmentId: 'e',
      unitNumber: 1,
      name: 'Oil',
      intervalHours: h,
      intervalDays: d,
      firstDueHours: first,
      type: type,
    );

void main() {
  final today = DateTime(2027, 5, 1);

  test('interval text', () {
    expect(serviceIntervalText(_task(h: 50, d: 365)), 'Every 50 h or 365 days');
    expect(serviceIntervalText(_task(h: 100)), 'Every 100 h');
    expect(serviceIntervalText(_task(d: 1)), 'Every 1 day');
    expect(serviceIntervalText(_task(first: 500)), 'Due at 500 h');
    expect(serviceIntervalText(_task()), 'No interval set');
    expect(serviceIntervalText(_task(type: 'baseline_only')), 'Baseline only');
  });

  test('next due text', () {
    expect(
        serviceNextText(
            ServiceTaskDue(
                status: 'ok',
                nextDueHours: 650,
                nextDueDate: DateTime(2027, 5, 8)),
            today: today),
        'at 650 h or May 8');
    expect(
        serviceNextText(const ServiceTaskDue(
            status: 'needs_baseline', reason: 'Never logged')),
        'Never logged');
    expect(
        serviceNextText(
            ServiceTaskDue(
                status: 'ok', nextDueDate: DateTime(2028, 1, 2), paused: true,
                reason: 'Paused for winter'),
            today: today),
        'Paused for winter');
  });

  test('last done and ago', () {
    expect(serviceLastDoneText(null), 'Never logged');
    expect(
        serviceLastDoneText(ServiceDone(date: DateTime(2027, 3, 3), hours: 600),
            today: today),
        'Last done Mar 3 at 600 h');
    expect(serviceAgoText(DateTime(2027, 4, 19), now: today), '12 days ago');
    expect(serviceAgoText(today, now: today), 'today');
  });
}
