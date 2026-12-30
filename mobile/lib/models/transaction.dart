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

  /// Whether this transfer-kind entry is matched to its other leg (the API's
  /// `transfer` object). Null when the response did not say.
  final bool? transferMatched;

  /// For a matched transfer, whether money moves into a liability account
  /// (Transfer#payment? on the server). Null when unmatched or unknown.
  final bool? transferPayment;

  /// For a matched transfer, whether its outflow leg owns a category
  /// (Transfer#categorizable?): money into a loan, or into an investment or
  /// crypto account from outside one. Null when unmatched or unknown.
  final bool? transferCategorizable;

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
    this.transferMatched,
    this.transferPayment,
    this.transferCategorizable,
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
      transferMatched:
          !json.containsKey('transfer') ? null : json['transfer'] is Map,
      transferPayment: _transferPayment(json, nature),
      transferCategorizable: _transferCategorizable(json, nature),
    );
  }

  static const _liabilityAccountTypes = {
    'credit_card',
    'loan',
    'other_liability',
  };

  /// Mirrors Transfer#payment?: the transfer's destination (inflow) account
  /// is a liability. The inflow leg's destination is its own account; the
  /// outflow leg's is the other account the API names.
  static bool? _transferPayment(Map<String, dynamic> json, String nature) {
    final types = _transferAccountTypes(json, nature);
    if (types == null) return null;
    return _liabilityAccountTypes.contains(types.destination);
  }

  static const _investmentAccountTypes = {'investment', 'crypto'};

  /// Mirrors Transfer#categorizable? via Transfer.kind_for_account: the
  /// outflow leg's kind is loan_payment or investment_contribution.
  static bool? _transferCategorizable(
    Map<String, dynamic> json,
    String nature,
  ) {
    final types = _transferAccountTypes(json, nature);
    if (types == null) return null;
    if (types.destination == 'loan') return true;
    return _investmentAccountTypes.contains(types.destination) &&
        !_investmentAccountTypes.contains(types.source);
  }

  /// The transfer's (destination, source) account types: the inflow leg's
  /// destination is its own account and its source the other account the API
  /// names, and the reverse for the outflow leg.
  static ({String destination, String source})? _transferAccountTypes(
    Map<String, dynamic> json,
    String nature,
  ) {
    final transfer = json['transfer'];
    if (transfer is! Map) return null;
    final own = json['account'];
    final other = transfer['other_account'];
    if (own is! Map || other is! Map) return null;
    final ownType = own['account_type']?.toString() ?? '';
    final otherType = other['account_type']?.toString() ?? '';
    if (ownType.isEmpty || otherType.isEmpty) return null;
    return nature == 'income'
        ? (destination: ownType, source: otherType)
        : (destination: otherType, source: ownType);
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
