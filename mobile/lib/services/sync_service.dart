import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../models/account.dart';
import '../models/transaction.dart';
import 'offline_storage_service.dart';
import 'transactions_service.dart';
import 'accounts_service.dart';
import 'connectivity_service.dart';
import 'log_service.dart';
import 'telemetry_service.dart';
import 'widget_bridge_service.dart';

class SyncService with ChangeNotifier {
  final OfflineStorageService _offlineStorage = OfflineStorageService();
  SyncService(
      {TransactionsService? transactionsService,
      AccountsService? accountsService})
      : _transactionsService = transactionsService ?? TransactionsService(),
        _accountsService = accountsService ?? AccountsService();

  final TransactionsService _transactionsService;
  final AccountsService _accountsService;
  final LogService _log = LogService.instance;

  bool _isSyncing = false;
  String? _syncError;
  DateTime? _lastSyncTime;

  bool get isSyncing => _isSyncing;
  String? get syncError => _syncError;
  DateTime? get lastSyncTime => _lastSyncTime;

  /// Sync pending deletes to server (internal method without sync lock check)
  Future<SyncResult> _syncPendingDeletesInternal(String accessToken) async {
    int successCount = 0;
    int failureCount = 0;
    String? lastError;

    try {
      final pendingDeletes = await _offlineStorage.getPendingDeletes();
      _log.info('SyncService',
          'Found ${pendingDeletes.length} pending deletes to process');
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'pending_delete_replay_started',
        data: {'count': pendingDeletes.length},
      );

      if (pendingDeletes.isEmpty) {
        TelemetryService.instance.addBreadcrumb(
          'sync',
          'pending_delete_replay_finished',
          data: {
            'success_count': 0,
            'failure_count': 0,
          },
        );
        return SyncResult(success: true, syncedCount: 0);
      }

      for (final transaction in pendingDeletes) {
        try {
          // Only attempt to delete on server if the transaction has a server ID
          if (transaction.id != null && transaction.id!.isNotEmpty) {
            _log.info(
                'SyncService', 'Deleting pending transaction from server');
            final result = await _transactionsService.deleteTransaction(
              accessToken: accessToken,
              transactionId: transaction.id!,
            );

            // A previous DELETE can succeed even if its response never arrived.
            final alreadyGone =
                result['statusCode'] == 404 && result['error'] == 'not_found';
            if (result['success'] == true || alreadyGone) {
              _log.info(
                  'SyncService', 'Delete success! Removing from local storage');
              // Delete from local storage completely
              await _offlineStorage.deleteTransaction(transaction.localId);
              successCount++;
            } else {
              _log.error('SyncService', 'Delete failed: ${result['error']}');
              failureCount++;
              lastError = result['error'] as String?;
            }
          } else {
            // No server ID means it was never synced to server, just delete locally
            _log.info(
              'SyncService',
              'Pending delete has no server ID, deleting locally only',
            );
            await _offlineStorage.deleteTransaction(transaction.localId);
            successCount++;
          }
        } catch (e) {
          _log.error(
            'SyncService',
            'Delete failed with ${e.runtimeType}',
          );
          failureCount++;
          lastError = e.toString();
        }
      }

      _log.info('SyncService',
          'Delete complete: $successCount success, $failureCount failed');
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'pending_delete_replay_finished',
        data: {
          'success_count': successCount,
          'failure_count': failureCount,
        },
      );

