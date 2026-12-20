import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/account.dart';
import '../models/transaction.dart';
import '../models/offline_transaction.dart';
import '../models/receipt_scan.dart';
import '../providers/accounts_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/categories_provider.dart';
import '../providers/transaction_splits_provider.dart';
import '../providers/transactions_provider.dart';
import '../screens/receipt_capture_screen.dart';
import '../screens/transaction_edit_screen.dart';
import '../screens/transaction_form_screen.dart';
import '../widgets/account_detail_header.dart';
import '../widgets/category_filter.dart';
import '../widgets/receipt_status_chip.dart';
import '../widgets/sync_status_badge.dart';
import '../services/log_service.dart';
import '../theme/sure_tokens.dart';
import '../providers/privacy_provider.dart';
import '../utils/amount_parser.dart';
import '../utils/money_masker.dart';
import '../utils/split_list_grouping.dart';
import '../widgets/money_text.dart';
import '../widgets/transaction_split_section.dart' show SplitBadge;
import '../l10n/app_localizations.dart';

class TransactionsListScreen extends StatefulWidget {
  final Account account;

  const TransactionsListScreen({
    super.key,
    required this.account,
  });

  @override
  State<TransactionsListScreen> createState() => _TransactionsListScreenState();
}

class _TransactionsListScreenState extends State<TransactionsListScreen> {
  bool _isSelectionMode = false;
  final Set<String> _selectedTransactions = {};
  Set<String> _selectedCategoryIds = {};
  Timer? _receiptPoll;
  DateTime? _receiptPollStarted;
  // Receipts the server accepted that no refresh has listed yet. They keep
  // the list polling, so a refresh that failed just after the upload is
  // retried rather than leaving the list without the new transaction.
  final Set<String> _awaitedScanIds = {};

  static const _receiptPollInterval = Duration(seconds: 5);
  static const _receiptPollLimit = Duration(minutes: 2);

  @override
  void initState() {
    super.initState();
    _loadTransactions();
    _loadCategories();
  }

  @override
  void dispose() {
    _receiptPoll?.cancel();
    super.dispose();
  }

  // Receipts are read on the server after upload; refresh until every
  // uploaded receipt is listed and none of the listed transactions is still
  // processing, for at most two minutes.
  void _scheduleReceiptPoll() {
    final transactions = context.read<TransactionsProvider>().transactions;
    _awaitedScanIds.removeWhere((scanId) => transactions
        .any((transaction) => transaction.receipt?.scanId == scanId));
    final processing = _awaitedScanIds.isNotEmpty ||
        transactions.any((transaction) => transaction.receiptProcessing);
    if (!processing) {
      _receiptPoll?.cancel();
      _receiptPollStarted = null;
      return;
    }

    _receiptPollStarted ??= DateTime.now();
    if (DateTime.now().difference(_receiptPollStarted!) > _receiptPollLimit) return;

    _receiptPoll?.cancel();
    _receiptPoll = Timer(_receiptPollInterval, () {
      if (mounted) _loadTransactions(forceSync: true, background: true);
    });
  }

  // Parse and display amount information
  // Amount is a currency-formatted string returned by the API (e.g. may include
  // currency symbol, grouping separators, locale-dependent decimal separator,
  // and a sign either before or after the symbol)
  Map<String, dynamic> _getAmountDisplayInfo(
    String amount,
    bool isAsset,
    bool isLiability,
  ) {
    try {
      final parsed = AmountParser.parse(amount);
      var numericValue = parsed.value;

      // For asset and liability accounts, flip the sign to match accounting conventions
      if (isAsset || isLiability) {
        numericValue = -numericValue;
      }

      // Determine if the final value is positive
      bool isPositive = numericValue >= 0;
      final trend = isPositive ? MoneyTrend.inflow : MoneyTrend.outflow;

      return {
        'isPositive': isPositive,
        'displayAmount': parsed.displayText,
        'trend': trend,
        'color': SureMoney.color(context, trend),
        'icon': isPositive ? Icons.arrow_upward : Icons.arrow_downward,
        'prefix': isPositive ? '' : '-',
      };
    } on FormatException {
      LogService.instance.error('TransactionsListScreen', 'Failed to parse transaction amount');
      return {
        'isPositive': true,
        'displayAmount': amount,
        'trend': MoneyTrend.neutral,
        'color': SureMoney.color(context, MoneyTrend.neutral),
        'icon': Icons.help_outline,
        'prefix': '',
      };
    }
  }

