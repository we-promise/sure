import 'dart:collection';
import 'package:flutter/foundation.dart';
import '../models/transaction.dart';
import '../models/offline_transaction.dart';
import '../services/transactions_service.dart';
import '../services/offline_storage_service.dart';
import '../services/sync_service.dart';
import '../services/connectivity_service.dart';
import '../services/log_service.dart';

class TransactionsProvider with ChangeNotifier {
  TransactionsProvider({
    OfflineStorageService? offlineStorage,
    SyncService? syncService,
    TransactionsService? transactionsService,
  })  : _offlineStorage = offlineStorage ?? OfflineStorageService(),
        _syncService = syncService ?? SyncService(),
        _transactionsService = transactionsService ?? TransactionsService();

  final TransactionsService _transactionsService;
  final OfflineStorageService _offlineStorage;
  final SyncService _syncService;
  final LogService _log = LogService.instance;

  List<OfflineTransaction> _transactions = [];
  bool _isLoading = false;
  // Foreground fetches still running. Loading ends with the last of them,
  // whichever account each was for.
  int _foregroundFetches = 0;
  String? _error;
  ConnectivityService? _connectivityService;
  String? _lastAccessToken;
  String? _currentAccountId; // Track current account for filtering
  bool _isAutoSyncing = false;
  bool _isListenerAttached = false;
  bool _isDisposed = false;

  /// Split children the server destroyed (by a split replace or unsplit) in
  /// this session. Account sync only upserts and a sync that started before
  /// the split change can still return them, so they are dropped again after
  /// every sync. Server ids are never reused, so keeping them is safe.
  final Set<String> _destroyedSplitChildIds = {};

  /// Accounts whose post-split refresh has not completed (offline or failed),
  /// or that changed away from their list; the next fetch for them syncs even
  /// when not forced. Each mark holds the order it was made in, so a sync only
  /// clears the marks that existed when it started: a later change may be
  /// missing from that sync's results.
  final Map<String, int> _accountsNeedingResync = {};
  int _resyncMarkCount = 0;

