import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/services/connectivity_service.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/sync_service.dart';

/// Local cache of server ids per account.
class _FakeStorage implements OfflineStorageService {
  final Map<String, Set<String>> idsByAccount = {
    'checking': {'rent'},
    'card': {'coffee'},
  };

  bool failReads = false;

  @override
  Future<List<OfflineTransaction>> getTransactions({String? accountId}) async {
    if (failReads) throw StateError('disk error');
    return [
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
              syncStatus: SyncStatus.synced,
            ),
    ];
  }

  @override
  Future<void> deleteTransactionByServerId(String serverId) async {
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

  @override
  Future<SyncResult> syncFromServer({
    required String accessToken,
    String? accountId,
  }) async {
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

  Set<String> shownIds() =>
      provider.offlineTransactions.map((t) => t.id!).toSet();

  setUp(() {
    storage = _FakeStorage();
    sync = _FakeSync(storage);
    provider = TransactionsProvider(
      offlineStorage: storage,
      syncService: sync,
    )..setConnectivityService(connectivity = _Online());
  });

  test('a split refresh for one account keeps the all-accounts list', () async {
    await provider.fetchTransactions(accessToken: 't');
    expect(shownIds(), {'rent', 'coffee'});

    await provider.refreshAfterSplitChange(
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

  test('a successful split refresh clears an earlier error', () async {
    await provider.fetchTransactions(accessToken: 't');
    sync.succeed = false;
    await provider.refreshAfterSplitChange(accessToken: 't', accountId: 'card');
    expect(provider.error, isNotNull);

    sync.succeed = true;
    await provider.refreshAfterSplitChange(accessToken: 't', accountId: 'card');

    expect(provider.error, isNull);
    expect(shownIds(), {'rent', 'coffee'});
  });

  test('a split refresh does not clear the error of a newer fetch', () async {
    final gate = Completer<void>();
    sync.gates.add(gate);
    final refresh =
        provider.refreshAfterSplitChange(accessToken: 't', accountId: 'card');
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

  test('a split refresh that lands after a newer fetch still shows its rows',
      () async {
    sync.serverIds = {
      'card': {'split_child'},
    };
    final gate = Completer<void>();
    sync.gates.add(gate);
    final refresh =
        provider.refreshAfterSplitChange(accessToken: 't', accountId: 'card');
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
    await provider.refreshAfterSplitChange(accessToken: 't', accountId: 'card');
    expect(provider.error, isNotNull);

    sync.succeed = true;
    storage.failReads = true;
    await provider.refreshAfterSplitChange(accessToken: 't', accountId: 'card');

    expect(provider.error, isNotNull);
  });

  group('loadAccountTransactions', () {
    Set<String> idsOf(List<dynamic>? transactions) =>
        {for (final t in transactions!) t.id as String};

    test('returns the account snapshot without touching the shared scope',
        () async {
      await provider.fetchTransactions(accessToken: 't');
      expect(shownIds(), {'rent', 'coffee'});

      final result = await provider.loadAccountTransactions(
        accessToken: 't',
        accountId: 'card',
      );

      expect(idsOf(result), {'coffee'});
      // The all-accounts list other destinations show is left alone.
      expect(shownIds(), {'rent', 'coffee'});
      expect(provider.currentAccountId, isNull);
    });

    test('a failed sync returns the account snapshot, not the shared list',
        () async {
      await provider.fetchTransactions(accessToken: 't');
      sync.succeed = false;

      final result = await provider.loadAccountTransactions(
        accessToken: 't',
        accountId: 'card',
        forceSync: true,
      );

      expect(idsOf(result), {'coffee'});
      expect(shownIds(), {'rent', 'coffee'});
    });

    test('a read failure returns null rather than an empty snapshot', () async {
      storage.failReads = true;

      final result = await provider.loadAccountTransactions(
        accessToken: 't',
        accountId: 'card',
      );

      expect(result, isNull);
    });

    test('a delayed account load never narrows the shared all-accounts scope',
        () async {
      await provider.fetchTransactions(accessToken: 't');
      final gate = Completer<void>();
      sync.gates.add(gate);
      final pending = provider.loadAccountTransactions(
        accessToken: 't',
        accountId: 'card',
        forceSync: true,
      );
      await Future<void>.delayed(Duration.zero);

      expect(shownIds(), {'rent', 'coffee'});

      gate.complete();
      await pending;

      expect(shownIds(), {'rent', 'coffee'});
      expect(provider.currentAccountId, isNull);
    });

    test('a forced sync returns the newly synced rows', () async {
      sync.serverIds = {
        'card': {'refund'},
      };

      final result = await provider.loadAccountTransactions(
        accessToken: 't',
        accountId: 'card',
        forceSync: true,
      );

      expect(idsOf(result), {'coffee', 'refund'});
    });
  });
}
