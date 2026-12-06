import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sure_mobile/services/accounts_service.dart';
import 'package:sure_mobile/services/database_helper.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/sync_service.dart';
import 'package:sure_mobile/services/transactions_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final storage = OfflineStorageService();
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('sure-full-sync-');
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(temp.path);
    await storage.saveTransaction(
      accountId: 'acct',
      name: 'Coffee',
      date: '2026-11-30',
      amount: '4.50',
      currency: 'USD',
      nature: 'expense',
    );
  });

  tearDown(() async {
    await DatabaseHelper.instance.close();
    await temp.delete(recursive: true);
  });

  SyncService service({required bool accountsOk}) {
    final client = MockClient((request) async {
      if (request.method == 'POST') {
        return http.Response('temporarily unavailable', 503);
      }
      if (request.url.path.endsWith('/accounts')) {
        return accountsOk
            ? http.Response('{"accounts":[]}', 200)
            : http.Response('temporarily unavailable', 503);
      }
      return http.Response('{"transactions":[]}', 200);
    });
    return SyncService(
      transactionsService: TransactionsService(client: client),
      accountsService: AccountsService(client: client),
    );
  }

  test('a failed upload still reports the refreshed account cache', () async {
    final result = await service(accountsOk: true).performFullSync('token');

    expect(result.success, isFalse);
    expect(result.accountsRefreshed, isTrue);
  });

  test('a failed account step reports no refresh', () async {
    final result = await service(accountsOk: false).performFullSync('token');

    expect(result.success, isFalse);
    expect(result.accountsRefreshed, isFalse);
  });
}
