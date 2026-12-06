import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/services/connectivity_service.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/sync_service.dart';
import 'package:sure_mobile/services/widget_bridge_service.dart';

/// One transaction waiting to be uploaded.
class _PendingStorage implements OfflineStorageService {
  @override
  Future<List<OfflineTransaction>> getTransactions({String? accountId}) async =>
      [
        OfflineTransaction(
          localId: 'local_1',
          accountId: 'acct',
          name: 'Coffee',
          date: '2026-06-01',
          amount: r'$3.00',
          currency: 'USD',
          nature: 'expense',
          syncStatus: SyncStatus.pending,
        ),
      ];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Records each full sync's token and epoch.
class _RecordingSync implements SyncService {
  final List<(String, int?)> fullSyncs = [];

  @override
  Future<SyncResult> performFullSync(String accessToken,
      {int? sinceEpoch}) async {
    fullSyncs.add((accessToken, sinceEpoch));
    return SyncResult(success: true);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Connectivity extends ChangeNotifier implements ConnectivityService {
  bool online = false;

  @override
  bool get isOnline => online;

  @override
  bool get isOffline => !online;

  void goOnline() {
    online = true;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _RecordingSync sync;
  late _Connectivity connectivity;
  late TransactionsProvider provider;

  setUp(() async {
    sync = _RecordingSync();
    connectivity = _Connectivity();
    provider = TransactionsProvider(
      offlineStorage: _PendingStorage(),
      syncService: sync,
    )..setConnectivityService(connectivity);
    // Offline, so this only loads the pending transaction and keeps the token.
    await provider.fetchTransactions(accessToken: 'token_a');
    expect(provider.hasPendingTransactions, isTrue);
  });

  test('reconnecting syncs pending transactions with the stored token and epoch',
      () async {
    final epoch = WidgetBridgeService.instance.epoch;

    connectivity.goOnline();
    await Future<void>.delayed(Duration.zero);

    expect(sync.fullSyncs, [('token_a', epoch)]);
  });

  test('a token stored before a logout is not used when the device reconnects',
      () async {
    WidgetBridgeService.instance.debugAdvanceEpoch(); // logout

    connectivity.goOnline();
    await Future<void>.delayed(Duration.zero);

    expect(sync.fullSyncs, isEmpty);
  });
}
