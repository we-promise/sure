import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' hide Transaction;
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/services/database_helper.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/session_guard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final storage = OfflineStorageService();
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('sure-session-');
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(temp.path);
  });

  tearDown(() async {
    await DatabaseHelper.instance.close();
    await temp.delete(recursive: true);
  });

  final rows = [
    for (var i = 0; i < 20; i++)
      Transaction.fromJson({
        'id': 'tx-$i',
        'name': 'Coffee',
        'date': '2026-11-30',
        'amount': '4.50',
        'currency': 'USD',
        'classification': 'expense',
        'account': {'id': 'acct'},
      }),
  ];

  // End the session at each check in turn, covering both the gap between rows
  // and the gap between looking a row up and writing it.
  for (final endAt in [1, 2, 7, 8]) {
    test('a sync ended at check $endAt leaves no rows after logout', () async {
      final guard = SessionGuard();
      final session = guard.current;
      Future<void>? clear;
      var checks = 0;

      await storage.syncTransactionsFromServer(
        rows,
        shouldContinue: () {
          if (++checks == endAt) {
            guard.invalidate();
            clear = storage.clearAllData();
          }
          return guard.isCurrent(session);
        },
      );
      await clear;

      expect(checks, greaterThanOrEqualTo(endAt));
      expect(await storage.getTransactions(), isEmpty);
    });
  }

  test('a sync whose session stays current stores every row', () async {
    await storage.syncTransactionsFromServer(rows, shouldContinue: () => true);
    expect(await storage.getTransactions(), hasLength(rows.length));
  });
}
