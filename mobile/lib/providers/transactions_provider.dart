import 'dart:collection';
import 'package:flutter/foundation.dart';
import '../models/transaction.dart';
import '../models/offline_transaction.dart';
import '../services/transactions_service.dart';
import '../services/offline_storage_service.dart';
import '../services/sync_service.dart';
import '../services/connectivity_service.dart';
import '../services/log_service.dart';
import '../services/session_guard.dart';

class TransactionsProvider with ChangeNotifier {
  TransactionsProvider({
    OfflineStorageService? offlineStorage,
    SyncService? syncService,
    SessionGuard? sessionGuard,
  }) : this._(
          offlineStorage ?? OfflineStorageService(),
          sessionGuard ?? SessionGuard(),
          syncService,
        );

  TransactionsProvider._(
    OfflineStorageService offlineStorage,
    SessionGuard sessionGuard,
    SyncService? syncService,
  )   : _offlineStorage = offlineStorage,
        _sessionGuard = sessionGuard,
        _syncService = syncService ?? SyncService(sessionGuard: sessionGuard);

  final TransactionsService _transactionsService = TransactionsService();
  final OfflineStorageService _offlineStorage;
  final SyncService _syncService;
  final SessionGuard _sessionGuard;
  final LogService _log = LogService.instance;

  List<OfflineTransaction> _transactions = [];
  bool _isLoading = false;
  String? _error;
  ConnectivityService? _connectivityService;
  String? _lastAccessToken;
  int? _accessTokenSession;
  int _cacheEpoch = 0;
  String? _currentAccountId; // Track current account for filtering

  /// Bumped by every [fetchTransactions] call. Only the latest fetch publishes
  /// its list, so a slower fetch for another scope cannot replace it.
  int _fetchGeneration = 0;
  bool _isAutoSyncing = false;
  bool _isListenerAttached = false;
  bool _isDisposed = false;

  /// Split children the server destroyed (by a split replace or unsplit) in
  /// this session. Account sync only upserts and a sync that started before
  /// the split change can still return them, so they are dropped again after
  /// every sync. Server ids are never reused, so keeping them is safe.
  final Set<String> _destroyedSplitChildIds = {};

  /// Accounts whose post-split refresh has not completed (offline or failed);
  /// the next fetch for them syncs even when not forced.
  final Set<String> _accountsNeedingResync = {};

  /// Tail of the post-split refresh chain, so refreshes run one at a time.
  Future<void> _splitRefreshTail = Future<void>.value();

  List<Transaction> get transactions =>
      UnmodifiableListView(_transactions.map((t) => t.toTransaction()));

  List<OfflineTransaction> get offlineTransactions =>
      UnmodifiableListView(_transactions);

  bool get isLoading => _isLoading;
  String? get error => _error;
  bool get hasPendingTransactions => _transactions.any((t) =>
      t.syncStatus == SyncStatus.pending ||
      t.syncStatus == SyncStatus.pendingDelete);
  int get pendingCount => _transactions
      .where((t) =>
          t.syncStatus == SyncStatus.pending ||
          t.syncStatus == SyncStatus.pendingDelete)
      .length;

  SyncService get syncService => _syncService;

  void setConnectivityService(ConnectivityService service) {
    _connectivityService = service;
    if (!_isListenerAttached) {
      _connectivityService?.addListener(_onConnectivityChanged);
      _isListenerAttached = true;
    }
  }

  void _onConnectivityChanged() {
    if (_isDisposed) return;

    // Auto-sync when connectivity is restored
    if (_connectivityService?.isOnline == true &&
        hasPendingTransactions &&
        _lastAccessToken != null &&
        _accessTokenSession == _sessionGuard.current &&
        !_isAutoSyncing) {
      _log.info('TransactionsProvider',
          'Connectivity restored, auto-syncing $pendingCount pending transactions');
      _isAutoSyncing = true;
      // Capture the session that owns this auto-sync so its completion only
      // clears the flag if that same session still holds it; a logout that
      // reset the flag (and a newer session's auto-sync) must not be clobbered.
      final session = _sessionGuard.current;

      // Fire and forget - we don't await to avoid blocking connectivity listener
      // Use callbacks to handle completion and errors asynchronously
      syncTransactions(accessToken: _lastAccessToken!).then((_) {
        if (!_isDisposed) {
          _log.info('TransactionsProvider', 'Auto-sync completed successfully');
        }
      }).catchError((e) {
        if (!_isDisposed) {
          _log.error(
            'TransactionsProvider',
            'Auto-sync failed with ${e.runtimeType}',
          );
        }
      }).whenComplete(() {
        if (!_isDisposed && _sessionGuard.isCurrent(session)) {
          _isAutoSyncing = false;
        }
      });
    }
  }