  /// Syncs from the server still running, and the edits saved while one ran.
  /// A sync writes what it fetched when it ends, which can be older than a
  /// save made meanwhile, so the saved fields are written again after it.
  int _syncsInFlight = 0;
  final Map<String, ({Transaction transaction, bool nameEdited})>
      _savedDuringSync = {};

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
        !_isAutoSyncing) {
      _log.info('TransactionsProvider',
          'Connectivity restored, auto-syncing $pendingCount pending transactions');
      _isAutoSyncing = true;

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
        if (!_isDisposed) {
          _isAutoSyncing = false;
        }
      });
    }
  }

  // Helper to check if object is still valid
  bool get mounted => !_isDisposed;

  /// Makes the next fetch of [accountId] sync from the server even when its
  /// transactions are cached, after a change made away from its list, such as
  /// a receipt uploaded to it.
  void markAccountStale(String accountId) {
    _accountsNeedingResync[accountId] = ++_resyncMarkCount;
  }

  /// Fetch transactions (offline-first approach)
  ///
  /// A [background] fetch leaves [isLoading] alone, so a list that refreshes
  /// itself keeps showing its rows while the sync runs.
  Future<void> fetchTransactions({
    required String accessToken,
    String? accountId,
    bool forceSync = false,
    bool background = false,
  }) async {
    _lastAccessToken = accessToken; // Store for auto-sync
    _currentAccountId = accountId; // Track current account
    if (!background) {
      _foregroundFetches++;
      _isLoading = true;
    }
    _error = null;
    notifyListeners();

    try {
      // Always load from local storage first
      final localTransactions = await _offlineStorage.getTransactions(
        accountId: accountId,
      );

      _log.debug(
        'TransactionsProvider',
        'Loaded ${localTransactions.length} transactions from local storage${accountId != null ? " with account filter" : ""}',
      );

      // The list is shared: a fetch for an account the user has since left
      // mustn't replace the current account's transactions.
      if (accountId != _currentAccountId) return;
      _transactions = localTransactions;
      notifyListeners();

      // If online and force sync, or if local storage is empty, sync from server
      final isOnline = _connectivityService?.isOnline ?? true;
      _log.debug('TransactionsProvider',
          'Online: $isOnline, ForceSync: $forceSync, LocalEmpty: ${localTransactions.isEmpty}');

      final resyncMarks = Map.of(_accountsNeedingResync)
        ..removeWhere((id, _) => accountId != null && id != accountId);
      final needsResync = resyncMarks.isNotEmpty;
      if (isOnline &&
          (forceSync || needsResync || localTransactions.isEmpty)) {
        _log.debug(
          'TransactionsProvider',
          'Syncing transactions from server${accountId != null ? " with account filter" : ""}',
        );
        final SyncResult result;
        _syncsInFlight++;
        try {
          result = await _syncService.syncFromServer(
            accessToken: accessToken,
            accountId: accountId,
          );
        } finally {
          _syncsInFlight--;
          await _reapplySavesMadeDuringSync();
        }

        if (result.success) {
          _log.info('TransactionsProvider',
              'Sync successful, synced ${result.syncedCount} transactions');
          await _dropDestroyedSplitChildren();
          if (accountId != null) await _dropMergedReceiptPlaceholders(accountId);
          resyncMarks.forEach((id, mark) {
            if (_accountsNeedingResync[id] == mark) {
              _accountsNeedingResync.remove(id);
            }
          });
          // Reload from local storage after sync
          final updatedTransactions = await _offlineStorage.getTransactions(
            accountId: accountId,
          );
          _log.debug('TransactionsProvider',
              'After sync, loaded ${updatedTransactions.length} transactions from local storage');
          if (accountId != _currentAccountId) return;
          _transactions = updatedTransactions;
          _error = null;
        } else {
          _log.error('TransactionsProvider', 'Sync failed: ${result.error}');
          _reportFetchError(result.error,
              accountId: accountId, background: background);
        }
      }
    } catch (e) {
      _log.error(
        'TransactionsProvider',
        'fetchTransactions failed with ${e.runtimeType}',
      );
      _reportFetchError('Something went wrong. Please try again.',
          accountId: accountId, background: background);
    } finally {
      if (!background) {
        _foregroundFetches--;
        if (_foregroundFetches == 0) _isLoading = false;
      }
      notifyListeners();
    }
  }

  // A background fetch refreshes rows the user is already looking at, so
  // when it fails they stay on screen; only a list with nothing to show
  // reports the error. A fetch for an account the user has since left
  // reports nothing: the list now shows another account.
  void _reportFetchError(String? message,
      {required String? accountId, required bool background}) {
    if (accountId != _currentAccountId) return;
    if (background && _transactions.isNotEmpty) return;
    _error = message;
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
    _lastAccessToken = accessToken; // Store for auto-sync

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

      _log.info('TransactionsProvider', 'Transaction saved locally');

      // Reload transactions to show the new one immediately
      await fetchTransactions(accessToken: accessToken, accountId: accountId);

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
          if (_isDisposed) return;

          if (result['success'] == true) {
            _log.info(
                'TransactionsProvider', 'Transaction uploaded successfully');
            final serverTransaction = result['transaction'] as Transaction;
            // Update local transaction with server ID and mark as synced
            await _offlineStorage.acknowledgeUpload(
              localId: localTransaction.localId,
              serverId: serverTransaction.id!,
            );
            // Reload to update UI
            await fetchTransactions(
                accessToken: accessToken, accountId: accountId);
          } else {
            _log.warning('TransactionsProvider',
                'Server upload failed: ${result['error']}. Transaction will sync later.');
          }
        }).catchError((e) {
          if (_isDisposed) return;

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
    _lastAccessToken = accessToken;
    _currentAccountId = transaction.accountId;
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

      if (result['success'] == true) {
        var updatedTransaction = result['transaction'];
        if (updatedTransaction is! Transaction) {
          final refreshed = await _transactionsService.getTransaction(
            accessToken: accessToken,
            transactionId: transactionId,
          );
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
        );
        if (_syncsInFlight > 0) {
          _savedDuringSync[transactionId] = (
            transaction: transactionToCache,
            nameEdited: name != null,
          );
        }
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: transaction.accountId,
        );
        _transactions = updatedTransactions;
        _error = null;
        return true;
      }

      _error = result['error'] as String? ?? 'Failed to update transaction';
      return false;
    } catch (e) {
      _log.error(
        'TransactionsProvider',
        'Failed to update transaction with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
      return false;
    } finally {
      _isLoading = false;
      notifyListeners();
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
    List<String> removedChildIds = const [],
  }) {
    _destroyedSplitChildIds.addAll(removedChildIds);
    markAccountStale(accountId);
    final run = _splitRefreshTail.catchError((Object _) {}).then(
          (_) => _refreshAfterSplitChange(
            accessToken: accessToken,
            accountId: accountId,
          ),
        );
    _splitRefreshTail = run;
    return run;
  }

  Future<void> _refreshAfterSplitChange({
    required String accessToken,
    required String accountId,
  }) async {
    if (_isDisposed) return;
    await _dropDestroyedSplitChildren();
    await fetchTransactions(
      accessToken: accessToken,
      accountId: accountId,
      forceSync: true,
    );
  }

  /// Removes every known-destroyed split child from local storage. Each id is
  /// handled on its own, so one failure does not leave the rest behind.
  Future<void> _dropDestroyedSplitChildren() async {
    for (final id in _destroyedSplitChildIds.toList()) {
      try {
        await _offlineStorage.deleteTransactionByServerId(id);
      } catch (e) {
        _log.error(
          'TransactionsProvider',
          'Failed to drop a removed split child with ${e.runtimeType}',
        );
      }
    }
  }

  Future<void> _reapplySavesMadeDuringSync() async {
    final saved = _savedDuringSync.entries.toList();
    if (_syncsInFlight == 0) _savedDuringSync.clear();
    for (final save in saved) {
      try {
        // Only the edited fields go back over the row the sync wrote; the
        // sync's other fields, the receipt among them, may be newer. A row
        // deleted meanwhile isn't written again.
        final current = await _offlineStorage.getTransactionByServerId(save.key);
        if (current == null) continue;
        await _offlineStorage.updateTransactionFromServer(
          current.withSavedEdit(save.value.transaction,
              nameEdited: save.value.nameEdited),
        );
      } catch (e) {
        _log.error(
          'TransactionsProvider',
          'Failed to keep a transaction saved during a sync with ${e.runtimeType}',
        );
      }
    }
  }

  /// Removes cached receipt placeholders the server merged into a bank
  /// transaction and destroyed. An account-scoped sync only upserts, so the
  /// placeholder would stay listed as processing; the merged transaction
  /// gives it away by carrying the placeholder's scan.
  Future<void> _dropMergedReceiptPlaceholders(String accountId) async {
    try {
      final rows = await _offlineStorage.getTransactions(accountId: accountId);
      final mergedScanIds = {
        for (final row in rows)
          if (!row.receiptProcessing && row.receipt?.scanId != null)
            row.receipt!.scanId!,
      };
      for (final row in rows) {
        final id = row.id;
        if (id != null &&
            row.receiptProcessing &&
            mergedScanIds.contains(row.receipt?.scanId)) {
          await _offlineStorage.deleteTransactionByServerId(id);
        }
      }
    } catch (e) {
      _log.error(
        'TransactionsProvider',
        'Failed to drop merged receipt placeholders with ${e.runtimeType}',
      );
    }
  }

  /// Delete a transaction
  Future<bool> deleteTransaction({
    required String accessToken,
    required String transactionId,
  }) async {
    try {
      final isOnline = _connectivityService?.isOnline ?? false;

      if (isOnline) {
        // Try to delete on server
        final result = await _transactionsService.deleteTransaction(
          accessToken: accessToken,
          transactionId: transactionId,
        );

        if (result['success'] == true) {
          // Delete from local storage
          await _offlineStorage.deleteTransactionByServerId(transactionId);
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

        // Reload from storage to update UI with pending delete status
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: _currentAccountId,
        );
        _transactions = updatedTransactions;
        notifyListeners();
        return true;
      }
    } catch (e) {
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
    try {
      final isOnline = _connectivityService?.isOnline ?? false;

      if (isOnline) {
        final result = await _transactionsService.deleteMultipleTransactions(
          accessToken: accessToken,
          transactionIds: transactionIds,
        );

        if (result['success'] == true) {
          // Delete from local storage
          for (final id in transactionIds) {
            await _offlineStorage.deleteTransactionByServerId(id);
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
          await _offlineStorage.markTransactionForDeletion(id);
        }

        // Reload from storage to update UI with pending delete status
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: _currentAccountId,
        );
        _transactions = updatedTransactions;
        notifyListeners();
        return true;
      }
    } catch (e) {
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
    _log.info(
      'TransactionsProvider',
      'Undoing transaction with status $syncStatus',
    );

    try {
      final success =
          await _offlineStorage.undoPendingTransaction(localId, syncStatus);

      if (success) {
        // Reload from storage to update UI
        final updatedTransactions = await _offlineStorage.getTransactions(
          accountId: _currentAccountId,
        );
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
    if (_connectivityService?.isOffline == true) {
      _error = 'Cannot sync while offline';
      notifyListeners();
      return;
    }

    _isLoading = true;
    notifyListeners();

    try {
      final result = await _syncService.performFullSync(accessToken);

      if (result.success) {
        // Reload from local storage
        final updatedTransactions = await _offlineStorage.getTransactions();
        _transactions = updatedTransactions;
        _error = null;
      } else {
        _error = result.error;
      }
    } catch (e) {
      _log.error(
        'TransactionsProvider',
        'Failed to sync transactions with ${e.runtimeType}',
      );
      _error = 'Something went wrong. Please try again.';
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void clearTransactions() {
    _transactions = [];
    _accountsNeedingResync.clear();
    _error = null;
    notifyListeners();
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
