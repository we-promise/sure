import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' hide Transaction;
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/services/database_helper.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final storage = OfflineStorageService();
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('sure-storage-');
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(temp.path);
  });

  tearDown(() async {
    await DatabaseHelper.instance.close();
    await temp.delete(recursive: true);
  });

  Transaction coffee(String name) => Transaction.fromJson({
        'id': 'tx-1',
        'name': name,
        'date': '2026-11-30',
        'amount': '4.50',
        'currency': 'USD',
        'classification': 'expense',
        'account': {'id': 'acct'},
      });

  test('an update writes over the cached row', () async {
    await storage.upsertTransactionFromServer(coffee('Coffee'));

    await storage.updateTransactionFromServer(coffee('Espresso'));

    final rows = await storage.getTransactions(accountId: 'acct');
    expect(rows.map((row) => row.name), ['Espresso']);
  });

  test('an update leaves a deleted row deleted', () async {
    await storage.upsertTransactionFromServer(coffee('Coffee'));
    await storage.deleteTransactionByServerId('tx-1');

    await storage.updateTransactionFromServer(coffee('Espresso'));

    expect(await storage.getTransactions(accountId: 'acct'), isEmpty);
  });
}
