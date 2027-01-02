import 'package:flutter/foundation.dart';

import '../providers/accounts_provider.dart';
import '../providers/categories_provider.dart';
import '../providers/chat_provider.dart';
import '../providers/merchants_provider.dart';
import '../providers/tags_provider.dart';
import '../providers/transaction_splits_provider.dart';
import '../providers/transactions_provider.dart';
import 'log_service.dart';
import 'offline_storage_service.dart';

/// Clears data that belongs to the authenticated user while preserving
/// device-level configuration such as the backend URL, theme, privacy mode,
/// device id, biometric preference, and custom proxy headers.
class SessionCleanupService {
  SessionCleanupService({
    required OfflineStorageService offlineStorage,
    required AccountsProvider accountsProvider,
    required TransactionsProvider transactionsProvider,
    required ChatProvider chatProvider,
    required CategoriesProvider categoriesProvider,
    required MerchantsProvider merchantsProvider,
    required TagsProvider tagsProvider,
    required TransactionSplitsProvider transactionSplitsProvider,
  })  : _clearOfflineData = ((owner, {required discard}) async {
          await offlineStorage.clearSessionCache(owner, discard: discard);
          transactionsProvider.clearOfflineSessionState();
        }),
        _clearMemory = [
          accountsProvider.clearAccounts,
          transactionsProvider.clearSessionMemory,
          chatProvider.clearSessionData,
          categoriesProvider.clear,
          merchantsProvider.clear,
          tagsProvider.clear,
          transactionSplitsProvider.clear,
          LogService.instance.clear,
        ];

  @visibleForTesting
  SessionCleanupService.forTesting({
    required Future<void> Function() clearOfflineData,
    required List<VoidCallback> clearMemory,
  })  : _clearOfflineData = ((_, {required discard}) => clearOfflineData()),
        _clearMemory = clearMemory;

  final Future<void> Function(String? owner, {required bool discard})
      _clearOfflineData;
  final List<VoidCallback> _clearMemory;

  Future<void> clear([String? owner, bool discard = false]) =>
      _clear(includeOfflineData: true, owner: owner, discard: discard);

  Future<void> clearMemory() => _clear(includeOfflineData: false);

  Future<void> _clear({
    required bool includeOfflineData,
    String? owner,
    bool discard = false,
  }) async {
    Object? firstError;
    StackTrace? firstStackTrace;

    // Drop tokens and cached models first so no stale information remains
    // visible while the persistent database is being cleared.
    for (final clearMemory in _clearMemory) {
      try {
        clearMemory();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    if (includeOfflineData) {
      try {
        await _clearOfflineData(owner, discard: discard);
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }
}
