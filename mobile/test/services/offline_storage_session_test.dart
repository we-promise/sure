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
}
