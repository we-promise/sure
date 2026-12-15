import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/receipt_scan.dart';

void main() {
  test('reads the scan the server created', () {
    final scan = ReceiptScan.fromJson({'id': 'scan_1', 'account_id': 'acct_1', 'transaction_id': 'tx_1'});

    expect(scan.id, 'scan_1');
    expect(scan.accountId, 'acct_1');
    expect(scan.transactionId, 'tx_1');
    expect(scan.status, 'processing');
  });

  test('refuses an answer without an id or an account', () {
    expect(() => ReceiptScan.fromJson({'account_id': 'acct_1'}), throwsFormatException);
    expect(() => ReceiptScan.fromJson({'id': 'scan_1'}), throwsFormatException);
    expect(() => ReceiptScan.fromJson({'id': 'scan_1', 'account_id': null}), throwsFormatException);
  });

  test('refuses review reasons that are not a list, and keeps a missing or listed one', () {
    expect(() => ReceiptScan.fromJson({'id': 'scan_1', 'account_id': 'acct_1', 'review_reasons': {}}),
        throwsFormatException);

    expect(ReceiptScan.fromJson({'id': 'scan_1', 'account_id': 'acct_1'}).reviewReasons, isEmpty);
    expect(
        ReceiptScan.fromJson({
          'id': 'scan_1',
          'account_id': 'acct_1',
          'review_reasons': [
            {'reason': 'old_date'},
          ],
        }).reviewReasons,
        [
          {'reason': 'old_date'},
        ]);
  });
}
