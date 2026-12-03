import 'dart:io';
import 'dart:async';
import 'package:flutter/foundation.dart';
import '../models/account.dart';
import '../services/accounts_service.dart';
import '../services/balance_sheet_service.dart';
import '../services/offline_storage_service.dart';
import '../services/connectivity_service.dart';
import '../services/log_service.dart';
import '../services/widget_bridge_service.dart';

class AccountsProvider with ChangeNotifier {
  final AccountsService _accountsService = AccountsService();
  final BalanceSheetService _balanceSheetService = BalanceSheetService();
  final OfflineStorageService _offlineStorage = OfflineStorageService();
  final LogService _log = LogService.instance;

  List<Account> _accounts = [];
  bool _isLoading = false;
  bool _isInitializing = true;
  String? _errorMessage;
  Map<String, dynamic>? _pagination;
  ConnectivityService? _connectivityService;

  // Summary / net worth data
  String? _netWorthFormatted;
  String? _assetsFormatted;
  String? _liabilitiesFormatted;
  String? _familyCurrency;
  bool _isBalanceSheetStale = false;
  DateTime? _netWorthLoadedAt;
  // Logout epoch the net worth was loaded in (see WidgetBridgeService.epoch).
  int? _netWorthEpoch;

  List<Account> get accounts => _accounts;
  bool get isLoading => _isLoading;
  bool get isInitializing => _isInitializing;
  String? get errorMessage => _errorMessage;
  Map<String, dynamic>? get pagination => _pagination;
  String? get netWorthFormatted => _netWorthFormatted;
  String? get assetsFormatted => _assetsFormatted;
  String? get liabilitiesFormatted => _liabilitiesFormatted;
  String? get familyCurrency => _familyCurrency;
  bool get isBalanceSheetStale => _isBalanceSheetStale;

  /// Net worth to share with the home screen widget: only a current value
  /// loaded since the last logout, never one left over from another account.
  String? get widgetNetWorth =>
      !_isBalanceSheetStale && _netWorthEpoch == WidgetBridgeService.instance.epoch
          ? _netWorthFormatted
          : null;

  /// When [widgetNetWorth] was loaded from the server (null when it is null).
  /// The widget only takes a cached net worth newer than the one it has.
  DateTime? get widgetNetWorthAt => widgetNetWorth == null ? null : _netWorthLoadedAt;

  List<Account> get assetAccounts {
    final assets = _accounts.where((a) => a.isAsset).toList();
    _sortAccounts(assets);
    return assets;
  }

  List<Account> get liabilityAccounts {
    final liabilities = _accounts.where((a) => a.isLiability).toList();
    _sortAccounts(liabilities);
    return liabilities;
  }

  Map<String, double> get assetTotalsByCurrency {
    final totals = <String, double>{};
    for (var account in _accounts.where((a) => a.isAsset)) {
      totals[account.currency] =
          (totals[account.currency] ?? 0.0) + account.balanceAsDouble;
    }
    return totals;
  }

  Map<String, double> get liabilityTotalsByCurrency {
    final totals = <String, double>{};
    for (var account in _accounts.where((a) => a.isLiability)) {
      totals[account.currency] =
          (totals[account.currency] ?? 0.0) + account.balanceAsDouble;
    }
    return totals;
  }

  void setConnectivityService(ConnectivityService service) {
    _connectivityService = service;
  }

  void _sortAccounts(List<Account> accounts) {
    accounts.sort((a, b) {
      // 1. Sort by account type
      int typeComparison = a.accountType.compareTo(b.accountType);
      if (typeComparison != 0) return typeComparison;

      // 2. Sort by currency
      int currencyComparison = a.currency.compareTo(b.currency);
      if (currencyComparison != 0) return currencyComparison;

      // 3. Sort by balance (descending - highest first)
      int balanceComparison = b.balanceAsDouble.compareTo(a.balanceAsDouble);
      if (balanceComparison != 0) return balanceComparison;

      // 4. Sort by name
      return a.name.compareTo(b.name);
    });
  }

