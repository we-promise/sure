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

  @override
  Future<List<OfflineTransaction>> getTransactions({String? accountId}) async =>
      [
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

  @override
  Future<void> deleteTransactionByServerId(String serverId) async {
    for (final ids in idsByAccount.values) {
      ids.remove(serverId);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Succeeds without changing the cache; each call can be held open.
class _FakeSync implements SyncService {
  final List<Completer<void>> gates = [];

  @override
  Future<SyncResult> syncFromServer({
    required String accessToken,
    String? accountId,
  }) async {
    if (gates.isNotEmpty) await gates.removeAt(0).future;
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
  late _FakeSync sync;
  late TransactionsProvider provider;

  Set<String> shownIds() =>
      provider.offlineTransactions.map((t) => t.id!).toSet();

  setUp(() {
    sync = _FakeSync();
    provider = TransactionsProvider(
      offlineStorage: _FakeStorage(),
      syncService: sync,
    )..setConnectivityService(_Online());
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
}
