import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/models/transaction.dart';

void main() {
  Map<String, dynamic> base() => {
        'id': 'tx_1',
        'account': {'id': 'acct_1'},
        'name': 'Corner Grocer',
        'date': '2026-11-14',
        'amount': r'$50.00',
        'currency': 'USD',
        'classification': 'expense',
      };

  test('parses receipt status, reasons, items and attachments', () {
    final transaction = Transaction.fromJson({
      ...base(),
      'receipt': {
        'status': 'needs_review',
        'merchant': 'Corner Grocer',
        'review_reasons': [
          {'reason': 'items_total_mismatch', 'total': '50.0'},
        ],
        'line_items': [
          {'name': 'Cheese', 'amount': '30.00', 'category_name': 'Food & Drink'},
        ],
      },
      'attachments': [
        {
          'id': 'att_1',
          'filename': 'r.jpg',
          'content_type': 'image/jpeg',
          'url': 'https://example.com/r.jpg',
          'thumbnail_url': 'https://example.com/r_thumb.jpg',
        },
      ],
    });

    expect(transaction.receiptStatus, 'needs_review');
    expect(transaction.receiptNeedsReview, isTrue);
    expect(transaction.receiptProcessing, isFalse);
    expect(transaction.receiptReviewReasons, ['items_total_mismatch']);
    expect(transaction.receiptLineItems.single.name, 'Cheese');
    expect(transaction.receiptLineItems.single.amount, '30.00');
    expect(transaction.receiptLineItems.single.categoryName, 'Food & Drink');
    expect(transaction.attachments.single.url, 'https://example.com/r.jpg');
    expect(transaction.attachments.single.isImage, isTrue);
  });

  test('keeps the receipt currency, and none when it was not read', () {
    TransactionReceipt? receipt(Object? currency) => Transaction.fromJson({
          ...base(),
          'receipt': {'status': 'completed', 'currency': currency},
        }).receipt;

    expect(receipt('EUR')!.currency, 'EUR');
    expect(receipt(null)!.currency, isNull);
    expect(receipt('')!.currency, isNull);
  });

  test('keeps the scan id through the offline database', () {
    final receipt = Transaction.fromJson({
      ...base(),
      'receipt': {'scan_id': 'scan_1', 'status': 'processing'},
    }).receipt!;

    expect(receipt.scanId, 'scan_1');
    expect(TransactionReceipt.fromJson(receipt.toJson()).scanId, 'scan_1');
  });

  test('a line item shows its amount after the discount', () {
    ReceiptLineItem item(Object? amount, Object? discount) =>
        ReceiptLineItem.fromJson({'name': 'Cheese', 'amount': amount, 'discount': discount});

    expect(item(30, 5).netAmount, '25');
    expect(item(30.0, 5.5).netAmount, '24.5');
    expect(item('30.00', '0.99').netAmount, '29.01');
    expect(item('12,50', '2,50').netAmount, '10.00');
    // A refund line's discount makes the negative amount smaller.
    expect(item(-30.0, 5.0).netAmount, '-25.0');
    expect(item('0.50', '1.00').netAmount, '-0.50');
    // No discount, or one that can't be read, leaves the amount as it was.
    expect(item('30.00', null).netAmount, '30.00');
    expect(item('30.00', 0).netAmount, '30.00');
    expect(item('30.00', 'n/a').netAmount, '30.00');
    expect(item(null, 5).netAmount, isNull);
  });

  test('a line item reads amounts in exponent notation exactly', () {
    ReceiptLineItem item(Object? amount, Object? discount) =>
        ReceiptLineItem.fromJson({'name': 'Coin', 'amount': amount, 'discount': discount});

    // A JSON number this small reads back as "1e-7".
    expect(0.0000001.toString(), '1e-7');
    expect(item(30, 0.0000001).netAmount, '29.9999999');
    expect(item('1.5E-3', '0.0005').netAmount, '0.0010');
    expect(item('2e2', '1').netAmount, '199');
    expect(item(-30, '1e-7').netAmount, '-29.9999999');
  });

  test('a line discount survives the offline database round trip', () {
    const item = ReceiptLineItem(name: 'Cheese', amount: '30.00', discount: '5.00');

    expect(ReceiptLineItem.fromJson(item.toJson()).netAmount, '25.00');
  });

  test('a transaction without a receipt has no receipt state', () {
    final transaction = Transaction.fromJson({...base(), 'receipt': null});

    expect(transaction.receiptStatus, isNull);
    expect(transaction.receiptNeedsReview, isFalse);
    expect(transaction.receiptLineItems, isEmpty);
    expect(transaction.attachments, isEmpty);
  });

  test('receipt survives the offline database round trip and server merges', () {
    final fromServer = Transaction.fromJson({
      ...base(),
      'receipt': {
        'status': 'processing',
        'currency': 'EUR',
        'review_reasons': [],
        'line_items': [
          {'name': 'Cheese', 'amount': '30.00', 'category_name': 'Food & Drink'},
        ],
      },
      'attachments': [
        {'id': 'a', 'filename': 'r.jpg', 'content_type': 'image/jpeg', 'url': 'https://example.com/r.jpg'},
      ],
    });

    final stored = OfflineTransaction.fromDatabaseMap(
      OfflineTransaction.fromTransaction(fromServer, localId: 'local_1').toDatabaseMap(),
    );
    final restored = stored.toTransaction();

    expect(restored.receiptProcessing, isTrue);
    expect(restored.receipt!.currency, 'EUR');
    expect(restored.receiptLineItems.single.name, 'Cheese');
    expect(restored.attachments.single.url, 'https://example.com/r.jpg');

    expect(stored.copyWith(syncStatus: SyncStatus.pending).toTransaction().receiptProcessing, isTrue);

    final read = Transaction.fromJson({
      ...base(),
      'receipt': {'status': 'completed', 'review_reasons': [], 'line_items': []},
    });
    expect(stored.mergeServerTransaction(read, accountId: 'acct_1').toTransaction().receiptStatus, 'completed');
  });

  test('a locally applied edit keeps the receipt', () {
    final fromServer = Transaction.fromJson({
      ...base(),
      'receipt': {'status': 'completed', 'review_reasons': [], 'line_items': []},
    });

    final edited = OfflineTransaction.fromTransaction(fromServer, localId: 'local_1')
        .toTransactionWithSubmittedUpdate(name: 'Grocer');

    expect(edited.name, 'Grocer');
    expect(edited.receiptStatus, 'completed');
  });
}
