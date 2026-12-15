import 'dart:async';

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/services/connectivity_service.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/sync_service.dart';
import 'package:sure_mobile/services/transactions_service.dart';

/// A cache that always holds one synced transaction.
class _CachedStorage implements OfflineStorageService {
  @override
  Future<List<OfflineTransaction>> getTransactions({String? accountId}) async => [
        OfflineTransaction(
          id: 'tx_1',
          localId: 'local_tx_1',
          accountId: accountId ?? 'acct_1',
          name: 'Coffee',
          date: '2026-06-01',
          amount: r'$1.00',
          currency: 'USD',
          nature: 'expense',
          syncStatus: SyncStatus.synced,
        ),
      ];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A cache of [rows] that a sync can change, as the real one does.
class _MutableStorage implements OfflineStorageService {
  _MutableStorage(this.rows);

  List<OfflineTransaction> rows;
  final List<String> deletedIds = [];

  @override
  Future<List<OfflineTransaction>> getTransactions({String? accountId}) async => List.of(rows);

  @override
  Future<OfflineTransaction?> getTransactionByServerId(String serverId) async {
    for (final row in rows) {
      if (row.id == serverId) return row;
    }
    return null;
  }

  @override
  Future<void> upsertTransactionFromServer(Transaction transaction, {String? accountId}) async {
    if (rows.any((row) => row.id == transaction.id)) return updateTransactionFromServer(transaction);
    rows = [
      ...rows,
      OfflineTransaction.fromTransaction(transaction, localId: 'local_${transaction.id}', syncStatus: SyncStatus.synced),
    ];
  }

  @override
  Future<void> updateTransactionFromServer(Transaction transaction) async {
    rows = [
      for (final row in rows)
        if (row.id == transaction.id) row.mergeServerTransaction(transaction, accountId: row.accountId) else row,
    ];
  }

  @override
  Future<void> deleteTransactionByServerId(String serverId) async {
    deletedIds.add(serverId);
    rows = rows.where((row) => row.id != serverId).toList();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

OfflineTransaction _receiptRow(String id, Map<String, dynamic> receipt) => OfflineTransaction(
      id: id,
      localId: 'local_$id',
      accountId: 'acct_1',
      name: id,
      date: '2026-06-01',
      amount: r'$10.00',
      currency: 'USD',
      nature: 'expense',
      receipt: TransactionReceipt.fromJson(receipt),
      syncStatus: SyncStatus.synced,
    );

class _CountingSync implements SyncService {
  final List<String?> syncedAccounts = [];

  /// When set, the next sync waits for it before answering with its result.
  Completer<SyncResult>? pending;

  /// When set, the next sync throws it.
  Object? failure;

  /// Runs at each sync, standing in for what the server's answer writes.
  void Function()? onSync;

  @override
  Future<SyncResult> syncFromServer({required String accessToken, String? accountId}) async {
    syncedAccounts.add(accountId);
    onSync?.call();
    final failure = this.failure;
    if (failure != null) {
      this.failure = null;
      throw failure;
    }
    final pending = this.pending;
    if (pending != null) {
      this.pending = null;
      return pending.future;
    }
    return SyncResult(success: true, syncedCount: 0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Online extends ChangeNotifier implements ConnectivityService {
  @override
  bool get isOnline => true;

  @override
  bool get isOffline => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _CountingSync sync;
  late TransactionsProvider provider;

  setUp(() {
    sync = _CountingSync();
    provider = TransactionsProvider(offlineStorage: _CachedStorage(), syncService: sync)
      ..setConnectivityService(_Online());
  });

  test('a cached account is read from the cache without syncing', () async {
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1');

    expect(sync.syncedAccounts, isEmpty);
  });

  test('a stale account syncs on its next fetch, once', () async {
    provider.markAccountStale('acct_2');

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1');
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_2');
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_2');

    expect(sync.syncedAccounts, ['acct_2']);
  });

  test('a receipt uploaded during a sync keeps the account stale', () async {
    final firstSync = sync.pending = Completer<SyncResult>();
    final running = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);
    await Future<void>.delayed(Duration.zero);
    expect(sync.syncedAccounts, ['acct_1']);

    provider.markAccountStale('acct_1');
    firstSync.complete(SyncResult(success: true, syncedCount: 0));
    await running;

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1');
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1');

    expect(sync.syncedAccounts, ['acct_1', 'acct_1']);
  });

  test('a background fetch syncs without the loading state', () async {
    final loadingStates = <bool>[];
    provider.addListener(() => loadingStates.add(provider.isLoading));

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);

    expect(sync.syncedAccounts, ['acct_1']);
    expect(loadingStates, isNotEmpty);
    expect(loadingStates, everyElement(isFalse));
  });

  test('a foreground fetch ends loading after another account was opened', () async {
    final firstSync = sync.pending = Completer<SyncResult>();
    final foreground = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);
    await Future<void>.delayed(Duration.zero);

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_2', forceSync: true, background: true);
    expect(provider.isLoading, isTrue);

    firstSync.complete(SyncResult(success: true, syncedCount: 0));
    await foreground;

    expect(provider.isLoading, isFalse);
  });

  test('loading lasts until the last foreground fetch ends', () async {
    final firstSync = sync.pending = Completer<SyncResult>();
    final first = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);
    await Future<void>.delayed(Duration.zero);
    final secondSync = sync.pending = Completer<SyncResult>();
    final second = provider.fetchTransactions(accessToken: 't', accountId: 'acct_2', forceSync: true);
    await Future<void>.delayed(Duration.zero);

    firstSync.complete(SyncResult(success: true, syncedCount: 0));
    await first;
    expect(provider.isLoading, isTrue);

    secondSync.complete(SyncResult(success: true, syncedCount: 0));
    await second;
    expect(provider.isLoading, isFalse);
  });

  test('a failed background fetch keeps the cached rows without an error', () async {
    sync.pending = Completer<SyncResult>()..complete(SyncResult(success: false, error: 'Server error'));
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);

    expect(provider.error, isNull);
    expect(provider.transactions, hasLength(1));

    sync.failure = StateError('offline');
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);

    expect(provider.error, isNull);
    expect(provider.transactions, hasLength(1));
  });

