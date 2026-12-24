import 'dart:convert';
import 'dart:io';

import 'package:anchor/models/equipment_service.dart';
import 'package:anchor/models/service_due.dart';
import 'package:flutter_test/flutter_test.dart';

/// runs the shared table in backend/tests/service_due_cases.json, which the
/// Python mirror (backend/tests/test_service_due.py) runs too
void main() {
  final table = jsonDecode(
          File('../backend/tests/service_due_cases.json').readAsStringSync())
      as Map<String, dynamic>;
  final seasonPair = (table['season'] as List).cast<String>();
  final season = ServiceSeason.parse(seasonPair[0], seasonPair[1]);

  DateTime? day(Object? s) => s == null ? null : DateTime.parse(s as String);
  double? num0(Object? v) => (v as num?)?.toDouble();

  group('evaluateServiceTask', () {
    for (final c in (table['tasks'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'], () {
        final t = c['task'] as Map<String, dynamic>;
        final task = ServiceTask(
          id: 't',
          equipmentId: 'e',
          unitNumber: 1,
          name: 'task',
          type: t['type'] as String? ?? ServiceTaskType.service,
          intervalHours: num0(t['intervalHours']),
          intervalDays: (t['intervalDays'] as num?)?.toInt(),
          firstDueHours: num0(t['firstDueHours']),
          pauseOffSeason: t['pauseOffSeason'] as bool? ?? false,
        );
        final last = c['lastDone'] as Map<String, dynamic>?;
        final due = evaluateServiceTask(
          task: task,
          lastDone: last == null
              ? null
              : ServiceDone(date: day(last['date'])!, hours: num0(last['hours'])),
          currentHours: num0(c['currentHours']),
          today: day(c['today'])!,
          season: season,
        );
        final e = c['expect'] as Map<String, dynamic>;
        expect(due.status, e['status']);
        expect(due.nextDueHours, num0(e['nextDueHours']));
        expect(due.nextDueDate, day(e['nextDueDate']));
        expect(due.paused, e['paused']);
      });
    }
  });

  group('lastServiceDone', () {
    for (final c in (table['lastDone'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'], () {
        final records = [
          for (final r in (c['records'] as List).cast<Map<String, dynamic>>())
            (
              date: day(r['date'])!,
              hours: num0(r['hours']),
              results: (r['results'] as Map).cast<String, String>(),
            ),
        ];
        final got = lastServiceDone(c['taskId'] as String, records);
        final e = c['expect'] as Map<String, dynamic>?;
        if (e == null) {
          expect(got, isNull);
        } else {
          expect(got!.date, day(e['date']));
          expect(got.hours, num0(e['hours']));
        }
      });
    }
  });

  group('validateMeterReading', () {
    for (final c in (table['readings'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'], () {
        final error = validateMeterReading(
          previousHours: num0(c['previous']),
          newHours: num0(c['new'])!,
          isOwner: c['isOwner'] as bool,
          correction: c['correction'] as bool,
        );
        expect(error == null, c['ok']);
      });
    }
  });

  group('hours stale', () {
    for (final c in (table['stale'] as List).cast<Map<String, dynamic>>()) {
      test(c['name'], () {
        final due = evaluateServiceUnit(
          tasks: const [],
          lastDoneByTask: const {},
          hasHourMeter: c['hasMeter'] as bool,
          currentHours: 100,
          hoursUpdatedAt: day(c['updatedAt']),
          today: day(c['today'])!,
          season: season,
        );
        expect(due.hoursStale, c['expect']);
      });
    }
  });

  group('evaluateServiceUnit', () {
    ServiceTask task(String id, int order,
            {double? hours, int? days, String type = ServiceTaskType.service}) =>
        ServiceTask(
            id: id,
            equipmentId: 'e',
            unitNumber: 1,
            name: id,
            sortOrder: order,
            type: type,
            intervalHours: hours,
            intervalDays: days);

    test('worst status first, legacy next date is today when overdue by hours',
        () {
      final due = evaluateServiceUnit(
        tasks: [
          task('oil', 10, hours: 50),
          task('battery', 20, days: 365),
          task('baseline', 30, type: ServiceTaskType.baselineOnly),
          task('never', 40, hours: 100),
        ],
        lastDoneByTask: {
          'oil': ServiceDone(date: DateTime(2027, 4, 1), hours: 600),
          'battery': ServiceDone(date: DateTime(2027, 4, 1)),
        },
        hasHourMeter: true,
        currentHours: 660,
        hoursUpdatedAt: DateTime(2027, 5, 1),
        today: DateTime(2027, 5, 1),
        season: season,
      );
      expect(due.status, ServiceDueStatus.overdue);
      expect(due.tasks.map((t) => t.$1.id).toList(),
          ['oil', 'never', 'battery', 'baseline']);
      expect(due.nextTask!.$1.id, 'oil');
      expect(due.nextServiceDueDate, DateTime(2027, 5, 1));
    });

    test('inactive tasks are left out; next date is the earliest by days', () {
      final due = evaluateServiceUnit(
        tasks: [
          task('battery', 10, days: 365),
          task('belt', 20, days: 30),
          ServiceTask(
              id: 'off',
              equipmentId: 'e',
              unitNumber: 1,
              name: 'off',
              active: false,
              intervalDays: 1),
        ],
        lastDoneByTask: {
          'battery': ServiceDone(date: DateTime(2027, 4, 1)),
          'belt': ServiceDone(date: DateTime(2027, 4, 1)),
          'off': ServiceDone(date: DateTime(2020, 1, 1)),
        },
        hasHourMeter: false,
        currentHours: null,
        hoursUpdatedAt: null,
        today: DateTime(2027, 4, 2),
        season: season,
      );
      expect(due.status, ServiceDueStatus.ok);
      expect(due.tasks.length, 2);
      expect(due.nextServiceDueDate, DateTime(2027, 5, 1));
    });
  });

  test('season parse and contains', () {
    expect(season.contains(DateTime(2027, 3, 15)), isTrue);
    expect(season.contains(DateTime(2027, 12, 15)), isTrue);
    expect(season.contains(DateTime(2027, 12, 16)), isFalse);
    expect(season.contains(DateTime(2027, 3, 14)), isFalse);
    expect(ServiceSeason.parse('bad', null).startText, '03-15');
  });
}
