import 'package:cloud_firestore/cloud_firestore.dart';

import 'client_property.dart';

/// represents an invoice with services items and payment status
class Invoice {
  const Invoice({
    required this.id,
    required this.invoiceNumber,
    required this.clientId,
    required this.services,
    required this.total,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.sourceEstimateId,
    this.isArchived = false,
    this.notes = '',
    this.terms = '',
    this.lastReminderSentAt,
    this.origin,
    this.cashDiscountPercent,
    this.paymentMethod,
    this.amountPaid,
    this.onlinePayment,
    this.autopayStatus,
    this.autopayChargeOn,
    this.autopayLabel,
    this.property,
  });

  final String id;
  final String invoiceNumber;

  /// an invoice reuses its source estimate's number with the EST prefix
  /// swapped for INV (EST-0042 -> INV-0042). Applied both when an invoice is
  /// created and when one is read, so invoices saved before this (still
  /// stored as EST-....) display as INV-.... too, with no data migration.
  static String numberFromEstimate(String estimateNumber) => estimateNumber
      .trim()
      .replaceFirst(RegExp(r'^EST', caseSensitive: false), 'INV');
  final String clientId;
  final List<InvoiceServiceItem> services;
  final double total;
  final String status;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? sourceEstimateId;
  final bool isArchived;
  final String notes;
  final String terms;

  /// 'direct_invoice' when made with "New Invoice" rather than converted
  /// from a client-approved estimate (see EstimateOrigin)
  final String? origin;

  bool get isDirect => origin == 'direct_invoice';

  /// the owner's cash discount when this invoice was made (see
  /// CashDiscount); null = plain prices
  final double? cashDiscountPercent;

  /// how it was paid ('cash', 'check', 'bank', 'venmo', 'paypal', 'zelle',
  /// 'card'), set when marked paid; null for older invoices
  final String? paymentMethod;

  /// what was collected: the regular price by card, the cash price otherwise
  final double? amountPaid;

  /// the latest online payment, written only by the backend
  /// (payment_service.py); null = never paid online
  final OnlinePayment? onlinePayment;

  /// scheduled | charging | done | failed | cancelled; null = not on autopay
  final String? autopayStatus;
  final DateTime? autopayChargeOn;

  /// "Visa ending 4242"
  final String? autopayLabel;

  /// the one property this is for; null when it's the client's own address,
  /// or when it covers several (then each line has its own)
  final PropertyRef? property;

  /// a bank payment is clearing or an autopay charge is under way
  bool get isPaymentProcessing =>
      status != InvoiceStatus.paid &&
      (onlinePayment?.status == 'processing' || autopayStatus == 'charging');

  bool get isAutopayScheduled =>
      status != InvoiceStatus.paid &&
      !isPaymentProcessing &&
      autopayStatus == 'scheduled';

  /// money is already on its way, so don't send reminders
  bool get isSettling => isPaymentProcessing || isAutopayScheduled;

  /// when an overdue-invoice reminder notification was last created; null
  /// means none has been sent yet
  final DateTime? lastReminderSentAt;

  bool get isPending => status == InvoiceStatus.pending;
  bool get isApproved => InvoiceStatus.isSent(status);
  bool get isDenied => status == InvoiceStatus.denied;

  /// create invoice from firestore map data
  factory Invoice.fromMap(Map<String, dynamic> map) {
    final serviceRows = (map['services'] as List<dynamic>? ?? const <dynamic>[])
        .whereType<Map<String, dynamic>>()
        .map(InvoiceServiceItem.fromMap)
        .toList();

    DateTime readDate(dynamic value) {
      if (value is Timestamp) {
        return value.toDate();
      }
      if (value is String) {
        return DateTime.tryParse(value) ?? DateTime.now();
      }
      return DateTime.now();
    }

    DateTime? readOptionalDate(dynamic value) {
      if (value is Timestamp) return value.toDate();
      if (value is String) return DateTime.tryParse(value);
      return null;
    }

    return Invoice(
      id: (map['id'] as String? ?? '').trim(),
      invoiceNumber:
          Invoice.numberFromEstimate(map['invoiceNumber'] as String? ?? ''),
      clientId: (map['clientId'] as String? ?? '').trim(),
      services: serviceRows,
      total: (map['total'] as num? ?? 0).toDouble(),
      status: (map['status'] as String? ?? InvoiceStatus.pending).trim(),
      createdAt: readDate(map['createdAt']),
      updatedAt: readDate(map['updatedAt']),
      sourceEstimateId: (map['sourceEstimateId'] as String?)?.trim(),
      isArchived: map['archived'] as bool? ?? false,
      notes: (map['notes'] as String? ?? '').trim(),
      terms: (map['terms'] as String? ?? '').trim(),
      lastReminderSentAt: readOptionalDate(map['lastReminderSentAt']),
      origin: (map['origin'] as String?)?.trim(),
      cashDiscountPercent: (map['cashDiscountPercent'] as num?)?.toDouble(),
      paymentMethod: (map['paymentMethod'] as String?)?.trim(),
      amountPaid: (map['amountPaid'] as num?)?.toDouble(),
      onlinePayment: map['onlinePayment'] is Map
          ? OnlinePayment.fromMap(
              Map<String, dynamic>.from(map['onlinePayment'] as Map))
          : null,
      autopayStatus: (map['autopayStatus'] as String?)?.trim(),
      autopayChargeOn: readOptionalDate(map['autopayChargeOn']),
      autopayLabel: (map['autopayLabel'] as String?)?.trim(),
      property: PropertyRef.from(map['propertyId'], map['propertyAddress']),
    );
  }

