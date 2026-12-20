import 'package:flutter/material.dart';

import 'fall_cleanup.dart';

/// One estimate template, for the template picker. The backend mirrors this
/// list in backend/app/services/estimate_templates.py (TEMPLATES), which is
/// what the assistant drafts against.
///
/// To add a template (mulch, mowing, ...): add an [EstimateType] key and an
/// entry here, its form section (like FallCleanupEditor) and PDF section,
/// and its backend registry entry. Numbering, drafts, sending, discounts and
/// invoicing are shared by every template.
class EstimateTemplate {
  const EstimateTemplate({
    required this.key,
    required this.label,
    required this.icon,
    this.allowsDeposit = true,
  });

  final String key;
  final String label;
  final IconData icon;

  /// whether the form offers "Require a deposit"
  final bool allowsDeposit;

  static const all = <EstimateTemplate>[
    EstimateTemplate(
      key: EstimateType.standard,
      label: 'Standard',
      icon: Icons.request_quote_outlined,
    ),
    EstimateTemplate(
      key: EstimateType.fallCleanup,
      label: 'Fall Cleanup',
      icon: Icons.eco_outlined,
      allowsDeposit: false,
    ),
    EstimateTemplate(
      key: EstimateType.springCleanup,
      label: 'Spring Cleanup',
      icon: Icons.local_florist_outlined,
      allowsDeposit: false,
    ),
    EstimateTemplate(
      key: EstimateType.mowing,
      label: 'Mowing',
      icon: Icons.grass_outlined,
      allowsDeposit: false,
    ),
  ];

  static EstimateTemplate of(String key) =>
      all.firstWhere((t) => t.key == key, orElse: () => all.first);
}
