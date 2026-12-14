class ReceiptScan {
  final String id;
  final String status;
  final String accountId;
  final String? transactionId;
  final List<Map<String, dynamic>> reviewReasons;

  const ReceiptScan({
    required this.id,
    required this.status,
    required this.accountId,
    this.transactionId,
    this.reviewReasons = const [],
  });

  /// Throws a [FormatException] for an answer without the scan's id or account.
  factory ReceiptScan.fromJson(Map<String, dynamic> json) {
    return ReceiptScan(
      id: _requiredString(json, 'id'),
      status: json['status']?.toString() ?? 'processing',
      accountId: _requiredString(json, 'account_id'),
      transactionId: json['transaction_id']?.toString(),
      reviewReasons: (json['review_reasons'] as List? ?? const [])
          .whereType<Map>()
          .map((reason) => Map<String, dynamic>.from(reason))
          .toList(),
    );
  }

  static String _requiredString(Map<String, dynamic> json, String key) {
    final value = json[key];
    if (value is String && value.isNotEmpty) return value;
    throw FormatException('Receipt scan answer without "$key"');
  }
}
