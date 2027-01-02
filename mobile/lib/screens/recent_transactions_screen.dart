import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../models/account.dart';
import '../models/offline_transaction.dart';
import '../providers/transactions_provider.dart';
import '../providers/accounts_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/categories_provider.dart';
import '../providers/privacy_provider.dart';
import '../widgets/transaction_list_tile.dart';
import '../l10n/app_localizations.dart';
import 'transaction_edit_screen.dart';

class RecentTransactionsScreen extends StatefulWidget {
  const RecentTransactionsScreen({super.key, required this.limit});

  /// How many of the most recent transactions to show. Owned by the shell so
  /// the limit filter can live in its single app bar; see [limitFilterAction].
  final int limit;

  static const List<int> limitOptions = [10, 20, 50, 100];

  /// Builds the app-bar filter the shell renders while this screen is active.
  /// Kept here so the limit's option list and localized labels stay colocated
  /// with the screen that consumes the chosen value.
  static Widget limitFilterAction({
    required BuildContext context,
    required int limit,
    required ValueChanged<int> onChanged,
  }) {
    final l = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    return PopupMenuButton<int>(
      initialValue: limit,
      icon: const Icon(Icons.filter_list),
      tooltip: l.recentTransactionsDisplayLimit,
      onSelected: onChanged,
      itemBuilder: (context) => limitOptions.map((option) {
        return PopupMenuItem<int>(
          value: option,
          child: Row(
            children: [
              if (option == limit)
                Icon(Icons.check, color: colorScheme.primary, size: 20)
              else
                const SizedBox(width: 20),
              const SizedBox(width: 8),
              Text(l.recentTransactionsShowN(option)),
            ],
          ),
        );
      }).toList(),
    );
  }

  @override
  State<RecentTransactionsScreen> createState() =>
      RecentTransactionsScreenState();
}

class RecentTransactionsScreenState extends State<RecentTransactionsScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadInitialData());
  }

  /// Reloads the all-account snapshot this screen shows. The shell keeps it
  /// resident and shares one [TransactionsProvider], so the published list may
  /// have been narrowed by a write elsewhere, and another destination's sync
  /// (e.g. Calendar loading an account) may have written rows to storage that
  /// the published list does not include yet. Reloading unfiltered restores
  /// the scope and picks up those rows. The shell calls this on reactivation.
  Future<void> refreshOnActivation() async {
    final accessToken =
        await context.read<AuthProvider>().getValidAccessToken();
    if (!mounted || accessToken == null) return;
    await context
        .read<TransactionsProvider>()
        .fetchTransactions(accessToken: accessToken);
  }

  /// Gets the access token once for both loads: the server rotates refresh
  /// tokens, so two parallel refreshes of an expired token would make the
  /// second one fail and log the user out.
  Future<void> _loadInitialData() async {
    final transactionsProvider = context.read<TransactionsProvider>();
    final categoriesProvider = context.read<CategoriesProvider>();
    final accessToken =
        await context.read<AuthProvider>().getValidAccessToken();
    if (accessToken == null) return;

    await Future.wait([
      transactionsProvider.fetchTransactions(accessToken: accessToken),
      categoriesProvider.fetchCategories(accessToken: accessToken),
    ]);
  }

  // The provider reloads the list this screen shows after a save, so there
  // is nothing to refresh when the editor closes.
  void _editTransaction(OfflineTransaction transaction) {
    Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (context) => TransactionEditScreen(transaction: transaction),
      ),
    );
  }

  Future<void> _refreshTransactions() async {
    final authProvider = context.read<AuthProvider>();
    final transactionsProvider = context.read<TransactionsProvider>();

    final accessToken = await authProvider.getValidAccessToken();

    if (accessToken != null) {
      await transactionsProvider.fetchTransactions(
        accessToken: accessToken,
        forceSync: true,
      );
    }
  }

  Account? _getAccount(String accountId) {
    final accountsProvider = context.read<AccountsProvider>();
    try {
      return accountsProvider.accounts.firstWhere(
        (a) => a.id == accountId,
      );
    } catch (e) {
      return null;
    }
  }

  List<OfflineTransaction> _getSortedTransactions(
      List<OfflineTransaction> transactions) {
    final sorted = List<OfflineTransaction>.from(transactions);
    sorted.sort((a, b) {
      try {
        final dateA = DateTime.parse(a.date);
        final dateB = DateTime.parse(b.date);
        return dateB.compareTo(dateA); // Most recent first
      } catch (e) {
        return 0;
      }
    });
    return sorted.take(widget.limit).toList();
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final transactionsProvider = context.watch<TransactionsProvider>();
    final hideAmounts = context.watch<PrivacyProvider>().hidden;
    // Watched so rows show current category names once categories load.
    final categories = context.watch<CategoriesProvider>();

    final recentTransactions = _getSortedTransactions(
      transactionsProvider.offlineTransactions,
    );

    return RefreshIndicator(
      onRefresh: _refreshTransactions,
      child: transactionsProvider.isLoading
          ? const Center(child: CircularProgressIndicator())
          : recentTransactions.isEmpty
              // Wrapped in a scrollable so RefreshIndicator's pull-to-refresh
              // still fires when the list is empty.
              ? ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: [_buildEmptyState(colorScheme)],
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(16),
                  itemCount: recentTransactions.length,
                  itemBuilder: (context, index) {
                    final transaction = recentTransactions[index];
                    final account = _getAccount(transaction.accountId);
                    return TransactionListTile(
                      transaction: transaction,
                      flipSign: account?.isAsset == true ||
                          account?.isLiability == true,
                      hideAmounts: hideAmounts,
                      categoryLabel: categories.displayNameFor(
                        transaction.categoryId,
                        transaction.categoryName,
                      ),
                      accountName:
                          account?.name ?? l.recentTransactionsUnknownAccount,
                      isSplitParent: transaction.splitParent == true,
                      onEdit: () => _editTransaction(transaction),
                    );
                  },
                ),
    );
  }

  Widget _buildEmptyState(ColorScheme colorScheme) {
    final l = AppLocalizations.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              Icons.receipt_long_outlined,
              size: 64,
              color: colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            Text(
              l.recentTransactionsEmpty,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            Text(
              l.recentTransactionsPullToRefresh,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
