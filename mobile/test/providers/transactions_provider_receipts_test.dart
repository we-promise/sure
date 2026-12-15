import 'dart:async';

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

  /// When set, the next sync waits for it before answering with its result.
  Completer<SyncResult>? pending;

  /// When set, the next sync throws it.
  Object? failure;

  @override
  Future<SyncResult> syncFromServer({required String accessToken, String? accountId}) async {
    syncedAccounts.add(accountId);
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
}