  // Helper to check if object is still valid
  bool get mounted => !_isDisposed;

  /// Fetch transactions (offline-first approach)
  Future<void> fetchTransactions({
    required String accessToken,
    String? accountId,
    bool forceSync = false,
  }) async {
    final session = _sessionGuard.current;
    _lastAccessToken = accessToken;
    _accessTokenSession = _sessionGuard.current;
    _currentAccountId = accountId; // Track current account
    final generation = ++_fetchGeneration;
    bool isCurrent() =>
        !_isDisposed &&
        _sessionGuard.isCurrent(session) &&
        generation == _fetchGeneration;
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      if (_destroyedSplitChildIds.isNotEmpty) {
        await _dropDestroyedSplitChildren(session);
        if (!isCurrent()) return;
      }
      // Always load from local storage first
      final localTransactions = await _offlineStorage.getTransactions(
        accountId: accountId,
      );
      if (!isCurrent()) return;

      _log.debug(
        'TransactionsProvider',
        'Loaded ${localTransactions.length} transactions from local storage${accountId != null ? " with account filter" : ""}',
      );

      _transactions = localTransactions;
      notifyListeners();
      if (!isCurrent()) return;

      // If online and force sync, or if local storage is empty, sync from server
      final isOnline = _connectivityService?.isOnline ?? true;
      _log.debug('TransactionsProvider',
          'Online: $isOnline, ForceSync: $forceSync, LocalEmpty: ${localTransactions.isEmpty}');

      final needsResync = accountId == null
          ? _accountsNeedingResync.isNotEmpty
          : _accountsNeedingResync.contains(accountId);
      if (isOnline && (forceSync || needsResync || localTransactions.isEmpty)) {
        _log.debug(
          'TransactionsProvider',
          'Syncing transactions from server${accountId != null ? " with account filter" : ""}',
        );
        final result = await _syncService.syncFromServer(
          accessToken: accessToken,
          accountId: accountId,
        );
        if (!_sessionGuard.isCurrent(session)) return;

        if (result.success) {
          _log.info('TransactionsProvider',
              'Sync successful, synced ${result.syncedCount} transactions');
          await _dropDestroyedSplitChildren(session);
          if (!_sessionGuard.isCurrent(session)) return;
          if (accountId == null) {
            _accountsNeedingResync.clear();
          } else {
            _accountsNeedingResync.remove(accountId);
          }
          // Reload from local storage after sync
          final updatedTransactions = await _offlineStorage.getTransactions(
            accountId: accountId,
          );
          if (_isDisposed || !_sessionGuard.isCurrent(session)) return;
          if (generation != _fetchGeneration) {
            // A newer fetch already published its list; give it the synced
            // data without publishing this fetch's scope.
            await _reloadCurrentScope(session);
            return;
          }
          _log.debug('TransactionsProvider',
              'After sync, loaded ${updatedTransactions.length} transactions from local storage');
          _transactions = updatedTransactions;
          _error = null;
        } else if (isCurrent()) {
          _log.error('TransactionsProvider', 'Sync failed: ${result.error}');
          _error = result.error;
        }
      }
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return;
      _log.error(
        'TransactionsProvider',
        'fetchTransactions failed with ${e.runtimeType}',
      );
      if (isCurrent()) _error = 'Something went wrong. Please try again.';
    } finally {
      if (isCurrent()) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  /// Republishes the list for the scope the screen currently shows. Every
  /// scope change goes through [fetchTransactions], so a newer fetch
  /// (generation) means the result is stale and is dropped.
  Future<void> _reloadCurrentScope(int session) async {
    if (_isDisposed || !_sessionGuard.isCurrent(session)) return;
    final generation = _fetchGeneration;
    final transactions = await _offlineStorage.getTransactions(
      accountId: _currentAccountId,
    );
    if (_isDisposed ||
        !_sessionGuard.isCurrent(session) ||
        generation != _fetchGeneration) {
      return;
    }
    _transactions = transactions;
    notifyListeners();
  }

  /// Create a new transaction (offline-first)
  Future<bool> createTransaction({
    required String accessToken,
    required String accountId,
    required String name,
    required String date,
    required String amount,
    required String currency,
    required String nature,
    String? notes,
    String? categoryId,
    String? categoryName,
    String? merchantId,
    String? merchantName,
    List<String>? tagIds,
    List<String>? tagNames,
  }) async {
    final session = _sessionGuard.current;
    _lastAccessToken = accessToken;
    _accessTokenSession = _sessionGuard.current;

    try {
      final isOnline = _connectivityService?.isOnline ?? false;

      _log.info(
        'TransactionsProvider',
        'Creating transaction locally, online: $isOnline',
      );

      // ALWAYS save locally first (offline-first strategy)
      final localTransaction = await _offlineStorage.saveTransaction(
        accountId: accountId,
        name: name,
        date: date,
        amount: amount,
        currency: currency,
        nature: nature,
        notes: notes,
        categoryId: categoryId,
        categoryName: categoryName,
        merchantId: merchantId,
        merchantName: merchantName,
        tagIds: tagIds ?? const [],
        tagNames: tagNames ?? const [],
        syncStatus: SyncStatus.pending, // Start as pending
      );
      if (!_sessionGuard.isCurrent(session)) return false;

      _log.info('TransactionsProvider', 'Transaction saved locally');

      // Reload transactions to show the new one immediately
      await fetchTransactions(accessToken: accessToken, accountId: accountId);
      if (!_sessionGuard.isCurrent(session)) return false;

      // If online, try to upload in background
      if (isOnline) {
        _log.info('TransactionsProvider',
            'Attempting to upload transaction to server...');

        // Don't await - upload in background
        _transactionsService
            .createTransaction(
          accessToken: accessToken,
          accountId: accountId,
          name: name,
          date: date,
          amount: amount,
          currency: currency,
          nature: nature,
          notes: notes,
          categoryId: categoryId,
          merchantId: merchantId,
          tagIds: tagIds == null || tagIds.isEmpty ? null : tagIds,
          externalId: localTransaction.localId,
          source: TransactionsService.mobileIdempotencySource,
        )
            .then((result) async {
          if (_isDisposed || !_sessionGuard.isCurrent(session)) return;

          if (result['success'] == true) {
            _log.info(
                'TransactionsProvider', 'Transaction uploaded successfully');
            final serverTransaction = result['transaction'] as Transaction;
            // Update local transaction with server ID and mark as synced
            await _offlineStorage.acknowledgeUpload(
              localId: localTransaction.localId,
              serverId: serverTransaction.id!,
            );
            if (!_sessionGuard.isCurrent(session)) return;
            // Reload to update UI
            await fetchTransactions(
                accessToken: accessToken, accountId: accountId);
          } else {
            _log.warning('TransactionsProvider',
                'Server upload failed: ${result['error']}. Transaction will sync later.');
          }
        }).catchError((e) {
          if (_isDisposed || !_sessionGuard.isCurrent(session)) return;

          _log.error(
            'TransactionsProvider',
            'Upload failed with ${e.runtimeType}',
          );
          _error = 'Failed to upload transaction. It will sync when online.';
          notifyListeners();
        });
      } else {
        _log.info('TransactionsProvider',
            'Offline: Transaction will sync when online');
      }

      return true; // Always return true because it's saved locally
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return false;
      _log.error(
        'TransactionsProvider',
        'Failed to create transaction with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
      notifyListeners();
      return false;
    }
  }

  /// Update an existing synced transaction. Edits are online-only because the
  /// current offline queue supports create/delete but not pending updates.
  Future<bool> updateTransaction({
    required String accessToken,
    required OfflineTransaction transaction,
    String? name,
    String? notes,
    String? categoryId,
    String? merchantId,
    List<String>? tagIds,
  }) async {
    final session = _sessionGuard.current;
    _lastAccessToken = accessToken;
    _accessTokenSession = _sessionGuard.current;
    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final transactionId = transaction.id;
      if (transactionId == null || transactionId.isEmpty) {
        _error = 'Only synced transactions can be edited from mobile.';
        return false;
      }

      final isOnline = _connectivityService?.isOnline ?? false;
      if (!isOnline) {
        _error = 'Connect to the internet before editing synced transactions.';
        return false;
      }

      final result = await _transactionsService.updateTransaction(
        accessToken: accessToken,
        transactionId: transactionId,
        name: name,
        notes: notes,
        categoryId: categoryId,
        merchantId: merchantId,
        tagIds: tagIds,
      );
      if (!_sessionGuard.isCurrent(session)) return false;

      if (result['success'] == true) {
        var updatedTransaction = result['transaction'];
        if (updatedTransaction is! Transaction) {
          final refreshed = await _transactionsService.getTransaction(
            accessToken: accessToken,
            transactionId: transactionId,
          );
          if (!_sessionGuard.isCurrent(session)) return false;
          updatedTransaction = refreshed['transaction'];
        }

        final transactionToCache = updatedTransaction is Transaction
            ? updatedTransaction
            : transaction.toTransactionWithSubmittedUpdate(
                name: name,
                notes: notes,
                categoryId: categoryId,
                merchantId: merchantId,
                tagIds: tagIds,
              );

        await _offlineStorage.upsertTransactionFromServer(
          transactionToCache,
          accountId: transaction.accountId,
          shouldContinue: () => _sessionGuard.isCurrent(session),
        );
        // Reload the list the screen is showing (one account or all of
        // them), not just the edited transaction's account.
        if (!_sessionGuard.isCurrent(session)) return false;
        await _reloadCurrentScope(session);
        if (!_sessionGuard.isCurrent(session)) return false;
        _error = null;
        return true;
      }

      _error = result['error'] as String? ?? 'Failed to update transaction';
      return false;
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return false;
      _log.error(
        'TransactionsProvider',
        'Failed to update transaction with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
      return false;
    } finally {
      if (_sessionGuard.isCurrent(session)) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  /// Refresh the cache after a split was created, replaced or removed on the
  /// server. Children the server destroyed are dropped locally (now and after
  /// every later sync), because an account-scoped sync only upserts and would
  /// leave them behind. Refreshes are serialized, and an account whose
  /// refresh could not sync is synced again on its next fetch.
  Future<void> refreshAfterSplitChange({
    required String accessToken,
    required String accountId,
    required int session,
    List<String> removedChildIds = const [],
  }) {
    if (_isDisposed || !_sessionGuard.isCurrent(session)) {
      return Future<void>.value();
    }
    _destroyedSplitChildIds.addAll(removedChildIds);
    _accountsNeedingResync.add(accountId);
    final run = _splitRefreshTail.catchError((Object _) {}).then(
          (_) => _refreshAfterSplitChange(
            accessToken: accessToken,
            accountId: accountId,
            session: session,
          ),
        );
    _splitRefreshTail = run;
    return run;
  }

  Future<void> _refreshAfterSplitChange({
    required String accessToken,
    required String accountId,
    required int session,
  }) async {
    bool isSessionCurrent() => !_isDisposed && _sessionGuard.isCurrent(session);
    if (!isSessionCurrent()) return;
    _lastAccessToken = accessToken;
    _accessTokenSession = _sessionGuard.current;
    final generation = _fetchGeneration;
    try {
      await _dropDestroyedSplitChildren(session);
      if (!isSessionCurrent()) return;
      // Sync only the changed account, but keep showing whatever list the
      // screen asked for: Recent transactions spans every account.
      final result = (_connectivityService?.isOnline ?? true)
          ? await _syncService.syncFromServer(
              accessToken: accessToken,
              accountId: accountId,
            )
          : null;
      if (!isSessionCurrent()) return;
      if (result != null && result.success) {
        await _dropDestroyedSplitChildren(session);
        if (!isSessionCurrent()) return;
        _accountsNeedingResync.remove(accountId);
      }
      // A fetch that started meanwhile owns the error, but synced changes
      // still need to reach whatever list is showing now.
      final isLatest = generation == _fetchGeneration;
      final synced = result?.success ?? false;
      if (isLatest && result != null && !synced) _error = result.error;
      if (isLatest || synced) await _reloadCurrentScope(session);
      // Clear an earlier error only once the reload has succeeded too.
      if (synced && isSessionCurrent() && generation == _fetchGeneration) {
        _error = null;
        notifyListeners();
      }
    } catch (e) {
      if (!isSessionCurrent()) return;
      _log.error(
        'TransactionsProvider',
        'Split refresh failed with ${e.runtimeType}',
      );
      if (generation == _fetchGeneration) {
        _error = 'Something went wrong. Please try again.';
      }
      notifyListeners();
    }
  }

  /// Removes every known-destroyed split child from local storage. Each id is
  /// handled on its own, so one failure does not leave the rest behind.
  Future<void> _dropDestroyedSplitChildren(int session) async {
    for (final id in _destroyedSplitChildIds.toList()) {
      if (!_sessionGuard.isCurrent(session)) return;
      try {
        await _offlineStorage.deleteTransactionByServerId(id);
        if (!_sessionGuard.isCurrent(session)) return;
      } catch (e) {
        _log.error(
          'TransactionsProvider',
          'Failed to drop a removed split child with ${e.runtimeType}',
        );
      }
    }
  }

  /// Delete a transaction
  Future<bool> deleteTransaction({
    required String accessToken,
    required String transactionId,
  }) async {
    final session = _sessionGuard.current;
    try {
      final isOnline = _connectivityService?.isOnline ?? false;

      if (isOnline) {
        // Try to delete on server
        final result = await _transactionsService.deleteTransaction(
          accessToken: accessToken,
          transactionId: transactionId,
        );
        if (!_sessionGuard.isCurrent(session)) return false;

        if (result['success'] == true) {
          // Delete from local storage
          await _offlineStorage.deleteTransactionByServerId(transactionId);
          if (!_sessionGuard.isCurrent(session)) return false;
          _transactions.removeWhere((t) => t.id == transactionId);
          notifyListeners();
          return true;
        } else {
          _error = result['error'] as String? ?? 'Failed to delete transaction';
          notifyListeners();
          return false;
        }
      } else {
        // Offline - mark for deletion and sync later
        _log.info('TransactionsProvider',
            'Offline: Marking transaction for deletion');
        await _offlineStorage.markTransactionForDeletion(transactionId);
        if (!_sessionGuard.isCurrent(session)) return false;

        // Reload from storage to update UI with pending delete status
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: _currentAccountId,
        );
        if (!_sessionGuard.isCurrent(session)) return false;
        _transactions = updatedTransactions;
        notifyListeners();
        return true;
      }
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return false;
      _log.error(
        'TransactionsProvider',
        'Failed to delete transaction with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
      notifyListeners();
      return false;
    }
  }

  /// Delete multiple transactions
  Future<bool> deleteMultipleTransactions({
    required String accessToken,
    required List<String> transactionIds,
  }) async {
    final session = _sessionGuard.current;
    try {
      final isOnline = _connectivityService?.isOnline ?? false;

      if (isOnline) {
        final result = await _transactionsService.deleteMultipleTransactions(
          accessToken: accessToken,
          transactionIds: transactionIds,
        );
        if (!_sessionGuard.isCurrent(session)) return false;

        if (result['success'] == true) {
          // Delete from local storage
          for (final id in transactionIds) {
            if (!_sessionGuard.isCurrent(session)) return false;
            await _offlineStorage.deleteTransactionByServerId(id);
            if (!_sessionGuard.isCurrent(session)) return false;
          }
          _transactions.removeWhere((t) => transactionIds.contains(t.id));
          notifyListeners();
          return true;
        } else {
          _error =
              result['error'] as String? ?? 'Failed to delete transactions';
          notifyListeners();
          return false;
        }
      } else {
        // Offline - mark all for deletion and sync later
        _log.info('TransactionsProvider',
            'Offline: Marking ${transactionIds.length} transactions for deletion');
        for (final id in transactionIds) {
          if (!_sessionGuard.isCurrent(session)) return false;
          await _offlineStorage.markTransactionForDeletion(id);
          if (!_sessionGuard.isCurrent(session)) return false;
        }

        // Reload from storage to update UI with pending delete status
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: _currentAccountId,
        );
        if (!_sessionGuard.isCurrent(session)) return false;
        _transactions = updatedTransactions;
        notifyListeners();
        return true;
      }
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return false;
      _log.error(
        'TransactionsProvider',
        'Failed to delete multiple transactions with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
      notifyListeners();
      return false;
    }
  }

  /// Undo a pending transaction (either pending create or pending delete)
  Future<bool> undoPendingTransaction({
    required String localId,
    required SyncStatus syncStatus,
  }) async {
    final session = _sessionGuard.current;
    _log.info(
      'TransactionsProvider',
      'Undoing transaction with status $syncStatus',
    );

    try {
      final success =
          await _offlineStorage.undoPendingTransaction(localId, syncStatus);
      if (!_sessionGuard.isCurrent(session)) return false;

      if (success) {
        // Reload from storage to update UI
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: _currentAccountId,
        );
        if (!_sessionGuard.isCurrent(session)) return false;
        _transactions = updatedTransactions;
        _error = null;
        notifyListeners();
        return true;
      } else {
        _error = 'Failed to undo transaction';
        notifyListeners();
        return false;
      }
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return false;
      _log.error(
        'TransactionsProvider',
        'Failed to undo transaction with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
      notifyListeners();
      return false;
    }
  }

  /// Manually trigger sync
  Future<void> syncTransactions({
    required String accessToken,
  }) async {
    final session = _sessionGuard.current;
    if (_connectivityService?.isOffline == true) {
      _error = 'Cannot sync while offline';
      notifyListeners();
      return;
    }

    _isLoading = true;
    notifyListeners();

    try {
      final result = await _syncService.performFullSync(accessToken);
      if (!_sessionGuard.isCurrent(session)) return;

      if (result.success) {
        // Reload from local storage
        final updatedTransactions = await _offlineStorage.getTransactions();
        if (!_sessionGuard.isCurrent(session)) return;
        _transactions = updatedTransactions;
        _error = null;
      } else {
        _error = result.error;
      }
    } catch (e) {
      if (!_sessionGuard.isCurrent(session)) return;
      _log.error(
        'TransactionsProvider',
        'Failed to sync transactions with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
    } finally {
      if (_sessionGuard.isCurrent(session)) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  int get sessionGeneration => _sessionGuard.current;

  int get cacheEpoch => _cacheEpoch;

  void detachSessionToken() {
    _lastAccessToken = null;
    _accessTokenSession = null;
  }

  // A completed server mutation can outlive an expired session. Keep its
  // deletion IDs while the same offline cache survives, without using its token.
  void recordSplitRemovals(int epoch, List<String> removedChildIds) {
    if (_isDisposed || epoch != _cacheEpoch) return;
    _destroyedSplitChildIds.addAll(removedChildIds);
  }

  void clearSessionMemory() {
    _syncService.clearSessionData();
    _transactions = [];
    _isLoading = false;
    detachSessionToken();
    _currentAccountId = null;
    _splitRefreshTail = Future<void>.value();
    _isAutoSyncing = false;
    _error = null;
    notifyListeners();
  }

  void clearOfflineSessionState() {
    _cacheEpoch++;
    _destroyedSplitChildIds.clear();
    _accountsNeedingResync.clear();
  }

  void clearError() {
    _error = null;
    notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    if (_isListenerAttached && _connectivityService != null) {
      _connectivityService!.removeListener(_onConnectivityChanged);
      _isListenerAttached = false;
    }
    _connectivityService = null;
    super.dispose();
  }
}
