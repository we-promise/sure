import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/account.dart';

void main() {
  group('Account.balanceAsDouble', () {
    Account account({
      required String balance,
      int? balanceCents,
      String currency = 'USD',
    }) {
      return Account(
        id: '1',
        name: 'Checking',
        balance: balance,
        balanceCents: balanceCents,
        currency: currency,
        accountType: 'depository',
      );
    }

    test('uses balance_cents for dot-thousands currencies', () {
      final cop = account(
        balance: r'CO$450.300,50',
        balanceCents: 45030050,
        currency: 'COP',
      );
      expect(cop.balanceAsDouble, closeTo(450300.50, 0.001));
    });

    test('does not drop balances of a million or more to zero', () {
      final cop = account(
        balance: r'CO$1.234.567,89',
        balanceCents: 123456789,
        currency: 'COP',
      );
      expect(cop.balanceAsDouble, closeTo(1234567.89, 0.001));
    });

    test('respects zero-decimal currencies', () {
      final jpy = account(
        balance: '¥12,345',
        balanceCents: 12345,
        currency: 'JPY',
      );
      expect(jpy.balanceAsDouble, 12345);
    });

    test('falls back to parsing the formatted string without cents', () {
      expect(account(balance: r'$1,234.56').balanceAsDouble, 1234.56);
      expect(
        account(balance: r'CO$450.300,50', currency: 'COP').balanceAsDouble,
        closeTo(450300.50, 0.001),
      );
      expect(account(balance: '-$42.00').balanceAsDouble, -42.0);
    });
  });
}
