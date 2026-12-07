import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/services/connectivity_service.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/sync_service.dart';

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

class _CountingSync implements SyncService {
  final List<String?> syncedAccounts = [];

  @override
  Future<SyncResult> syncFromServer({required String accessToken, String? accountId}) async {
    syncedAccounts.add(accountId);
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

  test('a background fetch syncs without the loading state', () async {
    final loadingStates = <bool>[];
    provider.addListener(() => loadingStates.add(provider.isLoading));

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true, background: true);

    expect(sync.syncedAccounts, ['acct_1']);
    expect(loadingStates, isNotEmpty);
    expect(loadingStates, everyElement(isFalse));
  });

  test('a foreground fetch shows the loading state until it ends', () async {
    final loadingStates = <bool>[];
    provider.addListener(() => loadingStates.add(provider.isLoading));

    await provider.fetchTransactions(accessToken: 't', accountId: 'acct_1', forceSync: true);

    expect(loadingStates.first, isTrue);
    expect(provider.isLoading, isFalse);
  });
}
