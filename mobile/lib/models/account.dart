import '../utils/json_parsing.dart';
import '../utils/split_math.dart';

class Account {
  final String id;
  final String name;
  final String balance;
  final int? balanceCents;
  final String? cashBalance;
  final int? cashBalanceCents;
  final String currency;
  final String? classification;
  final String accountType;
  final String? subtype;
  final String? status;
  final String? institutionName;
  final String? institutionDomain;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  Account({
    required this.id,
    required this.name,
    required this.balance,
    this.balanceCents,
    this.cashBalance,
    this.cashBalanceCents,
    required this.currency,
    this.classification,
    required this.accountType,
    this.subtype,
    this.status,
    this.institutionName,
    this.institutionDomain,
    this.createdAt,
    this.updatedAt,
  });

  factory Account.fromJson(Map<String, dynamic> json) {
    return Account(
      id: json['id'].toString(),
      name: JsonParsing.parseRequiredString(json['name'], 'account name'),
      balance: JsonParsing.parseRequiredString(
        json['balance'],
        'account balance',
      ),
      balanceCents: JsonParsing.parseInt(json['balance_cents']),
      cashBalance: JsonParsing.parseString(json['cash_balance']),
      cashBalanceCents: JsonParsing.parseInt(json['cash_balance_cents']),
      currency: JsonParsing.parseRequiredString(
        json['currency'],
        'account currency',
      ),
      classification: JsonParsing.parseString(json['classification']),
      accountType: JsonParsing.parseRequiredString(
        json['account_type'],
        'account type',
      ),
      subtype: JsonParsing.parseString(json['subtype']),
      status: JsonParsing.parseString(json['status']),
      institutionName: JsonParsing.parseString(json['institution_name']),
      institutionDomain: JsonParsing.parseString(json['institution_domain']),
      createdAt: JsonParsing.parseDateTime(json['created_at']),
      updatedAt: JsonParsing.parseDateTime(json['updated_at']),
    );
  }

  bool get isAsset => classification == 'asset';
  bool get isLiability => classification == 'liability';

  double get balanceAsDouble {
    return _parseAmount(balance, currency: currency);
  }

  // Parses amounts formatted by any server locale. Handles comma or dot
  // grouping (including Indian lakh/crore) and either decimal separator, so a
  // German or Indian formatted balance never silently becomes zero.
  static double _parseAmount(String raw, {String? currency}) {
    // Currency symbols can contain separators, such as NPR's "Rs.". Parse only
    // the region between the first and last digit so symbol punctuation cannot
    // be mistaken for grouping or decimal separators.
    final firstDigit = raw.indexOf(RegExp(r'\d'));
    if (firstDigit < 0) return 0.0;
    final lastDigit = raw.lastIndexOf(RegExp(r'\d'));
    final numeric = raw
        .substring(firstDigit, lastDigit + 1)
        .replaceAll(RegExp(r'[^\d.,]'), '');
    if (numeric.isEmpty) return 0.0;

    final negative = raw.contains('-') ||
        raw.contains('\u2212') ||
        (raw.contains('(') && raw.contains(')'));
    final fractionDigits = _fractionDigitsFor(currency);

    final lastDot = numeric.lastIndexOf('.');
    final lastComma = numeric.lastIndexOf(',');

    String normalized;
    if (lastDot >= 0 && lastComma >= 0) {
      final decimalIndex = lastDot > lastComma ? lastDot : lastComma;
      final integerPart =
          numeric.substring(0, decimalIndex).replaceAll(RegExp(r'[.,]'), '');
      final fractionPart =
          numeric.substring(decimalIndex + 1).replaceAll(RegExp(r'[.,]'), '');
      normalized =
          fractionPart.isEmpty ? integerPart : '$integerPart.$fractionPart';
    } else if (lastComma >= 0) {
      normalized = _groupsToCanonical(numeric.split(','), fractionDigits);
    } else if (lastDot >= 0) {
      normalized = _groupsToCanonical(numeric.split('.'), fractionDigits);
    } else {
      normalized = numeric;
    }

    final value = double.tryParse(normalized) ?? 0.0;
    return negative ? -value : value;
  }

  static int _fractionDigitsFor(String? currency) {
    if (currency == null || currency.trim().isEmpty) return 2;
    return SplitMath.currencyDecimals(currency);
  }

  static String _groupsToCanonical(List<String> groups, int fractionDigits) {
    if (groups.length > 2) return groups.join();

    if (groups.length == 2) {
      final integerPart = groups[0];
      final fractionPart = groups[1];
      if (fractionPart.isEmpty) return integerPart;

      // A single separator followed by exactly three digits is grouping for
      // currencies with fewer than three fractional digits: "1,234" and the
      // German "1.234" both mean one thousand. Currencies with three or more
      // fractional digits (KWD, OMR, BHD) can legitimately print "1.234" as a
      // decimal amount, so do not join those groups.
      if (fractionPart.length == 3 && fractionDigits < 3) {
        return groups.join();
      }

      return '${integerPart.isEmpty ? '0' : integerPart}.$fractionPart';
    }

    return groups.first;
  }

  String get displayAccountType {
    switch (accountType) {
      case 'depository':
        return 'Bank Account';
      case 'credit_card':
        return 'Credit Card';
      case 'investment':
        return 'Investment';
      case 'loan':
        return 'Loan';
      case 'property':
        return 'Property';
      case 'vehicle':
        return 'Vehicle';
      case 'crypto':
        return 'Crypto';
      case 'other_asset':
        return 'Other Asset';
      case 'other_liability':
        return 'Other Liability';
      default:
        return accountType;
    }
  }
}
