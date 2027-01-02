import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/services/offline_storage_service.dart';
import 'package:sure_mobile/services/session_guard.dart';
import 'package:sure_mobile/services/sync_service.dart';

/// Offline storage whose pending-transaction reads can be held open, so a sync
/// can be parked mid-flight while the session changes underneath it.
class _GatedStorage implements OfflineStorageService {
  final List<Completer<void>> gates = [];
  int reads = 0;

  @override
  Future<List<OfflineTransaction>> getPendingTransactions() async {
    final gate = gates[reads++];
    await gate.future;
    // No pending work: the sync completes as soon as its gate opens.
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
      'a sync that spans a session change neither blocks the new session nor '
      'releases its lock', () async {
    final guard = SessionGuard();
    final storage = _GatedStorage();
    final staleGate = Completer<void>();
    final freshGate = Completer<void>();
    storage.gates.addAll([staleGate, freshGate]);
    final service = SyncService(offlineStorage: storage, sessionGuard: guard);

    // The original session acquires the lock and parks inside the storage read.
    final stale = service.syncPendingTransactions('token-a');
    await Future<void>.delayed(Duration.zero);
    expect(service.isSyncing, isTrue);

    // A logout/invalidation advances the session. The stale lock is no longer
    // current, so the new session must not see a sync "already in progress".
    guard.invalidate();
    expect(service.isSyncing, isFalse);

    // The new session acquires the lock while the stale sync is still in flight.
    final fresh = service.syncPendingTransactions('token-b');
    await Future<void>.delayed(Duration.zero);
    expect(service.isSyncing, isTrue);

    // The stale sync now finishes last. It must not clear the lock the new
    // session owns.
    staleGate.complete();
    await stale;
    expect(service.isSyncing, isTrue);

    // The new session finishes and releases its own lock.
    freshGate.complete();
    await fresh;
    expect(service.isSyncing, isFalse);
  });
}
