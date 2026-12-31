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
    // Prefer the minor units the API sends: the formatted string uses the
    // currency's own separators (e.g. COP "450.300,50"), which a plain
    // parse reads as 450.3005.
    final cents = balanceCents;
    if (cents != null) {
      final decimals = SplitMath.currencyDecimals(currency);
      var divisor = 1.0;
      for (var i = 0; i < decimals; i++) {
        divisor *= 10;
      }
      return cents / divisor;
    }
    return _parseFormattedBalance(balance);
  }

  static double _parseFormattedBalance(String value) {
    try {
      var cleaned = value.replaceAll(RegExp(r'[^\d.,-]'), '');
      final lastDot = cleaned.lastIndexOf('.');
      final lastComma = cleaned.lastIndexOf(',');
      if (lastDot >= 0 && lastComma >= 0) {
        // The last separator is the decimal mark, the other groups thousands.
        if (lastComma > lastDot) {
          cleaned = cleaned.replaceAll('.', '').replaceAll(',', '.');
        } else {
          cleaned = cleaned.replaceAll(',', '');
        }
      } else if (lastComma >= 0) {
        cleaned = cleaned.replaceAll(',', '');
      } else if (cleaned.indexOf('.') != lastDot) {
        // Several dots can only be thousands separators.
        cleaned = cleaned.replaceAll('.', '');
      }
      return double.parse(cleaned);
    } catch (e) {
      return 0.0;
    }
  }
}
