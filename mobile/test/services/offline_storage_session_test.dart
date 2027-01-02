import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' hide Transaction;
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/services/database_helper.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/session_guard.dart';

/// Storage that holds the lookup of one server transaction open, so the session
/// can end between looking a row up and writing it.
class _GatedLookupStorage extends OfflineStorageService {
  _GatedLookupStorage(this.gatedId);

  final String gatedId;
  final lookupStarted = Completer<void>();
  final releaseLookup = Completer<void>();

  @override
  Future<OfflineTransaction?> getTransactionByServerId(String serverId) async {
    final existing = await super.getTransactionByServerId(serverId);
    if (serverId == gatedId) {
      lookupStarted.complete();
      await releaseLookup.future;
    }
    return existing;
  }
}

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

  // Cover the first row, and a later one after earlier rows were written.
  for (final row in [0, 3]) {
    test('a lookup of row $row that outlives logout writes nothing', () async {
      final guard = SessionGuard();
      final session = guard.current;
      final gated = _GatedLookupStorage('tx-$row');

      final sync = gated.syncTransactionsFromServer(
        rows,
        shouldContinue: () => guard.isCurrent(session),
      );
      await gated.lookupStarted.future;
      expect(await storage.getTransactions(), hasLength(row));

      // Logout finishes clearing while the lookup is still pending.
      guard.invalidate();
      await storage.clearAllData();
      gated.releaseLookup.complete();
      await sync;

      expect(await storage.getTransactions(), isEmpty);
    });
  }

  test('a sync whose session stays current stores every row', () async {
    await storage.syncTransactionsFromServer(rows, shouldContinue: () => true);
    expect(await storage.getTransactions(), hasLength(rows.length));
  });

  Future<void> insertLocal(String id, SyncStatus status) async {
    await DatabaseHelper.instance.insertTransaction(OfflineTransaction(
      id: status == SyncStatus.pendingDelete ? 'server-$id' : null,
      localId: id,
      accountId: 'acct',
      name: id,
      date: '2026-11-30',
      amount: '4.50',
      currency: 'USD',
      nature: 'expense',
      syncStatus: status,
    ).toDatabaseMap());
  }

  test('upgrade quarantines unsynced rows with no recorded owner', () async {
    await insertLocal('purchase', SyncStatus.pending);
    await insertLocal('delete', SyncStatus.pendingDelete);
    await insertLocal('cached', SyncStatus.synced);
    final v6 = await DatabaseHelper.instance.database;
    await v6.execute('DROP TABLE retained_transactions');
    await v6.setVersion(6);
    await DatabaseHelper.instance.close();

    await storage.clearSessionCache(null, discard: false);
    await storage.restorePendingTransactions('owner-b');
    expect(await storage.getTransactions(), isEmpty);
    final upgraded = await DatabaseHelper.instance.database;
    expect(await upgraded.query('retained_transactions'), hasLength(2));
  });

  test('only the original owner restores work retained during sign-out', () async {
    await insertLocal('purchase', SyncStatus.pending);
    await insertLocal('delete', SyncStatus.pendingDelete);
    await storage.clearSessionCache('owner-a', discard: false);
    await storage.restorePendingTransactions('owner-b');
    expect(await storage.getTransactions(), isEmpty);

    await DatabaseHelper.instance.close();
    await storage.restorePendingTransactions('owner-a');
    expect((await storage.getTransactions()).map((row) => row.localId),
        unorderedEquals(['purchase', 'delete']));
    await storage.clearSessionCache('owner-a', discard: true);
    await storage.restorePendingTransactions('owner-a');
    expect(await storage.getTransactions(), isEmpty);
  });

}