  Future<void> _loadCategories() async {
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final categoriesProvider = Provider.of<CategoriesProvider>(context, listen: false);
    final accessToken = await authProvider.getValidAccessToken();
    if (accessToken != null) {
      await categoriesProvider.fetchCategories(accessToken: accessToken);
    }
  }

  String? _getCategoryDisplayName(String? categoryId, String? fallbackName) {
    if (categoryId == null) return fallbackName;
    final categoriesProvider = Provider.of<CategoriesProvider>(context);
    for (final cat in categoriesProvider.categories) {
      if (cat.id == categoryId) return cat.displayName;
    }
    return fallbackName;
  }

  List<OfflineTransaction> _getFilteredTransactions(List<OfflineTransaction> transactions) {
    if (_selectedCategoryIds.isEmpty) return transactions;
    return transactions.where((t) =>
      t.categoryId != null && _selectedCategoryIds.contains(t.categoryId)
    ).toList();
  }

  // forceSync: fetch from the server even when transactions are cached, for refreshes that
  // wait on the server (a receipt being read, one just uploaded, a pull to refresh).
  // background: keep the rows on screen instead of the loading spinner.
  Future<void> _loadTransactions({bool forceSync = false, bool background = false}) async {
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final transactionsProvider = Provider.of<TransactionsProvider>(context, listen: false);

    final accessToken = await authProvider.getValidAccessToken();
    if (accessToken == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(AppLocalizations.of(context).transactionsListAuthFailed),
            backgroundColor: Colors.red,
          ),
        );
      }
      return;
    }

    await transactionsProvider.fetchTransactions(
      accessToken: accessToken,
      accountId: widget.account.id,
      forceSync: forceSync,
      background: background,
    );
    if (!mounted) return;

    // The index flags split parents, so only those need a split lookup to
    // group their children under them; other rows cost no extra request.
    final splits =
        Provider.of<TransactionSplitsProvider>(context, listen: false);
    unawaited(splits.loadFlaggedParents(
      accessToken: accessToken,
      transactionIds: [
        for (final t in transactionsProvider.offlineTransactions)
          if (t.splitParent == true && t.id != null) t.id!,
      ],
    ));
    _scheduleReceiptPoll();
  }

  // An explicit refresh asks the server, and gives receipts still being read
  // a new polling window.
  Future<void> _refresh() {
    _receiptPollStarted = null;
    return _loadTransactions(forceSync: true);
  }

  /// Ids of cached rows the transactions index flags as split parents.
  Set<String> _flaggedSplitParents() {
    final transactions =
        Provider.of<TransactionsProvider>(context, listen: false)
            .offlineTransactions;
    return {
      for (final t in transactions)
        if (t.splitParent == true && t.id != null) t.id!,
    };
  }

  void _toggleSelectionMode() {
    setState(() {
      _isSelectionMode = !_isSelectionMode;
      if (!_isSelectionMode) {
        _selectedTransactions.clear();
      }
    });
  }

  /// Split parents and children can't be deleted like plain transactions: the
  /// server refuses a child, and deleting a parent cascades to its children,
  /// which this list would keep showing. Point the user at "Unsplit" instead.
  ///
  /// Rows the index flags as split parents are blocked straight away, even
  /// offline. Split children carry no flag, so every other row is checked
  /// with [TransactionSplitsProvider.checkBeforeDelete], and a lookup that
  /// fails while online blocks the delete.
  Future<bool> _blockSplitDelete(
    String? transactionId, {
    bool fresh = false,
  }) async {
    if (transactionId == null) return false;
    return _blockSplitDeletes([transactionId], fresh: fresh);
  }

  /// Checks every id in [transactionIds] and returns true (after telling the
  /// user why) when any of them must not be deleted. Split rows are dropped
  /// from the selection, since they can never be bulk-deleted.
  Future<bool> _blockSplitDeletes(
    List<String> transactionIds, {
    bool fresh = false,
  }) async {
    if (transactionIds.isEmpty) return false;
    final splits =
        Provider.of<TransactionSplitsProvider>(context, listen: false);
    final auth = Provider.of<AuthProvider>(context, listen: false);
    final flagged = _flaggedSplitParents();
    final token = splits.isOnline ? await auth.getValidAccessToken() : null;
    if (!mounted) return true;

    final statuses = await Future.wait(
      transactionIds.map(
        (id) => flagged.contains(id)
            ? Future.value(SplitDeleteStatus.split)
            : splits.checkBeforeDelete(
                accessToken: token,
                transactionId: id,
                fresh: fresh,
              ),
      ),
    );
    if (!mounted) return true;

    final splitIds = <String>[
      for (var i = 0; i < transactionIds.length; i++)
        if (statuses[i] == SplitDeleteStatus.split) transactionIds[i],
    ];
    final anyUnknown = statuses.contains(SplitDeleteStatus.unknown);
    if (splitIds.isEmpty && !anyUnknown) return false;

    final l = AppLocalizations.of(context);
    if (splitIds.isNotEmpty && _selectedTransactions.any(splitIds.contains)) {
      setState(() => _selectedTransactions.removeAll(splitIds));
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          splitIds.isNotEmpty
              ? l.transactionsListSplitDeleteBlocked
              : l.transactionsListSplitStatusUnknown,
        ),
      ),
    );
    return true;
  }

  /// Rows whose split lookup is in flight; a repeat tap on one is ignored so a
  /// double tap can't select and then deselect it.
  final Set<String> _selectionLookups = {};

  Future<void> _toggleTransactionSelection(String transactionId) async {
    if (_selectionLookups.contains(transactionId)) return;
    // Decide select or deselect before the lookup, so the outcome doesn't
    // depend on the state after the await.
    final selecting = !_selectedTransactions.contains(transactionId);
    if (selecting) {
      // Selecting is for deleting, so check against the server now; the delete
      // re-checks only rows still unconfirmed (selected offline, say), which
      // keeps a bulk delete from issuing one lookup per row twice.
      _selectionLookups.add(transactionId);
      final bool blocked;
      try {
        blocked = await _blockSplitDelete(transactionId, fresh: true);
      } finally {
        _selectionLookups.remove(transactionId);
      }
      if (blocked) return;
    }
    // The lookup can take a round trip; the user may have left selection mode.
    if (!mounted || (selecting && !_isSelectionMode)) return;
    setState(() {
      if (selecting) {
        _selectedTransactions.add(transactionId);
      } else {
        _selectedTransactions.remove(transactionId);
      }
    });
  }

  Future<void> _deleteSelectedTransactions() async {
    if (_selectedTransactions.isEmpty) return;
    final l = AppLocalizations.of(context);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        final dl = AppLocalizations.of(context);
        return AlertDialog(
          title: Text(dl.transactionsListDeleteMultiTitle),
          content: Text(dl.transactionsListDeleteMultiContent),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(dl.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: Text(dl.commonDelete),
            ),
          ],
        );
      },
    );

    if (confirmed != true || !mounted) return;

    // Re-check at delete time: a row selected offline (or whose lookup has
    // not succeeded) is looked up now, and known splits are refused.
    if (await _blockSplitDeletes(_selectedTransactions.toList())) {
      return;
    }
    if (!mounted || _selectedTransactions.isEmpty) return;

    final count = _selectedTransactions.length;
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final transactionsProvider = Provider.of<TransactionsProvider>(context, listen: false);

    final accessToken = await authProvider.getValidAccessToken();
    if (accessToken != null) {
      final success = await transactionsProvider.deleteMultipleTransactions(
        accessToken: accessToken,
        transactionIds: _selectedTransactions.toList(),
      );

      if (mounted) {
        if (success) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(l.transactionsListDeletedMulti(count)),
              backgroundColor: Colors.green,
            ),
          );
          setState(() {
            _selectedTransactions.clear();
            _isSelectionMode = false;
          });
        } else {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(l.transactionsListDeleteFailed),
              backgroundColor: Colors.red,
            ),
          );
        }
      }
    }
  }

  Future<void> _undoTransaction(OfflineTransaction transaction) async {
    final l = AppLocalizations.of(context);
    final transactionsProvider = Provider.of<TransactionsProvider>(context, listen: false);
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final isPending = transaction.syncStatus == SyncStatus.pending;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        final dl = AppLocalizations.of(context);
        return AlertDialog(
          title: Text(dl.transactionsListUndoTitle),
          content: Text(
            isPending
                ? dl.transactionsListUndoRemovePending
                : dl.transactionsListUndoRestoreConfirm,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(dl.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(dl.commonUndo),
            ),
          ],
        );
      },
    );

    if (confirmed != true) return;

    final success = await transactionsProvider.undoPendingTransaction(
      localId: transaction.localId,
      syncStatus: transaction.syncStatus,
    );

    if (mounted) {
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text(
            success
                ? (isPending
                    ? l.transactionsListUndoPendingRemoved
                    : l.transactionsListUndoRestored)
                : l.transactionsListUndoFailed,
          ),
          backgroundColor: success ? Colors.green : Colors.red,
        ),
      );
    }
  }

  Future<void> _editTransaction(OfflineTransaction transaction) async {
    final updated = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => TransactionEditScreen(transaction: transaction),
      ),
    );

    if (updated == true && mounted) {
      await _loadTransactions();
    }
  }

  Future<bool> _confirmAndDeleteTransaction(Transaction transaction) async {
    if (transaction.id == null) return false;
    if (await _blockSplitDelete(transaction.id, fresh: true)) return false;
    if (!mounted) return false;

    // Show confirmation dialog
    // Capture providers and localizations before async gap
    final l = AppLocalizations.of(context);
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final transactionsProvider = Provider.of<TransactionsProvider>(context, listen: false);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        final dl = AppLocalizations.of(context);
        return AlertDialog(
          title: Text(dl.transactionsListDeleteTitle),
          content: Text(dl.transactionsListDeleteSingleContent(transaction.name)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(dl.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              style: TextButton.styleFrom(foregroundColor: Colors.red),
              child: Text(dl.commonDelete),
            ),
          ],
        );
      },
    );

    if (confirmed != true) return false;

    // Perform the deletion
    final accessToken = await authProvider.getValidAccessToken();

    if (accessToken == null) {
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text(l.transactionsListDeleteNoToken),
          backgroundColor: Colors.red,
        ),
      );
      return false;
    }

    final success = await transactionsProvider.deleteTransaction(
      accessToken: accessToken,
      transactionId: transaction.id!,
    );

    if (mounted) {
      scaffoldMessenger.showSnackBar(
        SnackBar(
          content: Text(
            success
                ? l.transactionsListDeletedSuccess
                : l.transactionsListSingleDeleteFailed,
          ),
          backgroundColor: success ? Colors.green : Colors.red,
        ),
      );
    }

    return success;
  }

  void _showAddMenu() {
    final l = AppLocalizations.of(context);
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_note),
              title: Text(l.addTransactionOption),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _showAddTransactionForm();
              },
            ),
            ListTile(
              leading: const Icon(Icons.receipt_long_outlined),
              title: Text(l.receiptScanTitle),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _showReceiptCapture();
              },
            ),
          ],
        ),
      ),
    );
  }

  void _showReceiptCapture() {
    final accounts = context.read<AccountsProvider>().accounts;
    // No refresh on return: [_receiptUploaded] fetches once the server has
    // the receipt, also when the screen closed while the upload ran.
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ReceiptCaptureScreen(
        accounts: accounts.isEmpty ? [widget.account] : accounts,
        initialAccountId: widget.account.id,
        onUploaded: _receiptUploaded,
      ),
    ));
  }

  void _receiptUploaded(ReceiptScan scan) {
    if (!mounted || scan.accountId != widget.account.id) return;
    // A new receipt gets its own polling window, even after an earlier one ran out.
    _receiptPollStarted = null;
    _awaitedScanIds.add(scan.id);
    _loadTransactions(forceSync: true, background: true);
  }

  void _showAddTransactionForm() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => TransactionFormScreen(account: widget.account),
    ).then((_) {
      if (mounted) {
        _loadTransactions();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final hideAmounts = context.watch<PrivacyProvider>().hidden;

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.account.name),
        actions: [
          if (_isSelectionMode)
            IconButton(
              icon: const Icon(Icons.delete),
              onPressed: _selectedTransactions.isEmpty ? null : _deleteSelectedTransactions,
            ),
          IconButton(
            icon: Icon(_isSelectionMode ? Icons.close : Icons.checklist),
            onPressed: _toggleSelectionMode,
          ),
        ],
      ),
      body: Column(
        children: [
          AccountDetailHeader(account: widget.account),
          Expanded(
            child: Consumer<TransactionsProvider>(
              builder: (context, transactionsProvider, child) {
          if (transactionsProvider.isLoading) {
            return const Center(child: CircularProgressIndicator());
          }

          if (transactionsProvider.error != null) {
            return RefreshIndicator(
              onRefresh: _refresh,
              child: CustomScrollView(
                slivers: [
                  SliverFillRemaining(
                    child: Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.error_outline, size: 48, color: Colors.red),
                          const SizedBox(height: 16),
                          Text(
                            transactionsProvider.error!,
                            style: const TextStyle(color: Colors.red),
                          ),
                          const SizedBox(height: 16),
                          ElevatedButton(
                            onPressed: _refresh,
                            child: Text(l.transactionsListRetry),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          final allTransactions = transactionsProvider.offlineTransactions;

          if (allTransactions.isEmpty) {
            return RefreshIndicator(
              onRefresh: _refresh,
              child: CustomScrollView(
                slivers: [
                  SliverFillRemaining(
                    child: Center(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.receipt_long_outlined,
                            size: 64,
                            color: colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                          ),
                          const SizedBox(height: 16),
                          Text(
                            l.transactionsListNoTransactionsYet,
                            style: TextStyle(
                              fontSize: 16,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            l.transactionsListEmptyAddFirst,
                            style: TextStyle(
                              fontSize: 14,
                              color: colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          final transactions = _getFilteredTransactions(allTransactions);
          // Group known split children under their parent, like the web list.
          final splits = context.watch<TransactionSplitsProvider>();
          final flaggedParents = {
            for (final t in transactions)
              if (t.splitParent == true && t.id != null) t.id!,
          };
          final entries = groupSplitEntries<OfflineTransaction>(
            transactions,
            idOf: (t) => t.id,
            childIdsOf: (id) => splitChildIdsForList(
              id,
              splits: splits,
              flaggedParents: flaggedParents,
            ),
            parentIdOf: splits.parentIdFor,
          );

          return RefreshIndicator(
            onRefresh: _refresh,
            child: Column(
              children: [
                Consumer<CategoriesProvider>(
                  builder: (context, categoriesProvider, _) {
                    if (categoriesProvider.isLoading || categoriesProvider.categories.isEmpty) {
                      return const SizedBox.shrink();
                    }
                    return Padding(
                      padding: const EdgeInsets.only(top: 8, bottom: 4),
                      child: CategoryFilter(
                        availableCategories: categoriesProvider.categories,
                        selectedCategoryIds: _selectedCategoryIds,
                        onSelectionChanged: (categoryIds) {
                          setState(() {
                            _selectedCategoryIds = categoryIds;
                          });
                        },
                      ),
                    );
                  },
                ),
                Expanded(
                  child: transactions.isEmpty
                    ? ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        children: [
                          SizedBox(
                            height: MediaQuery.of(context).size.height * 0.4,
                            child: Center(
                              child: Text(
                                l.transactionsListNoCategoryMatch,
                                style: TextStyle(color: colorScheme.onSurfaceVariant),
                              ),
                            ),
                          ),
                        ],
                      )
                    : ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: entries.length,
              itemBuilder: (context, index) {
                final entry = entries[index];
                final transaction = entry.item;
                final isSplitParent = entry.role == SplitRole.parent;
                final isSplitChild = entry.role == SplitRole.child;
                final isSelected = transaction.id != null &&
                    _selectedTransactions.contains(transaction.id);
                final isPending = transaction.syncStatus == SyncStatus.pending;
                final isPendingDelete = transaction.syncStatus == SyncStatus.pendingDelete;
                final isFailed = transaction.syncStatus == SyncStatus.failed;
                final hasPendingStatus = isPending || isPendingDelete;

                // Compute display info once to avoid duplicate parsing
                final displayInfo = _getAmountDisplayInfo(
                  transaction.amount,
                  widget.account.isAsset,
                  widget.account.isLiability,
                );

                return Dismissible(
                  key: Key(transaction.id ?? 'transaction_$index'),
                  direction: _isSelectionMode
                      ? DismissDirection.none
                      : DismissDirection.endToStart,
                  background: Container(
                    alignment: Alignment.centerRight,
                    padding: const EdgeInsets.only(right: 20),
                    decoration: BoxDecoration(
                      color: Colors.red,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Icon(Icons.delete, color: Colors.white),
                  ),
                  confirmDismiss: (direction) => _confirmAndDeleteTransaction(transaction),
                  child: Opacity(
                    // Split parents are dimmed: their children carry the amounts.
                    opacity: hasPendingStatus || isSplitParent ? 0.5 : 1.0,
                    child: Card(
                      margin: EdgeInsets.only(
                        bottom: 12,
                        left: entry.grouped ? 24 : 0,
                      ),
                      child: InkWell(
                        onTap: _isSelectionMode && transaction.id != null
                            ? () => _toggleTransactionSelection(transaction.id!)
                            : null,
                        borderRadius: BorderRadius.circular(12),
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Row(
                            children: [
                            if (_isSelectionMode)
                              Padding(
                                padding: const EdgeInsets.only(right: 12),
                                child: Checkbox(
                                  value: isSelected,
                                  onChanged: transaction.id != null
                                      ? (value) => _toggleTransactionSelection(transaction.id!)
                                      : null,
                                ),
                              ),
                            Container(
                              width: 48,
                              height: 48,
                              decoration: BoxDecoration(
                                color: (displayInfo['color'] as Color).withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Icon(
                                displayInfo['icon'] as IconData,
                                color: displayInfo['color'] as Color,
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Flexible(
                                        child: Text(
                                          transaction.name,
                                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                                fontWeight: SureTokens.weightMedium,
                                              ),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      if (isSplitParent) ...[
                                        const SizedBox(width: 8),
                                        SplitBadge(label: l.splitBadge),
                                      ] else if (isSplitChild && !entry.grouped) ...[
                                        const SizedBox(width: 4),
                                        Icon(
                                          Icons.call_split,
                                          size: 14,
                                          color: colorScheme.onSurfaceVariant,
                                        ),
                                      ],
                                      if (transaction.categoryName != null) ...[
                                        const SizedBox(width: 8),
                                        Flexible(
                                          flex: 0,
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                            decoration: BoxDecoration(
                                              color: colorScheme.primaryContainer.withValues(alpha: 0.5),
                                              borderRadius: BorderRadius.circular(12),
                                              border: Border.all(
                                                color: colorScheme.primary.withValues(alpha: 0.3),
                                              ),
                                            ),
                                            child: Text(
                                              _getCategoryDisplayName(transaction.categoryId, transaction.categoryName) ?? '',
                                              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                                    color: colorScheme.onPrimaryContainer,
                                                    fontWeight: SureTokens.weightMedium,
                                                  ),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    transaction.date,
                                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                          color: colorScheme.onSurfaceVariant,
                                        ),
                                  ),
                                  if (transaction.receiptProcessing || transaction.receiptNeedsReview || transaction.receiptFailed) ...[
                                    const SizedBox(height: 4),
                                    ReceiptStatusChip(transaction: transaction),
                                  ],
                                  if (transaction.merchantName != null ||
                                      transaction.tagNames.isNotEmpty) ...[
                                    const SizedBox(height: 4),
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      children: [
                                        if (transaction.merchantName != null)
                                          Chip(
                                            label: Text(transaction.merchantName!),
                                            visualDensity: VisualDensity.compact,
                                          ),
                                        ...transaction.tagNames
                                            .where((name) => name.isNotEmpty)
                                            .map(
                                              (name) => Chip(
                                                label: Text(name),
                                                visualDensity:
                                                    VisualDensity.compact,
                                              ),
                                            ),
                                      ],
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (hasPendingStatus || isFailed)
                                      Padding(
                                        padding: const EdgeInsets.only(right: 8),
                                        child: SyncStatusBadge(
                                          syncStatus: transaction.syncStatus,
                                          compact: true,
                                        ),
                                      ),
                                    if (!_isSelectionMode &&
                                        transaction.syncStatus ==
                                            SyncStatus.synced)
                                      SizedBox(
                                        width: 36,
                                        height: 36,
                                        child: IconButton(
                                          icon: const Icon(Icons.edit),
                                          tooltip: l.transactionsListEditTooltip,
                                          visualDensity: VisualDensity.compact,
                                          padding: EdgeInsets.zero,
                                          onPressed: () =>
                                              _editTransaction(transaction),
                                        ),
                                      ),
                                    Flexible(
                                      child: MoneyText(
                                        MoneyMasker.mask(
                                          '${displayInfo['prefix']}${displayInfo['displayAmount']}',
                                          hidden: hideAmounts,
                                        ),
                                        trend: displayInfo['trend'] as MoneyTrend,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                              fontWeight: SureTokens.weightMedium,
                                            ),
                                      ),
                                    ),
                                  ],
                                ),
                                if (hasPendingStatus) ...[
                                  const SizedBox(height: 4),
                                  InkWell(
                                    onTap: () => _undoTransaction(transaction),
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      decoration: BoxDecoration(
                                        color: Colors.blue.withValues(alpha: 0.1),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: Colors.blue.withValues(alpha: 0.3),
                                          width: 1,
                                        ),
                                      ),
                                      child: const Text(
                                        'Undo',
                                        style: TextStyle(
                                          color: Colors.blue,
                                          fontSize: 11,
                                          fontWeight: SureTokens.weightSemibold,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 4),
                                Text(
                                  transaction.currency,
                                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                        color: colorScheme.onSurfaceVariant,
                                      ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
                ),
              ],
            ),
          );
              },
            ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _showAddMenu,
        child: const Icon(Icons.add),
      ),
    );
  }
}
