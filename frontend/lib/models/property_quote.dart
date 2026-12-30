import 'client_property.dart';
import 'estimate.dart';
import 'fall_cleanup.dart';
import 'invoice.dart';
import 'mowing.dart';

/// what one estimate of a group is for (EstimateService.createGroup)
class PropertyQuote {
  const PropertyQuote({
    required this.property,
    required this.services,
    this.fallCleanup,
    this.mowing,
    this.discount,
  });

  final PropertyRef? property;

  /// additional or one-time work at this property
  final List<InvoiceServiceItem> services;
  final FallCleanupDetails? fallCleanup;
  final MowingDetails? mowing;
  final EstimateDiscount? discount;
}
