import 'package:flutter/material.dart';

import '../../../core/router/app_router.dart';
import '../../../models/equipment.dart';
import '../../../models/service_due.dart';
import '../../../shared/widgets/app_scaffold.dart';
import 'service_common.dart';
import 'service_format.dart';

/// every tracked unit and what's due on it, most urgent first. Tap one to
/// open its Service tab.
class ServiceOverviewPage extends StatelessWidget {
  const ServiceOverviewPage({required this.role, this.authToken, super.key});

  final String role;
  final String? authToken;

  bool get _isOwner => role == 'owner';

  void _openUnit(BuildContext context, EquipmentItem item, EquipmentUnit unit) {
    Navigator.pushNamed(
      context,
      AppRouter.equipmentDetail,
      arguments: {
        'role': role,
        'authToken': authToken,
        'equipmentId': item.id,
        'initialTab': 'service',
        'initialUnit': unit.unitNumber,
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return AppScaffold(
      title: 'Equipment service',
      role: role,
      authToken: authToken,
      selectedRoute: AppRouter.equipmentCatalog,
      body: ServiceDataBuilder(
        builder: (context, data) {
          final rows = <_Row>[];
          for (final item in data.items) {
            if (!item.isEquipment || item.isArchived) continue;
            for (final unit in item.units) {
              if (!data.isTracked(item, unit)) continue;
              rows.add(_Row(item, unit, data.evaluate(item, unit),
                  data.sessionFor(item.id, unit.unitNumber) != null));
            }
          }
          rows.sort((a, b) {
            final byRank = ServiceDueStatus.rank(a.due.status)
                .compareTo(ServiceDueStatus.rank(b.due.status));
            if (byRank != 0) return byRank;
            final byName =
                a.item.name.toLowerCase().compareTo(b.item.name.toLowerCase());
            return byName != 0 ? byName : a.unit.unitNumber.compareTo(b.unit.unitNumber);
          });

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_isOwner)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                          minimumSize: const Size(0, 52)),
                      onPressed: () => Navigator.pushNamed(
                        context,
                        AppRouter.servicePartsList,
                        arguments: {'role': role, 'authToken': authToken},
                      ),
                      icon: const Icon(Icons.shopping_cart_outlined),
                      label: const Text('Parts list'),
                    ),
                  ),
                ),
              if (rows.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 48),
                  child: Center(
                    child: Text(
                      'No equipment is set up for service tracking yet.\n'
                      'Open an equipment item and set an hour meter or a service plan.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              else
                for (final row in rows)
                  _UnitRow(
                    row: row,
                    showUnit: row.item.units.length > 1,
                    meterText: row.unit.hasHourMeter
                        ? _hoursLabel(data, row.item, row.unit)
                        : null,
                    onTap: () => _openUnit(context, row.item, row.unit),
                  ),
            ],
          );
        },
      ),
    );
  }
}

String _hoursLabel(ServiceData data, EquipmentItem item, EquipmentUnit unit) {
  final meter = data.meterFor(item.id, unit.unitNumber);
  return meter == null ? 'No hours yet' : formatServiceHours(meter.hours);
}

class _Row {
  _Row(this.item, this.unit, this.due, this.inProgress);

  final EquipmentItem item;
  final EquipmentUnit unit;
  final ServiceUnitDue due;
  final bool inProgress;
}

class _UnitRow extends StatelessWidget {
  const _UnitRow({
    required this.row,
    required this.showUnit,
    required this.meterText,
    required this.onTap,
  });

  final _Row row;
  final bool showUnit;
  final String? meterText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final next = row.due.nextTask;
    final name = showUnit
        ? '${row.item.name} #${row.unit.unitNumber}'
        : row.item.name;
    final color = serviceStatusColor(row.due.status);
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: color.withValues(alpha: 0.4)),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 72),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(name,
                          style: Theme.of(context)
                              .textTheme
                              .titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700)),
                    ),
                    ServiceStatusBadge(row.due.status),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (meterText != null)
                      Text(meterText!,
                          style: const TextStyle(fontWeight: FontWeight.w600)),
                    if (row.due.hoursStale)
                      ServicePill(
                          label: 'Hours stale',
                          color: Colors.orange.shade800,
                          icon: Icons.update),
                    if (row.inProgress)
                      ServicePill(
                          label: 'In progress',
                          color: Colors.blue.shade700,
                          icon: Icons.play_circle_outline),
                  ],
                ),
                if (next != null) ...[
                  const SizedBox(height: 6),
                  Text('Next: ${next.$1.name} ${serviceNextText(next.$2)}',
                      style: Theme.of(context).textTheme.bodyMedium),
                ] else ...[
                  const SizedBox(height: 6),
                  Text('Nothing scheduled',
                      style: Theme.of(context)
                          .textTheme
                          .bodyMedium
                          ?.copyWith(color: Colors.grey.shade600)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
