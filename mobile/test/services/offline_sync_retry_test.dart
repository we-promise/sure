import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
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
    temp = await Directory.systemTemp.createTemp('sure-sync-');
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(temp.path);
  });

  tearDown(() async {
    await DatabaseHelper.instance.close();
    await temp.delete(recursive: true);
  });

  const row = {
    'id': 'tx-1',
    'name': 'Coffee',
    'date': '2026-11-30',
    'amount': '4.50',
    'currency': 'USD',
    'classification': 'expense',
    'account': {'id': 'acct'},
  };
  Future<OfflineTransaction> queue() => storage.saveTransaction(
        accountId: 'acct',
        name: 'Coffee',
        date: '2026-11-30',
        amount: '4.50',
        currency: 'USD',
        nature: 'expense',
      );
  SyncService service(MockClient client) => SyncService(
        transactionsService: TransactionsService(client: client),
        accountsService: AccountsService(client: client),
      );

  test(
      'a lost create response retries the same key and reconciles the downloaded copy',
      () async {
    final queued = await queue();
    final keys = <String>[];
    final sync = service(MockClient((request) async {
      if (request.method == 'POST') {
        final tx = jsonDecode(request.body)['transaction'];
        keys.add(tx['external_id'] as String);
        expect(tx['source'], TransactionsService.mobileIdempotencySource);
        if (keys.length == 1) throw http.ClientException('response lost');
        return http.Response(jsonEncode(row), 200);
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response('{"accounts":[]}', 200);
      }
      return http.Response(
          jsonEncode({
            'transactions': [row]
          }),
          200);
    }));
    expect((await sync.performFullSync('token')).success, isFalse);
    expect((await storage.getPendingTransactions()).single.localId,
        queued.localId);
    await DatabaseHelper.instance.close();
    expect((await sync.performFullSync('token')).success, isTrue);
    expect((await sync.performFullSync('token')).success, isTrue);
    expect(keys, [queued.localId, queued.localId]);
    final saved = (await storage.getTransactions()).single;
    expect(saved.id, 'tx-1');
    expect(saved.syncStatus, SyncStatus.synced);
  });

  test('a failed delete survives a download and only replays as DELETE',
      () async {
    final queued = await queue();
    await storage.acknowledgeUpload(localId: queued.localId, serverId: 'tx-1');
    await storage.markTransactionForDeletion('tx-1');
    final writes = <String>[];
    final sync = service(MockClient((request) async {
      if (request.method != 'GET') {
        writes.add('${request.method} ${request.url.path}');
        return writes.length == 1
            ? http.Response('temporarily unavailable', 503)
            : http.Response('{"error":"not_found"}', 404);
      }
      if (request.url.path.endsWith('/accounts')) {
        return http.Response('{"accounts":[]}', 200);
      }
      return http.Response(
          jsonEncode({
            'transactions': writes.length == 1 ? [row] : []
          }),
          200);
    }));
    expect((await sync.performFullSync('token')).success, isFalse);
    expect((await storage.getPendingDeletes()).single.id, 'tx-1');
    expect((await sync.performFullSync('token')).success, isTrue);
    expect(writes, List.filled(2, 'DELETE /api/v1/transactions/tx-1'));
    expect(await storage.getTransactions(), isEmpty);
  });

  test('upgrading recovers failed local creates without inferring deletes',
      () async {
    final db = await DatabaseHelper.instance.database;
    for (final id in [null, 'acknowledged']) {
      await storage.saveTransaction(
          accountId: 'acct',
          name: 'Coffee',
          date: '2026-11-30',
          amount: '4.50',
          currency: 'USD',
          nature: 'expense',
          serverId: id,
          syncStatus: SyncStatus.failed);
    }
    await db.setVersion(4);
    await DatabaseHelper.instance.close();
    expect((await storage.getPendingTransactions()).single.id, isNull);
    expect(await storage.getPendingDeletes(), isEmpty);
    expect((await storage.getTransactionByServerId('acknowledged'))!.hasFailed,
        isTrue);
  });
}