  /// Fetch accounts (offline-first approach)
  ///
  /// [cacheIsFresh] means the offline cache was just rewritten from the server
  /// (by a full sync), so it is shared with the widget as current data. Pass
  /// the widget epoch read before that sync as [widgetEpoch].
  Future<bool> fetchAccounts({
    required String accessToken,
    bool forceSync = false,
    bool cacheIsFresh = false,
    int? widgetEpoch,
  }) async {
    _isLoading = true;
    _errorMessage = null;
    notifyListeners();

    // Read before any awaits, so a logout during the fetch drops these writes.
    final epoch = widgetEpoch ?? WidgetBridgeService.instance.epoch;
    unawaited(WidgetBridgeService.instance.pushConfig(sinceEpoch: epoch));

    try {
      // Always load from local storage first for instant display
      final cachedAccounts = await _offlineStorage.getAccounts();
      var fetchedFromServer = cacheIsFresh;
      // After a full sync even an empty cache is the server's answer.
      if (cachedAccounts.isNotEmpty || cacheIsFresh) {
        _accounts = cachedAccounts;
        _isInitializing = false;
        notifyListeners();
      }

      // If online and (force sync, no cached data, a cache that may be the
      // truncated first page older versions saved, or a widget that only
      // takes server data after a logout), fetch from server
      final isOnline = _connectivityService?.isOnline ?? false;
      final maybeTruncated =
          cachedAccounts.length == AccountsService.legacyPageSize;
      final widgetNeedsServer =
          await WidgetBridgeService.instance.wantsServerAccounts();
      if (isOnline &&
          !cacheIsFresh &&
          (forceSync ||
              cachedAccounts.isEmpty ||
              maybeTruncated ||
              widgetNeedsServer)) {
        final result = await _accountsService.getAllAccounts(
          accessToken: accessToken,
        );
        // Started before a logout: drop it, so it can't refill the cache or
        // the widget with the previous account's data.
        bool stillCurrent() => epoch == WidgetBridgeService.instance.epoch;
        if (!stillCurrent()) {
          _isLoading = false;
          notifyListeners();
          return false;
        }

        if (result['success'] == true && result.containsKey('accounts')) {
          final serverAccounts =
              (result['accounts'] as List<dynamic>?)?.cast<Account>() ?? [];

          // Save to local cache in one transaction; the logout check is
          // repeated right before the write.
          if (!await _offlineStorage.replaceAccounts(
            serverAccounts,
            stillValid: stillCurrent,
          )) {
            _isLoading = false;
            notifyListeners();
            return false;
          }
          _pagination = result['pagination'] as Map<String, dynamic>?;

          // Update in-memory accounts
          _accounts = serverAccounts;
          _errorMessage = null;
          fetchedFromServer = true;
        } else {
          // If server fetch failed but we have cached data, that's OK
          if (_accounts.isEmpty) {
            _errorMessage =
                result['error'] as String? ?? 'Failed to fetch accounts';
          }
        }
      } else if (!isOnline && _accounts.isEmpty) {
        _errorMessage =
            'You are offline. Please connect to the internet to load accounts.';
      }

      // Fetch balance sheet independently — works even with cached accounts
      if (isOnline) {
        await _fetchBalanceSheet(accessToken, epoch);
      }

      // Cached accounts are shared too, so the widget has data even when it
      // can't fetch on its own; they never replace newer widget data. A server
      // result is always shared, even when empty, so removed accounts leave
      // the widget too.
      if (fetchedFromServer || _accounts.isNotEmpty) {
        unawaited(WidgetBridgeService.instance.syncAccounts(
          _accounts,
          fromServer: fetchedFromServer,
          netWorth: widgetNetWorth,
          netWorthAt: widgetNetWorthAt,
          sinceEpoch: epoch,
        ));
      }

      _isLoading = false;
      _isInitializing = false;
      notifyListeners();
      return _accounts.isNotEmpty;
    } catch (e) {
      _log.error(
        'AccountsProvider',
        'fetchAccounts failed with ${e.runtimeType}',
      );
      // If we have cached accounts, show them even if sync fails
      if (_accounts.isEmpty) {
        // Provide more specific error messages based on exception type
        if (e is SocketException) {
          _errorMessage =
              'Network error. Please check your internet connection and try again.';
        } else if (e is TimeoutException) {
          _errorMessage =
              'Request timed out. Please check your connection and try again.';
        } else if (e is FormatException) {
          _errorMessage = 'Server response error. Please try again later.';
        } else if (e.toString().contains('401') ||
            e.toString().contains('unauthorized')) {
          _errorMessage = 'unauthorized';
        } else if (e.toString().contains('HandshakeException') ||
            e.toString().contains('certificate') ||
            e.toString().contains('SSL')) {
          _errorMessage =
              'Secure connection error. Please check your internet connection and try again.';
        } else {
          _errorMessage = 'Something went wrong. Please try again.';
        }
      }
      _isLoading = false;
      _isInitializing = false;
      notifyListeners();
      return _accounts.isNotEmpty;
    }
  }

  /// Fetches balance sheet data and updates formatted net worth, assets,
  /// and liabilities values for display. On failure, marks the existing
  /// values as stale rather than clearing them. A result that arrives after a
  /// logout ([epoch] changed) is dropped, so it can't reach the next account.
  Future<void> _fetchBalanceSheet(String accessToken, int epoch) async {
    try {
      final result =
          await _balanceSheetService.getBalanceSheet(accessToken: accessToken);
      if (epoch != WidgetBridgeService.instance.epoch) return;
      if (result['success'] == true) {
        _familyCurrency = result['currency'] as String?;
        final netWorth = result['net_worth'] as Map<String, dynamic>?;
        final assets = result['assets'] as Map<String, dynamic>?;
        final liabilities = result['liabilities'] as Map<String, dynamic>?;
        _netWorthFormatted = netWorth?['formatted'] as String?;
        _assetsFormatted = assets?['formatted'] as String?;
        _liabilitiesFormatted = liabilities?['formatted'] as String?;
        _isBalanceSheetStale = false;
        _netWorthLoadedAt = DateTime.now();
        _netWorthEpoch = epoch;
      } else {
        // Keep existing values but mark as stale
        if (_netWorthFormatted != null) {
          _isBalanceSheetStale = true;
        }
      }
    } catch (e) {
      _log.error(
        'AccountsProvider',
        'Balance sheet fetch failed with ${e.runtimeType}',
      );
      // Keep existing values but mark as stale
      if (_netWorthFormatted != null) {
        _isBalanceSheetStale = true;
      }
    }
  }

  void clearAccounts() {
    _accounts = [];
    _pagination = null;
    _errorMessage = null;
    _isInitializing = true;
    _netWorthFormatted = null;
    _assetsFormatted = null;
    _liabilitiesFormatted = null;
    _familyCurrency = null;
    _isBalanceSheetStale = false;
    _netWorthLoadedAt = null;
    _netWorthEpoch = null;
    notifyListeners();
  }

  void clearError() {
    _errorMessage = null;
    notifyListeners();
  }
}
