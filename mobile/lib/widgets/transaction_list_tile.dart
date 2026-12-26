import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../models/offline_transaction.dart';
import '../services/log_service.dart';
import '../theme/sure_colors.dart';
import '../theme/sure_spacing.dart';
import '../theme/sure_tokens.dart';
import '../utils/amount_parser.dart';
import '../utils/money_masker.dart';
import 'money_text.dart';
import 'sync_status_badge.dart';
import 'transaction_split_section.dart' show SplitBadge;

/// How a transaction amount is shown in a list row.
class TransactionAmountDisplay {
  final String displayAmount;
  final String prefix;
  final MoneyTrend trend;
  final Color color;
  final IconData icon;

  const TransactionAmountDisplay({
    required this.displayAmount,
    required this.prefix,
    required this.trend,
    required this.color,
    required this.icon,
  });

  /// Parses an API-formatted amount (currency symbol, grouping separators,
  /// locale-dependent decimals, sign before or after the symbol).
  ///
  /// [flipSign] is true for asset and liability accounts, whose amounts are
  /// flipped to match accounting conventions.
  factory TransactionAmountDisplay.from(
    BuildContext context,
    String amount, {
    required bool flipSign,
  }) {
    try {
      final parsed = AmountParser.parse(amount);
      final numericValue = flipSign ? -parsed.value : parsed.value;
      final isPositive = numericValue >= 0;
      final trend = isPositive ? MoneyTrend.inflow : MoneyTrend.outflow;

      return TransactionAmountDisplay(
        displayAmount: parsed.displayText,
        prefix: isPositive ? '' : '-',
        trend: trend,
        color: SureMoney.color(context, trend),
        icon: isPositive ? Icons.arrow_upward : Icons.arrow_downward,
      );
    } on FormatException {
      LogService.instance
          .error('TransactionListTile', 'Failed to parse transaction amount');
      return TransactionAmountDisplay(
        displayAmount: amount,
        prefix: '',
        trend: MoneyTrend.neutral,
        color: SureMoney.color(context, MoneyTrend.neutral),
        icon: Icons.help_outline,
      );
    }
  }
}

/// A transaction row shared by the per-account list and Recent transactions:
/// category, merchant and tag chips, sync status, and the edit button.
class TransactionListTile extends StatelessWidget {
  final OfflineTransaction transaction;
  final bool flipSign;
  final bool hideAmounts;

  /// The category label to show. When null or empty the chip falls back to
  /// what the web app shows for the row: "Transfer" or "Payment" for
  /// transfer kinds, otherwise "Uncategorized", in a muted style.
  final String? categoryLabel;

  /// Shown under the name when the list spans several accounts.
  final String? accountName;

  final bool isSplitParent;
  final bool isSplitChild;

  /// Indented under its split parent.
  final bool grouped;

  final bool selectionMode;
  final bool selected;
  final VoidCallback? onToggleSelected;

  /// Opens the edit screen. The button shows only on synced transactions
  /// outside selection mode.
  final VoidCallback? onEdit;

  /// Undoes a pending change. The Undo chip shows only when this is set.
  final VoidCallback? onUndo;

  const TransactionListTile({
    super.key,
    required this.transaction,
    required this.flipSign,
    required this.hideAmounts,
    this.categoryLabel,
    this.accountName,
    this.isSplitParent = false,
    this.isSplitChild = false,
    this.grouped = false,
    this.selectionMode = false,
    this.selected = false,
    this.onToggleSelected,
    this.onEdit,
    this.onUndo,
  });

