import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/services/connectivity_service.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/session_guard.dart';
import 'package:sure_mobile/services/sync_service.dart';

/// Local cache of server ids per account.
class _FakeStorage implements OfflineStorageService {
  final Map<String, Set<String>> idsByAccount = {
    'checking': {'rent'},
    'card': {'coffee'},
  };

  bool failReads = false;
  bool failDeletes = false;
  bool hasPending = false;
  int reads = 0;
  final readGates = <int, Completer<void>>{};
  final readStarted = <int, Completer<void>>{};

  @override
  Future<List<OfflineTransaction>> getTransactions({String? accountId}) async {
    if (failReads) throw StateError('disk error');
    final read = ++reads;
    final transactions = [
      for (final entry in idsByAccount.entries)
        if (accountId == null || entry.key == accountId)
          for (final id in entry.value)
            OfflineTransaction(
              id: id,
              localId: 'local_$id',
              accountId: entry.key,
              name: id,
              date: '2026-06-01',
              amount: r'$1.00',
              currency: 'USD',
              nature: 'expense',
              syncStatus: hasPending ? SyncStatus.pending : SyncStatus.synced,
            ),
    ];
    readStarted[read]?.complete();
    final gate = readGates[read];
    if (gate != null) await gate.future;
    return transactions;
  }

