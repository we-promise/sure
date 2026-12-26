import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/models/transaction.dart';

Map<String, dynamic> _json({
  String classification = 'expense',
  String accountType = 'depository',
  Object? transfer,
  bool includeTransfer = true,
}) =>
    {
      'id': 'tx_1',
      'account': {'id': 'acct_1', 'account_type': accountType},
      'name': 'Card payment',
      'date': '2026-06-01',
      'amount': r'$100.00',
      'currency': 'USD',
      'classification': classification,
      'kind': 'cc_payment',
      if (includeTransfer) 'transfer': transfer,
    };

Map<String, dynamic> _transferTo(String accountType) => {
      'id': 'tr_1',
      'other_account': {'id': 'acct_2', 'account_type': accountType},
    };

void main() {
  test('no transfer key leaves match state unknown', () {
    final t = Transaction.fromJson(_json(includeTransfer: false));
    expect(t.transferMatched, isNull);
    expect(t.transferPayment, isNull);
  });

  test('a null transfer is an unmatched leg', () {
    final t = Transaction.fromJson(_json());
    expect(t.transferMatched, isFalse);
    expect(t.transferPayment, isNull);
  });

  test('the outflow leg pays a liability when the other account is one', () {
    final t = Transaction.fromJson(
      _json(transfer: _transferTo('credit_card')),
    );
    expect(t.transferMatched, isTrue);
    expect(t.transferPayment, isTrue);
  });

  test('the outflow leg into an asset account is not a payment', () {
    final t = Transaction.fromJson(_json(transfer: _transferTo('depository')));
    expect(t.transferPayment, isFalse);
  });

  test('the inflow leg checks its own account', () {
    final t = Transaction.fromJson(_json(
      classification: 'income',
      accountType: 'loan',
      transfer: _transferTo('depository'),
    ));
    expect(t.transferPayment, isTrue);
  });

  test('match state survives the offline database round trip', () {
    final offline = OfflineTransaction.fromTransaction(
      Transaction.fromJson(_json(transfer: _transferTo('loan'))),
      localId: 'local_1',
    );
    final restored =
        OfflineTransaction.fromDatabaseMap(offline.toDatabaseMap());
    expect(restored.transferMatched, isTrue);
    expect(restored.transferPayment, isTrue);
  });
}
