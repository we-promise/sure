import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/account.dart';
import '../models/transaction.dart';
import '../models/offline_transaction.dart';
import '../providers/auth_provider.dart';
import '../providers/categories_provider.dart';
import '../providers/transaction_splits_provider.dart';
import '../providers/transactions_provider.dart';
import '../screens/transaction_edit_screen.dart';
import '../screens/transaction_form_screen.dart';
import '../widgets/account_detail_header.dart';
import '../widgets/category_filter.dart';
import '../widgets/transaction_list_tile.dart';
import '../providers/privacy_provider.dart';
import '../utils/split_list_grouping.dart';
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

  @override
  void initState() {
    super.initState();
    _loadTransactions();
    _loadCategories();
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

  Future<void> _loadTransactions() async {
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
              onRefresh: _loadTransactions,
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
                            onPressed: _loadTransactions,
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
              onRefresh: _loadTransactions,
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
            onRefresh: _loadTransactions,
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
                  child: TransactionListTile(
                    transaction: transaction,
                    flipSign: widget.account.isAsset || widget.account.isLiability,
                    hideAmounts: hideAmounts,
                    categoryLabel: transaction.categoryName == null
                        ? null
                        : _getCategoryDisplayName(transaction.categoryId, transaction.categoryName) ?? '',
                    isSplitParent: isSplitParent,
                    isSplitChild: isSplitChild,
                    grouped: entry.grouped,
                    selectionMode: _isSelectionMode,
                    selected: isSelected,
                    onToggleSelected: transaction.id != null
                        ? () => _toggleTransactionSelection(transaction.id!)
                        : null,
                    onEdit: () => _editTransaction(transaction),
                    onUndo: () => _undoTransaction(transaction),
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
        onPressed: _showAddTransactionForm,
        child: const Icon(Icons.add),
      ),
    );
  }
}