  @override
  Future<void> deleteTransactionByServerId(String serverId) async {
    if (failDeletes) throw StateError('write failed');
    for (final ids in idsByAccount.values) {
      ids.remove(serverId);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Adds [serverIds] to the cache when it succeeds; each call can be held
/// open.
class _FakeSync implements SyncService {
  _FakeSync(this.storage);

  final _FakeStorage storage;
  final List<Completer<void>> gates = [];
  Map<String, Set<String>> serverIds = {};
  bool succeed = true;
  int syncCalls = 0;
  int fullSyncCalls = 0;

  @override
  Future<SyncResult> performFullSync(String accessToken) async {
    fullSyncCalls++;
    return SyncResult(success: true);
  }

  @override
  void clearSessionData() {}

  @override
  Future<SyncResult> syncFromServer({
    required String accessToken,
    String? accountId,
  }) async {
    syncCalls++;
    if (gates.isNotEmpty) await gates.removeAt(0).future;
    if (!succeed) return SyncResult(success: false, error: 'offline');
    serverIds.forEach((account, ids) {
      if (accountId == null || account == accountId) {
        storage.idsByAccount.putIfAbsent(account, () => {}).addAll(ids);
      }
    });
    return SyncResult(success: true, syncedCount: 0);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Online extends ChangeNotifier implements ConnectivityService {
  bool online = true;

  void reconnect() {
    online = true;
    notifyListeners();
  }

  @override
  bool get isOnline => online;

  @override
  bool get isOffline => !online;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _FakeSync sync;
  late TransactionsProvider provider;
  late _Online connectivity;
  late _FakeStorage storage;
  late SessionGuard guard;

  Set<String> shownIds() =>
      provider.offlineTransactions.map((t) => t.id!).toSet();

  setUp(() {
    storage = _FakeStorage();
    sync = _FakeSync(storage);
    guard = SessionGuard();
    provider = TransactionsProvider(
      offlineStorage: storage,
      syncService: sync,
      sessionGuard: guard,
    )..setConnectivityService(connectivity = _Online());
  });

  test('a split refresh for one account keeps the all-accounts list', () async {
    await provider.fetchTransactions(accessToken: 't');
    expect(shownIds(), {'rent', 'coffee'});

    await provider.refreshAfterSplitChange(
      session: provider.sessionGeneration,
      accessToken: 't',
      accountId: 'card',
    );

    expect(shownIds(), {'rent', 'coffee'});
  });

  test('a slower single-account fetch cannot replace a newer all-accounts one',
      () async {
    final gate = Completer<void>();
    sync.gates.add(gate);
    final older = provider.fetchTransactions(
      accessToken: 't',
      accountId: 'card',
      forceSync: true,
    );
    await Future<void>.delayed(Duration.zero);

    await provider.fetchTransactions(accessToken: 't');
    expect(shownIds(), {'rent', 'coffee'});

    gate.complete();
    await older;

    expect(shownIds(), {'rent', 'coffee'});
    expect(provider.isLoading, isFalse);
  });

  test('a superseded sync still hands its new data to the current list',
      () async {
    sync.serverIds = {
      'card': {'refund'},
    };
    final gate = Completer<void>();
    sync.gates.add(gate);
    final pullToRefresh =
        provider.fetchTransactions(accessToken: 't', forceSync: true);
    await Future<void>.delayed(Duration.zero);

    // The screen is reopened and shows the cache before the sync lands.
    await provider.fetchTransactions(accessToken: 't');
    expect(shownIds(), {'rent', 'coffee'});

    gate.complete();
    await pullToRefresh;

    expect(shownIds(), {'rent', 'coffee', 'refund'});
  });

  test('an expired fetch neither publishes nor reloads the new session',
      () async {
    final postSyncRead = Completer<void>();
    final postSyncReadStarted = Completer<void>();
    storage.readGates[2] = postSyncRead;
    storage.readStarted[2] = postSyncReadStarted;
    final oldFetch = provider.fetchTransactions(
      accessToken: 'old',
      accountId: 'card',
      forceSync: true,
    );
    await postSyncReadStarted.future;

    guard.invalidate();
    storage.idsByAccount
      ..clear()
      ..['checking'] = {'new-session-row'};
    await provider.fetchTransactions(accessToken: 'new');
    expect(shownIds(), {'new-session-row'});
    final reads = storage.reads;

    postSyncRead.complete();
    await oldFetch;

    expect(shownIds(), {'new-session-row'});
    expect(storage.reads, reads);
  });

  test('a successful split refresh clears an earlier error', () async {
    await provider.fetchTransactions(accessToken: 't');
    sync.succeed = false;
    await provider.refreshAfterSplitChange(
      session: provider.sessionGeneration,
      accessToken: 't',
      accountId: 'card',
    );
    expect(provider.error, isNotNull);

    sync.succeed = true;
    await provider.refreshAfterSplitChange(
      session: provider.sessionGeneration,
      accessToken: 't',
      accountId: 'card',
    );

    expect(provider.error, isNull);
    expect(shownIds(), {'rent', 'coffee'});
  });

  test('a split refresh does not clear the error of a newer fetch', () async {
    final gate = Completer<void>();
    sync.gates.add(gate);
    final refresh = provider.refreshAfterSplitChange(
      session: provider.sessionGeneration,
      accessToken: 't',
      accountId: 'card',
    );
    await Future<void>.delayed(Duration.zero);

    // Meanwhile another account's fetch fails.
    sync.succeed = false;
    sync.gates.add(Completer<void>()..complete());
    await provider.fetchTransactions(
      accessToken: 't',
      accountId: 'checking',
      forceSync: true,
    );
    expect(provider.error, isNotNull);

    sync.succeed = true;
    gate.complete();
    await refresh;

    expect(provider.error, isNotNull);
    expect(shownIds(), {'rent'});
  });

  test(
    'a split refresh that lands after a newer fetch still shows its rows',
    () async {
      sync.serverIds = {
        'card': {'split_child'},
      };
      final gate = Completer<void>();
      sync.gates.add(gate);
      final refresh = provider.refreshAfterSplitChange(
        session: provider.sessionGeneration,
        accessToken: 't',
        accountId: 'card',
      );
      await Future<void>.delayed(Duration.zero);

    // The screen is reopened offline and shows the cache.
    connectivity.online = false;
    await provider.fetchTransactions(accessToken: 't');
    expect(shownIds(), {'rent', 'coffee'});

    gate.complete();
    await refresh;

    expect(shownIds(), {'rent', 'coffee', 'split_child'});
  });

  test('a split refresh keeps an earlier error if its reload fails', () async {
    await provider.fetchTransactions(accessToken: 't');
    sync.succeed = false;
    await provider.refreshAfterSplitChange(
      session: provider.sessionGeneration,
      accessToken: 't',
      accountId: 'card',
    );
    expect(provider.error, isNotNull);

    sync.succeed = true;
    storage.failReads = true;
    await provider.refreshAfterSplitChange(
      session: provider.sessionGeneration,
      accessToken: 't',
      accountId: 'card',
    );

    expect(provider.error, isNotNull);
  });

  test(
    'a split completed under an old session does not trigger a refresh',
    () async {
      final session = provider.sessionGeneration;
      guard.invalidate();
      await provider.refreshAfterSplitChange(
        accessToken: 'old',
        accountId: 'card',
        session: session,
        removedChildIds: ['coffee'],
      );

      expect(sync.syncCalls, 0);
      await provider.fetchTransactions(accessToken: 'new');
      expect(shownIds(), contains('coffee'));
    },
  );

  test('memory-only invalidation retains split deletions for retry', () async {
    storage.failDeletes = true;
    await provider.refreshAfterSplitChange(
      accessToken: 't',
      accountId: 'card',
      session: provider.sessionGeneration,
      removedChildIds: ['coffee'],
    );
    expect(storage.idsByAccount['card'], contains('coffee'));

    guard.invalidate();
    provider.clearSessionMemory();
    storage.failDeletes = false;
    await provider.fetchTransactions(accessToken: 't');
    expect(shownIds(), isNot(contains('coffee')));
  });

  test('reconnect cannot use the cached token of an invalidated session', () async {
    connectivity.online = false;
    storage.hasPending = true;
    await provider.fetchTransactions(accessToken: 'old');
    expect(provider.hasPendingTransactions, isTrue);

    // Secure and SQLite cleanup have not started yet.
    guard.invalidate();
    connectivity.reconnect();
    await Future<void>.delayed(Duration.zero);
    expect(sync.fullSyncCalls, 0);
  });

  test('completed split deletions survive expiry but not a cache switch', () async {
    final epoch = provider.cacheEpoch;
    guard.invalidate();
    provider.clearSessionMemory();
    provider.recordSplitRemovals(epoch, ['coffee']);
    await provider.fetchTransactions(accessToken: 'same-owner');
    expect(shownIds(), isNot(contains('coffee')));
    expect(sync.syncCalls, 0);

    provider.clearOfflineSessionState();
    provider.recordSplitRemovals(epoch, ['rent']);
    await provider.fetchTransactions(accessToken: 'new-owner');
    expect(shownIds(), contains('rent'));
  });

}