  /// for creating an invoice; the online payment fields are the backend's
  Map<String, dynamic> toMap() {
    return {
      'id': id,
      'invoiceNumber': invoiceNumber,
      'clientId': clientId,
      'services': services.map((item) => item.toMap()).toList(),
      'total': total,
      'status': status,
      'createdAt': createdAt,
      'updatedAt': updatedAt,
      'sourceEstimateId': sourceEstimateId,
      'archived': isArchived,
      'notes': notes,
      'terms': terms,
      'lastReminderSentAt': lastReminderSentAt,
      'origin': origin,
      'cashDiscountPercent': cashDiscountPercent,
      'paymentMethod': paymentMethod,
      'amountPaid': amountPaid,
      'propertyId': property?.id,
      'propertyAddress': property?.address,
    };
  }
}

/// one Stripe payment's state, as shown on the invoice
class OnlinePayment {
  const OnlinePayment({
    required this.status,
    required this.method,
    this.reason = '',
    this.refunded = 0,
    this.disputed = false,
  });

  /// processing | paid | failed
  final String status;

  /// 'card' or 'bank'
  final String method;

  /// why it failed
  final String reason;
  final double refunded;
  final bool disputed;

  factory OnlinePayment.fromMap(Map<String, dynamic> map) => OnlinePayment(
        status: (map['status'] as String? ?? '').trim(),
        method: (map['method'] as String? ?? '').trim(),
        reason: (map['reason'] as String? ?? '').trim(),
        refunded: (map['refunded'] as num? ?? 0).toDouble(),
        disputed: map['disputed'] == true,
      );
}

class InvoiceServiceItem {
  const InvoiceServiceItem({
    required this.name,
    required this.price,
    this.description = '',
    this.unitPrice,
    this.quantity,
    this.unit,
    this.property,
  });

  final String name;
  final double price;
  final String description;
  /// price per [unit] (e.g. $1 per foot); null means [price] is a flat fee
  final double? unitPrice;
  final double? quantity;
  final String? unit;

  /// set on every line of a document that covers several properties
  final PropertyRef? property;

  InvoiceServiceItem withProperty(PropertyRef? value) => InvoiceServiceItem(
        name: name,
        price: price,
        description: description,
        unitPrice: unitPrice,
        quantity: quantity,
        unit: unit,
        property: value,
      );

  bool get isPerUnit => unitPrice != null && quantity != null;

  /// "\$12.50", or "-\$12.50" for a discount line
  String get priceLabel => price < 0
      ? '-\$${(-price).toStringAsFixed(2)}'
      : '\$${price.toStringAsFixed(2)}';

  /// create service item from firestore map
  factory InvoiceServiceItem.fromMap(Map<String, dynamic> map) {
    return InvoiceServiceItem(
      name: (map['name'] as String? ?? '').trim(),
      price: (map['price'] as num? ?? 0).toDouble(),
      description: (map['description'] as String? ?? '').trim(),
      unitPrice: (map['unitPrice'] as num?)?.toDouble(),
      quantity: (map['quantity'] as num?)?.toDouble(),
      unit: (map['unit'] as String?)?.trim(),
      property: PropertyRef.from(map['propertyId'], map['propertyAddress']),
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'name': name,
      'price': price,
      'description': description,
      'unitPrice': unitPrice,
      'quantity': quantity,
      'unit': unit,
      if (property != null) ...{
        'propertyId': property!.id,
        'propertyAddress': property!.address,
      },
    };
  }
}

class InvoiceStatus {
  static const pending = 'pending';

  /// estimates only: drafted by the assistant and not sent yet. Only the
  /// owner can read a draft (firestore.rules); Send moves it to [pending].
  static const draft = 'draft';
  static const sent = 'sent';
  // Kept for backwards compatibility with legacy invoice documents.
  static const approved = 'approved';
  static const denied = 'denied';
  static const changesRequested = 'changes_requested';
  static const paid = 'paid';

  static bool isSent(String status) {
    final normalized = status.trim().toLowerCase();
    return normalized == sent || normalized == approved;
  }

  static String displayLabel(String status) {
    final normalized = status.trim().toLowerCase();
    if (isSent(normalized)) {
      return sent;
    }
    if (normalized.isEmpty) {
      return pending;
    }
    return normalized;
  }
}