  test('a failed foreground fetch reports the error', () async {
    sync.pending = Completer<SyncResult>()..complete(SyncResult(success: false, error: 'Server error'));
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);

    expect(provider.error, 'Server error');
  });

  test("a failed fetch for an account the user left doesn't report on the current one", () async {
    final failedSync = sync.pending = Completer<SyncResult>();
    final left = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);
    await Future<void>.delayed(Duration.zero);

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_2');
    failedSync.complete(SyncResult(success: false, error: 'Server error'));
    await left;

    expect(provider.error, isNull);

    final throwingSync = sync.pending = Completer<SyncResult>();
    final leftAgain = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);
    await Future<void>.delayed(Duration.zero);

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_2');
    throwingSync.completeError(StateError('offline'));
    await leftAgain;

    expect(provider.error, isNull);
  });

  test('a foreground fetch shows the loading state until it ends', () async {
    final loadingStates = <bool>[];
    provider.addListener(() => loadingStates.add(provider.isLoading));

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);

    expect(loadingStates.first, isTrue);
    expect(provider.isLoading, isFalse);
  });

  test('a sync drops a receipt placeholder the server merged into a bank transaction', () async {
    final placeholder = _receiptRow('tx_placeholder', {'scan_id': 'scan_1', 'status': 'processing'});
    final storage = _MutableStorage([placeholder]);
    provider = TransactionsProvider(offlineStorage: storage, syncService: sync)..setConnectivityService(_Online());
    sync.onSync = () => storage.rows = [
          placeholder,
          _receiptRow('tx_bank', {'scan_id': 'scan_1', 'status': 'completed'}),
        ];

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);

    expect(storage.deletedIds, ['tx_placeholder']);
    expect(provider.transactions.map((t) => t.id), ['tx_bank']);
  });

  test('a sync keeps a receipt placeholder still being read', () async {
    final storage = _MutableStorage([
      _receiptRow('tx_placeholder', {'scan_id': 'scan_1', 'status': 'processing'}),
      _receiptRow('tx_other', {'scan_id': 'scan_2', 'status': 'completed'}),
    ]);
    provider = TransactionsProvider(offlineStorage: storage, syncService: sync)..setConnectivityService(_Online());

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);

    expect(storage.deletedIds, isEmpty);
    expect(provider.transactions, hasLength(2));
  });

  TransactionsProvider editingProvider(_MutableStorage storage) => TransactionsProvider(
        offlineStorage: storage,
        syncService: sync,
        transactionsService: TransactionsService(
          client: MockClient((_) async => http.Response(
                jsonEncode({
                  'id': 'tx_1',
                  'name': 'Edited',
                  'notes': 'For the office',
                  'date': '2026-06-01',
                  'amount': r'$10.00',
                  'currency': 'USD',
                  'classification': 'expense',
                  'account': {'id': 'acct_1'},
                  'receipt': {'scan_id': 'scan_1', 'status': 'processing'},
                }),
                200,
              )),
        ),
      )..setConnectivityService(_Online());

  test('an edit saved during a sync survives the older rows that sync writes', () async {
    final storage = _MutableStorage([_receiptRow('tx_1', {'scan_id': 'scan_1', 'status': 'processing'})]);
    provider = editingProvider(storage);
    final poll = sync.pending = Completer<SyncResult>();
    final polling = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);
    await Future<void>.delayed(Duration.zero);

    final saved = await provider.updateTransaction(
        accessToken: 't', transaction: storage.rows.single, name: 'Edited', tagIds: const []);
    expect(saved, isTrue);
    // The poll fetched before the save and writes that older row when it ends.
    storage.rows = [_receiptRow('tx_1', {'scan_id': 'scan_1', 'status': 'processing'})];
    poll.complete(SyncResult(success: true, syncedCount: 1));
    await polling;

    expect(provider.transactions.single.name, 'Edited');

    // Once no sync runs, a later sync's rows win again.
    sync.onSync = () => storage.rows = [_receiptRow('tx_1', {'scan_id': 'scan_1', 'status': 'completed'})];
    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);

    expect(provider.transactions.single.receiptProcessing, isFalse);
  });

  test("an edit saved during a sync keeps the receipt that sync read", () async {
    final storage = _MutableStorage([_receiptRow('tx_1', {'scan_id': 'scan_1', 'status': 'processing'})]);
    provider = editingProvider(storage);
    final poll = sync.pending = Completer<SyncResult>();
    final polling = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);
    await Future<void>.delayed(Duration.zero);

    final saved = await provider.updateTransaction(
        accessToken: 't', transaction: storage.rows.single, name: 'Edited', notes: 'For the office', tagIds: const []);
    expect(saved, isTrue);
    // The poll read the receipt after the save's answer was made.
    storage.rows = [_receiptRow('tx_1', {'scan_id': 'scan_1', 'status': 'completed'})];
    poll.complete(SyncResult(success: true, syncedCount: 1));
    await polling;

    final row = provider.transactions.single;
    expect(row.name, 'Edited');
    expect(row.notes, 'For the office');
    expect(row.receiptStatus, 'completed');
  });

  test('a transaction deleted after an edit during a sync stays deleted', () async {
    final storage = _MutableStorage([_receiptRow('tx_1', {'scan_id': 'scan_1', 'status': 'processing'})]);
    provider = editingProvider(storage);
    final poll = sync.pending = Completer<SyncResult>();
    final polling = provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);
    await Future<void>.delayed(Duration.zero);

    expect(
        await provider.updateTransaction(
            accessToken: 't', transaction: storage.rows.single, name: 'Edited', tagIds: const []),
        isTrue);
    expect(await provider.deleteTransaction(accessToken: 't', transactionId: 'tx_1'), isTrue);
    poll.complete(SyncResult(success: true, syncedCount: 0));
    await polling;

    expect(storage.rows, isEmpty);
    expect(provider.transactions, isEmpty);
  });
}