      return SyncResult(
        success: failureCount == 0,
        syncedCount: successCount,
        failedCount: failureCount,
        error: failureCount > 0 ? lastError : null,
      );
    } catch (e) {
      _log.error(
        'SyncService',
        'Sync pending deletes failed with ${e.runtimeType}',
      );
      return SyncResult(
        success: false,
        syncedCount: successCount,
        failedCount: failureCount,
        error: e.toString(),
      );
    }
  }

  /// Sync pending transactions to server (internal method without sync lock check)
  Future<SyncResult> _syncPendingTransactionsInternal(
      String accessToken) async {
    int successCount = 0;
    int failureCount = 0;
    String? lastError;

    try {
      final pendingTransactions =
          await _offlineStorage.getPendingTransactions();
      _log.info('SyncService',
          'Found ${pendingTransactions.length} pending transactions to upload');
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'pending_upload_replay_started',
        data: {'count': pendingTransactions.length},
      );

      if (pendingTransactions.isEmpty) {
        TelemetryService.instance.addBreadcrumb(
          'sync',
          'pending_upload_replay_finished',
          data: {
            'success_count': 0,
            'failure_count': 0,
          },
        );
        return SyncResult(success: true, syncedCount: 0);
      }

      for (final transaction in pendingTransactions) {
        try {
          _log.info('SyncService', 'Uploading pending transaction');
          // Upload transaction to server
          final result = await _transactionsService.createTransaction(
            accessToken: accessToken,
            accountId: transaction.accountId,
            name: transaction.name,
            date: transaction.date,
            amount: transaction.amount,
            currency: transaction.currency,
            nature: transaction.nature,
            notes: transaction.notes,
            categoryId: transaction.categoryId,
            merchantId: transaction.merchantId,
            tagIds: transaction.tagIds,
            externalId: transaction.localId,
            source: TransactionsService.mobileIdempotencySource,
          );

          if (result['success'] == true) {
            // Update local transaction with server ID and mark as synced
            final serverTransaction = result['transaction'] as Transaction;
            _log.info('SyncService',
                'Upload success; local transaction marked synced');
            await _offlineStorage.acknowledgeUpload(
              localId: transaction.localId,
              serverId: serverTransaction.id!,
            );
            successCount++;
          } else {
            _log.error('SyncService', 'Upload failed: ${result['error']}');
            failureCount++;
            lastError = result['error'] as String?;
          }
        } catch (e) {
          _log.error(
            'SyncService',
            'Upload failed with ${e.runtimeType}',
          );
          failureCount++;
          lastError = e.toString();
        }
      }

      _log.info('SyncService',
          'Upload complete: $successCount success, $failureCount failed');
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'pending_upload_replay_finished',
        data: {
          'success_count': successCount,
          'failure_count': failureCount,
        },
      );

      return SyncResult(
        success: failureCount == 0,
        syncedCount: successCount,
        failedCount: failureCount,
        error: failureCount > 0 ? lastError : null,
      );
    } catch (e) {
      _log.error(
        'SyncService',
        'Sync pending transactions failed with ${e.runtimeType}',
      );
      return SyncResult(
        success: false,
        syncedCount: successCount,
        failedCount: failureCount,
        error: e.toString(),
      );
    }
  }

  /// Sync pending transactions to server
  Future<SyncResult> syncPendingTransactions(String accessToken) async {
    if (_isSyncing) {
      return SyncResult(success: false, error: 'Sync already in progress');
    }

    _log.info('SyncService', 'syncPendingTransactions started');
    _isSyncing = true;
    _syncError = null;
    notifyListeners();

    try {
      final result = await _syncPendingTransactionsInternal(accessToken);

      _isSyncing = false;
      _lastSyncTime = DateTime.now();
      _syncError = result.success ? null : result.error;
      notifyListeners();

      return result;
    } catch (e) {
      _log.error(
        'SyncService',
        'syncPendingTransactions failed with ${e.runtimeType}',
      );
      _isSyncing = false;
      _syncError = e.toString();
      notifyListeners();

      return SyncResult(
        success: false,
        error: _syncError,
      );
    }
  }

  /// Download transactions from server and update local cache
  Future<SyncResult> syncFromServer({
    required String accessToken,
    String? accountId,
  }) async {
    final telemetrySpan = TelemetryService.instance.startSpan(
      'sync.transactions_fetch',
      'Mobile transaction fetch',
      data: {'scoped_account': accountId != null},
    );
    var telemetrySpanFinished = false;
    var telemetrySucceeded = false;
    Object? telemetryThrowable;

    Future<void> finishTelemetrySpan({
      required bool success,
      Object? throwable,
    }) async {
      if (telemetrySpanFinished) return;

      telemetrySpanFinished = true;
      await TelemetryService.instance.finishSpan(
        telemetrySpan,
        success: success,
        throwable: throwable,
      );
    }

    try {
      _log.info('SyncService', '========== SYNC FROM SERVER START ==========');
      _log.info(
        'SyncService',
        accountId == null
            ? 'Fetching transactions for all accounts'
            : 'Fetching transactions for scoped account',
      );
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'transactions_fetch_started',
        data: {'scoped_account': accountId != null},
      );

      List<Transaction> allTransactions = [];
      int currentPage = 1;
      int totalPages = 1;
      const int perPage = 100; // Use maximum allowed by backend

      // Fetch all pages
      while (currentPage <= totalPages) {
        _log.info('SyncService',
            '>>> Fetching page $currentPage of $totalPages (perPage: $perPage)');
        TelemetryService.instance.addBreadcrumb(
          'sync',
          'transactions_fetch_page',
          data: {
            'page': currentPage,
            'total_pages': totalPages,
            'per_page': perPage,
          },
        );

        final result = await _transactionsService.getTransactions(
          accessToken: accessToken,
          accountId: accountId,
          page: currentPage,
          perPage: perPage,
        );

        _log.debug('SyncService',
            'API call completed for page $currentPage, success: ${result['success']}');

        if (result['success'] == true) {
          final pageTransactions =
              (result['transactions'] as List<dynamic>?)?.cast<Transaction>() ??
                  [];

          _log.info('SyncService',
              'Page $currentPage returned ${pageTransactions.length} transactions');
          allTransactions.addAll(pageTransactions);
          _log.info('SyncService',
              'Total transactions accumulated: ${allTransactions.length}');

          // Extract pagination info if available
          final pagination = result['pagination'] as Map<String, dynamic>?;
          if (pagination != null) {
            final prevTotalPages = totalPages;
            totalPages = pagination['total_pages'] as int? ?? 1;
            final totalCount = pagination['total_count'] as int? ?? 0;
            final currentPageFromApi =
                pagination['page'] as int? ?? currentPage;
            final perPageFromApi = pagination['per_page'] as int? ?? perPage;

            if (currentPageFromApi != currentPage) {
              _log.warning('SyncService',
                  'Pagination page mismatch: expected $currentPage, received $currentPageFromApi of $totalPages');
            }

            _log.info('SyncService',
                'Pagination info: page=$currentPageFromApi/$totalPages, per_page=$perPageFromApi, total_count=$totalCount');

            if (prevTotalPages != totalPages) {
              _log.info('SyncService',
                  'Total pages updated from $prevTotalPages to $totalPages');
            }
          } else {
            // No pagination info means this is the only page
            _log.warning('SyncService',
                'No pagination info in response - assuming single page');
            totalPages = currentPage;
          }

          _log.info('SyncService',
              'Moving to next page (current: $currentPage, total: $totalPages)');
          currentPage++;
        } else {
          _log.error('SyncService',
              'Server returned error on page $currentPage: ${result['error']}');
          TelemetryService.instance.addBreadcrumb(
            'sync',
            'transactions_fetch_failed',
            data: {'page': currentPage},
          );
          return SyncResult(
            success: false,
            error: result['error'] as String? ?? 'Failed to sync from server',
          );
        }
      }

      _log.info('SyncService',
          '>>> Pagination loop completed. Fetched ${currentPage - 1} pages');
      _log.info('SyncService',
          '>>> Received total of ${allTransactions.length} transactions from server');

      // Update local cache with server data
      _log.info('SyncService', '========== UPDATING LOCAL CACHE ==========');
      if (accountId == null) {
        _log.info('SyncService',
            'Full sync - clearing and replacing all transactions');
        // Full sync - replace all transactions
        await _offlineStorage.syncTransactionsFromServer(allTransactions);
      } else {
        _log.info(
          'SyncService',
          'Partial sync - upserting ${allTransactions.length} transactions',
        );
        // Partial sync - upsert transactions
        int upsertCount = 0;
        for (final transaction in allTransactions) {
          await _offlineStorage.upsertTransactionFromServer(
            transaction,
            accountId: accountId,
          );
          upsertCount++;
          if (upsertCount % 50 == 0) {
            _log.info('SyncService',
                'Upserted $upsertCount/${allTransactions.length} transactions');
          }
        }
        _log.info(
            'SyncService', 'Completed upserting $upsertCount transactions');
      }

      _log.info(
          'SyncService', '========== SYNC FROM SERVER COMPLETE ==========');
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'transactions_fetch_finished',
        data: {
          'page_count': currentPage - 1,
          'transaction_count': allTransactions.length,
        },
      );
      telemetrySucceeded = true;
      _lastSyncTime = DateTime.now();
      notifyListeners();

      return SyncResult(
        success: true,
        syncedCount: allTransactions.length,
      );
    } catch (e, stackTrace) {
      _log.error(
        'SyncService',
        'syncFromServer failed with ${e.runtimeType}',
      );
      telemetryThrowable = e;
      await TelemetryService.instance.captureHandledException(
        e,
        stackTrace,
        operation: 'sync.transactions_fetch',
      );
      return SyncResult(
        success: false,
        error: e.toString(),
      );
    } finally {
      await finishTelemetrySpan(
        success: telemetrySucceeded,
        throwable: telemetryThrowable,
      );
    }
  }

  /// Sync accounts from server and update local cache.
  ///
  /// Pass the widget epoch read when [accessToken] was obtained as
  /// [sinceEpoch] (see [performFullSync]); it defaults to now.
  Future<SyncResult> syncAccounts(String accessToken, {int? sinceEpoch}) async {
    // A request that was in flight across a logout must not refill the cache
    // with the previous account's data (the widget may share that cache).
    final epoch = sinceEpoch ?? WidgetBridgeService.instance.epoch;
    bool stillCurrent() => epoch == WidgetBridgeService.instance.epoch;
    try {
      final result =
          await _accountsService.getAllAccounts(accessToken: accessToken);
      if (!stillCurrent()) {
        return SyncResult(success: false, error: 'Signed out during sync');
      }

      if (result['success'] == true) {
        // The accounts list contains Account objects, not raw JSON
        final accountsList =
            (result['accounts'] as List<dynamic>? ?? []).cast<Account>();

        // Replace the local account cache in one transaction, re-checking for
        // a logout right before the write, so none of these rows can land
        // after the next account's sync has refilled the cache.
        final written = await _offlineStorage.replaceAccounts(
          accountsList,
          stillValid: stillCurrent,
        );
        if (!written) {
          return SyncResult(success: false, error: 'Signed out during sync');
        }

        notifyListeners();

        return SyncResult(
          success: true,
          syncedCount: accountsList.length,
        );
      } else {
        return SyncResult(
          success: false,
          error: result['error'] as String? ?? 'Failed to sync accounts',
        );
      }
    } catch (e) {
      return SyncResult(
        success: false,
        error: e.toString(),
      );
    }
  }

  /// Full sync - upload pending transactions, process pending deletes, and download from server
  ///
  /// Pass the widget epoch read when [accessToken] was obtained as
  /// [sinceEpoch]; it defaults to now. Either way it is fixed before step 1:
  /// a logout (and the next account's first load) can happen during steps
  /// 1-3, and this sync still uses the old token.
  Future<SyncResult> performFullSync(String accessToken,
      {int? sinceEpoch}) async {
    final widgetEpoch = sinceEpoch ?? WidgetBridgeService.instance.epoch;
    if (_isSyncing) {
      return SyncResult(success: false, error: 'Sync already in progress');
    }

    _log.info('SyncService', '==== Full Sync Started ====');
    TelemetryService.instance.addBreadcrumb('sync', 'full_sync_started');
    _isSyncing = true;
    _syncError = null;
    notifyListeners();

    try {
      // Step 1: Process pending deletes (do this first to free up resources)
      _log.info('SyncService', 'Step 1: Processing pending deletes');
      final deleteResult = await _syncPendingDeletesInternal(accessToken);
      _log.info('SyncService',
          'Step 1 complete: ${deleteResult.syncedCount ?? 0} deleted, ${deleteResult.failedCount ?? 0} failed');

      // Step 2: Upload pending transactions
      _log.info('SyncService', 'Step 2: Uploading pending transactions');
      final uploadResult = await _syncPendingTransactionsInternal(accessToken);
      _log.info('SyncService',
          'Step 2 complete: ${uploadResult.syncedCount ?? 0} uploaded, ${uploadResult.failedCount ?? 0} failed');

      // Step 3: Download transactions from server
      _log.info('SyncService', 'Step 3: Downloading transactions from server');
      final downloadResult = await syncFromServer(accessToken: accessToken);
      _log.info('SyncService',
          'Step 3 complete: ${downloadResult.syncedCount ?? 0} downloaded');

      // Step 4: Sync accounts
      _log.info('SyncService', 'Step 4: Syncing accounts');
      final accountsResult =
          await syncAccounts(accessToken, sinceEpoch: widgetEpoch);
      _log.info('SyncService', 'Step 4 complete');

      _isSyncing = false;
      _lastSyncTime = DateTime.now();

      final allSuccess = deleteResult.success &&
          uploadResult.success &&
          downloadResult.success &&
          accountsResult.success;
      _syncError = allSuccess
          ? null
          : (deleteResult.error ??
              uploadResult.error ??
              downloadResult.error ??
              accountsResult.error);

      _log.info('SyncService',
          '==== Full Sync Complete: ${allSuccess ? "SUCCESS" : "PARTIAL/FAILED"} ====');
      TelemetryService.instance.addBreadcrumb(
        'sync',
        'full_sync_finished',
        data: {
          'success': allSuccess,
          'delete_failures': deleteResult.failedCount ?? 0,
          'upload_failures': uploadResult.failedCount ?? 0,
          'downloaded_count': downloadResult.syncedCount ?? 0,
        },
      );

      notifyListeners();

      return SyncResult(
        success: allSuccess,
        syncedCount: (deleteResult.syncedCount ?? 0) +
            (uploadResult.syncedCount ?? 0) +
            (downloadResult.syncedCount ?? 0),
        failedCount:
            (deleteResult.failedCount ?? 0) + (uploadResult.failedCount ?? 0),
        error: _syncError,
        accountsRefreshed: accountsResult.success,
      );
    } catch (e, stackTrace) {
      _log.error('SyncService', 'Full sync failed with ${e.runtimeType}');
      await TelemetryService.instance.captureHandledException(
        e,
        stackTrace,
        operation: 'sync.full',
      );
      _isSyncing = false;
      _syncError = e.toString();
      notifyListeners();

      return SyncResult(
        success: false,
        error: _syncError,
      );
    }
  }

  /// Auto sync if online - to be called when app regains connectivity
  Future<void> autoSync(
      String accessToken, ConnectivityService connectivityService) async {
    if (connectivityService.isOnline && !_isSyncing) {
      await performFullSync(accessToken);
    }
  }

  void clearSyncError() {
    _syncError = null;
    notifyListeners();
  }
}

class SyncResult {
  final bool success;
  final int? syncedCount;
  final int? failedCount;
  final String? error;

  /// For a full sync: whether the account cache was rewritten from the
  /// server, which can happen even when an earlier step failed.
  final bool accountsRefreshed;

  SyncResult({
    required this.success,
    this.syncedCount,
    this.failedCount,
    this.error,
    this.accountsRefreshed = false,
  });
}