  /// Label for a row without a category, mirroring the web app
  /// (CategoriesHelper#read_only_category and Transaction#category_editable?):
  /// - "Uncategorized" for rows the web lets the user categorize (regular
  ///   transactions and unmatched transfer legs) and for both legs of a
  ///   categorizable transfer (into a loan or an investment account), whose
  ///   inflow leg shows the outflow's category. The API does not send that
  ///   category, so the inflow leg shows the uncategorized fallback.
  /// - Otherwise a matched transfer reads "Payment" when money moves into a
  ///   liability (Transfer#payment?) and "Transfer" otherwise.
  /// Rows cached before the app stored match state fall back to their kind.
  static String uncategorizedLabel(
    AppLocalizations l,
    OfflineTransaction transaction,
  ) {
    final kind = transaction.kind;
    const transferKinds = {
      'funds_movement',
      'cc_payment',
      'loan_payment',
      'investment_contribution',
    };
    final String label;
    if (!transferKinds.contains(kind) || transaction.transferMatched == false) {
      label = 'uncategorized';
    } else if (transaction.transferMatched == true) {
      label = transaction.transferCategorizable ?? false
          ? 'uncategorized'
          : (transaction.transferPayment ?? kind == 'cc_payment')
              ? 'payment'
              : 'transfer';
    } else {
      label = switch (kind) {
        'cc_payment' => 'payment',
        'funds_movement' => 'transfer',
        _ => 'uncategorized',
      };
    }
    return switch (label) {
      'payment' => l.transactionsCategoryPayment,
      'transfer' => l.transactionsCategoryTransfer,
      _ => l.transactionsCategoryUncategorized,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    final isPending = transaction.syncStatus == SyncStatus.pending;
    final isPendingDelete = transaction.syncStatus == SyncStatus.pendingDelete;
    final isFailed = transaction.syncStatus == SyncStatus.failed;
    final hasPendingStatus = isPending || isPendingDelete;
    final canEdit = onEdit != null &&
        !selectionMode &&
        transaction.syncStatus == SyncStatus.synced;

    final palette = SureColors.of(context).palette;
    final hasCategory = categoryLabel != null && categoryLabel!.isNotEmpty;
    final chipLabel =
        hasCategory ? categoryLabel! : uncategorizedLabel(l, transaction);
    // A split parent's children carry the categories, so it gets no
    // fallback pill.
    final showChip = hasCategory || !isSplitParent;
    // Rows span the screen; capping the pill at a quarter of it (and 140px)
    // keeps room for the name on narrow phones.
    final chipMaxWidth =
        (MediaQuery.sizeOf(context).width * 0.25).clamp(56.0, 140.0);

    final display = TransactionAmountDisplay.from(
      context,
      transaction.amount,
      flipSign: flipSign,
    );

    return Opacity(
      // Dimmed like the web list: split parents (their children carry the
      // amounts) and excluded rows, plus rows with a pending local change.
      opacity: hasPendingStatus || isSplitParent || transaction.excluded == true
          ? 0.5
          : 1.0,
      child: Card(
        margin: EdgeInsets.only(bottom: 12, left: grouped ? 24 : 0),
        child: InkWell(
          onTap: selectionMode ? onToggleSelected : (canEdit ? onEdit : null),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                if (selectionMode)
                  Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: Checkbox(
                      value: selected,
                      onChanged: onToggleSelected == null
                          ? null
                          : (_) => onToggleSelected!(),
                    ),
                  ),
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: display.color.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(display.icon, color: display.color),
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
                              style: textTheme.titleMedium?.copyWith(
                                fontWeight: SureTokens.weightMedium,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (isSplitParent) ...[
                            const SizedBox(width: 8),
                            SplitBadge(label: l.splitBadge),
                          ] else if (isSplitChild && !grouped) ...[
                            const SizedBox(width: 4),
                            Icon(
                              Icons.call_split,
                              size: 14,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ],
                        ],
                      ),
                      if (accountName != null) ...[
                        const SizedBox(height: 4),
                        Text(
                          accountName!,
                          style: textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                      const SizedBox(height: 4),
                      Text(
                        transaction.date,
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                      if (transaction.notes != null &&
                          transaction.notes!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          transaction.notes!,
                          style: textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            fontStyle: FontStyle.italic,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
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
                                    visualDensity: VisualDensity.compact,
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
                    if (showChip) ...[
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: chipMaxWidth),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 2),
                          // The fallback pill uses the same muted tokens as
                          // SplitBadge.
                          decoration: BoxDecoration(
                            color: hasCategory
                                ? colorScheme.primaryContainer
                                    .withValues(alpha: 0.5)
                                : palette.containerInset,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: hasCategory
                                  ? colorScheme.primary.withValues(alpha: 0.3)
                                  : palette.borderSecondary,
                            ),
                          ),
                          child: Text(
                            chipLabel,
                            style: textTheme.labelSmall?.copyWith(
                              color: hasCategory
                                  ? colorScheme.onPrimaryContainer
                                  : palette.textSecondary,
                              fontWeight: SureTokens.weightMedium,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      const SizedBox(height: SureSpacing.xs),
                    ],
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
                        if (canEdit)
                          SizedBox(
                            width: 36,
                            height: 36,
                            child: IconButton(
                              icon: const Icon(Icons.edit),
                              tooltip: l.transactionsListEditTooltip,
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              onPressed: onEdit,
                            ),
                          ),
                        Flexible(
                          child: MoneyText(
                            MoneyMasker.mask(
                              '${display.prefix}${display.displayAmount}',
                              hidden: hideAmounts,
                            ),
                            trend: display.trend,
                            overflow: TextOverflow.ellipsis,
                            style: textTheme.titleMedium?.copyWith(
                              fontWeight: SureTokens.weightMedium,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (hasPendingStatus && onUndo != null) ...[
                      const SizedBox(height: 4),
                      InkWell(
                        onTap: onUndo,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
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
                      style: textTheme.bodySmall?.copyWith(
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
    );
  }
}
