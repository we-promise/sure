class Transaction {
  final String? id;
  final String accountId;
  final String name;
  final String date;
  final String amount;
  final String currency;
  final String nature; // "expense" or "income"
  final String? notes;
  final String? categoryId;
  final String? categoryName;
  final bool categoryProvided;
  final String? merchantId;
  final String? merchantName;
  final bool merchantProvided;
  final List<String> tagIds;
  final List<String> tagNames;
  final bool tagsProvided;

  /// The stored amount, unrounded, as a plain decimal string in the API's
  /// sign convention (positive = outflow, negative = inflow). Null when the
  /// server predates the field.
  final String? amountDecimal;

  /// The transaction kind (`standard`, `loan_payment`,
  /// `investment_contribution`, `funds_movement`, ...). Null when the server
  /// predates the field.
  final String? kind;

  /// Whether the entry is left out of budgets and reports. Splitting marks
  /// the parent excluded. Null when the server predates the field.
  final bool? excluded;

  /// Whether the entry has split children. Null when the server predates the
  /// field.
  final bool? splitParent;

  /// The scanned receipt this transaction came from or was matched to, with
  /// the transaction's attachments; null when there is neither.
  final TransactionReceipt? receipt;

  /// "processing", "completed", "needs_review" or "failed", or null without a receipt.
  String? get receiptStatus => receipt?.status;
  bool get receiptProcessing => receiptStatus == 'processing';
  bool get receiptNeedsReview => receiptStatus == 'needs_review';
  bool get receiptFailed => receiptStatus == 'failed';
  List<String> get receiptReviewReasons => receipt?.reviewReasons ?? const [];
  List<ReceiptLineItem> get receiptLineItems => receipt?.lineItems ?? const [];
  List<TransactionAttachment> get attachments => receipt?.attachments ?? const [];

  Transaction({
    this.id,
    required this.accountId,
    required this.name,
    required this.date,
    required this.amount,
    required this.currency,
    required this.nature,
    this.notes,
    this.categoryId,
    this.categoryName,
    bool? categoryProvided,
    this.merchantId,
    this.merchantName,
    bool? merchantProvided,
    List<String> tagIds = const [],
    List<String> tagNames = const [],
    bool? tagsProvided,
    this.amountDecimal,
    this.kind,
    this.excluded,
    this.splitParent,
    this.receipt,
  })  : tagIds = List.unmodifiable(tagIds),
        tagNames = List.unmodifiable(tagNames),
        categoryProvided =
            categoryProvided ?? (categoryId != null || categoryName != null),
        merchantProvided =
            merchantProvided ?? (merchantId != null || merchantName != null),
        tagsProvided =
            tagsProvided ?? (tagIds.isNotEmpty || tagNames.isNotEmpty);

  factory Transaction.fromJson(Map<String, dynamic> json) {
    // Handle both API formats:
    // 1. New format: {"account": {"id": "xxx", "name": "..."}}
    // 2. Old format: {"account_id": "xxx"}
    String accountId = '';
    if (json['account'] != null && json['account'] is Map) {
      accountId = json['account']['id']?.toString() ?? '';
    } else if (json['account_id'] != null) {
      accountId = json['account_id']?.toString() ?? '';
    }

    // Handle classification (from backend) or nature (from mobile)
    String nature = 'expense';
    if (json['classification'] != null) {
      final classification =
          json['classification']?.toString().toLowerCase() ?? '';
      nature = classification == 'income' ? 'income' : 'expense';
    } else if (json['nature'] != null) {
      nature = json['nature']?.toString() ?? 'expense';
    }

    // Parse category from API response
    String? categoryId;
    String? categoryName;
    final categoryProvided = json.containsKey('category') ||
        json.containsKey('category_id') ||
        json.containsKey('category_name');
    if (json['category'] != null && json['category'] is Map) {
      categoryId = json['category']['id']?.toString();
      categoryName = json['category']['name']?.toString();
    } else if (json['category_id'] != null) {
      categoryId = json['category_id']?.toString();
      categoryName = json['category_name']?.toString();
    }

    String? merchantId;
    String? merchantName;
    final merchantProvided = json.containsKey('merchant') ||
        json.containsKey('merchant_id') ||
        json.containsKey('merchant_name');
    if (json['merchant'] != null && json['merchant'] is Map) {
      merchantId = json['merchant']['id']?.toString();
      merchantName = json['merchant']['name']?.toString();
    } else if (json['merchant_id'] != null) {
      merchantId = json['merchant_id']?.toString();
      merchantName = json['merchant_name']?.toString();
    }

    final tagIds = <String>[];
    final tagNames = <String>[];
    final tagsProvided = json.containsKey('tags') ||
        json.containsKey('tag_ids') ||
        json.containsKey('tag_names');
    if (json['tags'] is List) {
      for (final tag in json['tags']) {
        if (tag is Map) {
          final id = tag['id']?.toString().trim();
          if (id != null && id.isNotEmpty) {
            tagIds.add(id);
            tagNames.add(tag['name']?.toString() ?? '');
          }
        }
      }
    } else if (json['tag_ids'] is List) {
      final rawIds = json['tag_ids'] as List;
      final rawNames =
          json['tag_names'] is List ? json['tag_names'] as List : const [];
      for (var i = 0; i < rawIds.length; i++) {
        final id = rawIds[i]?.toString().trim() ?? '';
        if (id.isNotEmpty) {
          tagIds.add(id);
          tagNames
              .add(i < rawNames.length ? rawNames[i]?.toString() ?? '' : '');
        }
      }
    }
    while (tagNames.length < tagIds.length) {
      tagNames.add('');
    }

    return Transaction(
      id: json['id']?.toString(),
      accountId: accountId,
      name: json['name']?.toString() ?? '',
      date: json['date']?.toString() ?? '',
      amount: json['amount']?.toString() ?? '0',
      currency: json['currency']?.toString() ?? '',
      nature: nature,
      notes: json['notes']?.toString(),
      categoryId: categoryId,
      categoryName: categoryName,
      categoryProvided: categoryProvided,
      merchantId: merchantId,
      merchantName: merchantName,
      merchantProvided: merchantProvided,
      tagIds: tagIds,
      tagNames: tagNames,
      tagsProvided: tagsProvided,
      amountDecimal: _nonEmptyString(json['amount_decimal']),
      kind: _nonEmptyString(json['kind']),
      excluded: json['excluded'] is bool ? json['excluded'] as bool : null,
      splitParent:
          json['split_parent'] is bool ? json['split_parent'] as bool : null,
      receipt: TransactionReceipt.fromApi(json),
    );
  }

  static String? _nonEmptyString(Object? value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  Map<String, dynamic> toJson() {
    return {
      if (id != null) 'id': id,
      'account_id': accountId,
      'name': name,
      'date': date,
      'amount': amount,
      'currency': currency,
      'nature': nature,
      if (notes != null) 'notes': notes,
      if (categoryId != null) 'category_id': categoryId,
      if (categoryName != null) 'category_name': categoryName,
      if (merchantId != null) 'merchant_id': merchantId,
      if (merchantName != null) 'merchant_name': merchantName,
      if (tagIds.isNotEmpty) 'tag_ids': tagIds,
      if (tagNames.isNotEmpty) 'tag_names': tagNames,
    };
  }

  bool get isExpense => nature == 'expense';
  bool get isIncome => nature == 'income';
}

class TransactionReceipt {
  /// The scan this receipt came from. A bank transaction the server merged a
  /// receipt into carries the scan of the placeholder it replaced.
  final String? scanId;
  final String? status;

  /// The currency the line items are in, which can differ from the
  /// transaction's; null when the receipt's currency wasn't read.
  final String? currency;
  final List<String> reviewReasons;
  final List<ReceiptLineItem> lineItems;
  final List<TransactionAttachment> attachments;

  TransactionReceipt({
    this.scanId,
    this.status,
    this.currency,
    List<String> reviewReasons = const [],
    List<ReceiptLineItem> lineItems = const [],
    List<TransactionAttachment> attachments = const [],
  })  : reviewReasons = List.unmodifiable(reviewReasons),
        lineItems = List.unmodifiable(lineItems),
        attachments = List.unmodifiable(attachments);

  /// Reads the API's `receipt` and `attachments` fields of a transaction.
  static TransactionReceipt? fromApi(Map<String, dynamic> json) {
    final receipt = json['receipt'] is Map ? Map<String, dynamic>.from(json['receipt'] as Map) : null;
    final attachments = json['attachments'] is List ? json['attachments'] as List : const [];
    if (receipt == null && attachments.isEmpty) return null;

    return fromJson({...?receipt, 'attachments': attachments});
  }

  static TransactionReceipt fromJson(Map<String, dynamic> json) {
    final scanId = json['scan_id']?.toString().trim();
    final status = json['status']?.toString().trim();
    final currency = json['currency']?.toString().trim();
    return TransactionReceipt(
      scanId: scanId == null || scanId.isEmpty ? null : scanId,
      status: status == null || status.isEmpty ? null : status,
      currency: currency == null || currency.isEmpty ? null : currency,
      reviewReasons: [
        for (final reason in (json['review_reasons'] as List? ?? const []))
          if (reason is Map && reason['reason'] != null) reason['reason'].toString()
          else if (reason is String) reason,
      ],
      lineItems: [
        for (final item in (json['line_items'] as List? ?? const []))
          if (item is Map) ReceiptLineItem.fromJson(Map<String, dynamic>.from(item)),
      ],
      attachments: [
        for (final attachment in (json['attachments'] as List? ?? const []))
          if (attachment is Map) TransactionAttachment.fromJson(Map<String, dynamic>.from(attachment)),
      ],
    );
  }

  /// The form stored in the offline database (see TransactionReceipt.fromJson).
  Map<String, dynamic> toJson() => {
        'scan_id': scanId,
        'status': status,
        'currency': currency,
        'review_reasons': [for (final reason in reviewReasons) {'reason': reason}],
        'line_items': [for (final item in lineItems) item.toJson()],
        'attachments': [for (final attachment in attachments) attachment.toJson()],
      };
}

class ReceiptLineItem {
  final String name;

  /// The line total before its discount, as read from the receipt.
  final String? amount;

  /// The line's discount as a positive number, also on a refund line.
  final String? discount;
  final String? categoryName;

  const ReceiptLineItem({required this.name, this.amount, this.discount, this.categoryName});

  /// What the line cost after its discount, in the decimals the receipt used.
  /// The discount makes a refund line's negative amount smaller, as on the
  /// server. Without a readable discount this is [amount] unchanged.
  String? get netAmount {
    final amount = this.amount;
    final discount = this.discount;
    if (amount == null || discount == null) return amount;

    final gross = _Decimal.tryParse(amount);
    final off = _Decimal.tryParse(discount);
    if (gross == null || off == null || off.units == BigInt.zero) return amount;

    final scale = gross.scale > off.scale ? gross.scale : off.scale;
    final grossUnits = gross.unitsAt(scale);
    final offUnits = off.unitsAt(scale);
    final net = grossUnits.isNegative ? grossUnits + offUnits : grossUnits - offUnits;
    return _Decimal(net, scale).toString();
  }

  Map<String, dynamic> toJson() =>
      {'name': name, 'amount': amount, 'discount': discount, 'category_name': categoryName};

  factory ReceiptLineItem.fromJson(Map<String, dynamic> json) => ReceiptLineItem(
        name: json['name']?.toString() ?? '',
        amount: json['amount']?.toString(),
        discount: json['discount']?.toString(),
        categoryName: json['category_name']?.toString(),
      );
}

/// A decimal number as whole units of 10^-[scale], so line arithmetic keeps
/// the receipt's cents exact.
class _Decimal {
  final BigInt units;
  final int scale;

  const _Decimal(this.units, this.scale);

  static final _pattern =
      RegExp(r'^(-?)(\d+)(?:[.,](\d+))?(?:[eE]([+-]?\d{1,2}))?$');

  /// Reads "12.99", "12,99", "-3" or exponent notation such as "1e-7", which
  /// is how a JSON number that small reads back; null for anything else.
  static _Decimal? tryParse(String text) {
    final match = _pattern.firstMatch(text.trim());
    if (match == null) return null;
    final fraction = match.group(3) ?? '';
    var units = BigInt.parse('${match.group(2)}$fraction');
    var scale = fraction.length - int.parse(match.group(4) ?? '0');
    if (scale < 0) {
      units *= BigInt.from(10).pow(-scale);
      scale = 0;
    }
    return _Decimal(match.group(1) == '-' ? -units : units, scale);
  }

  BigInt unitsAt(int scale) => units * BigInt.from(10).pow(scale - this.scale);

  @override
  String toString() {
    final digits = units.abs().toString().padLeft(scale + 1, '0');
    final sign = units.isNegative ? '-' : '';
    if (scale == 0) return '$sign$digits';
    final split = digits.length - scale;
    return '$sign${digits.substring(0, split)}.${digits.substring(split)}';
  }
}

class TransactionAttachment {
  final String url;
  final String? thumbnailUrl;
  final String contentType;
  final String filename;

  const TransactionAttachment({
    required this.url,
    required this.contentType,
    required this.filename,
    this.thumbnailUrl,
  });

  bool get isImage => contentType.startsWith('image/');

  Map<String, dynamic> toJson() => {
        'url': url,
        'thumbnail_url': thumbnailUrl,
        'content_type': contentType,
        'filename': filename,
      };

  factory TransactionAttachment.fromJson(Map<String, dynamic> json) => TransactionAttachment(
        url: json['url']?.toString() ?? '',
        thumbnailUrl: json['thumbnail_url']?.toString(),
        contentType: json['content_type']?.toString() ?? '',
        filename: json['filename']?.toString() ?? '',
      );
}
