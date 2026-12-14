import 'package:flutter/material.dart';

import '../l10n/app_localizations.dart';
import '../models/transaction.dart';
import 'sure_chip.dart';

/// Marks a transaction whose receipt is still being read, needs a look, or couldn't be read.
/// Renders nothing once the receipt was read cleanly, or without a receipt.
class ReceiptStatusChip extends StatelessWidget {
  final Transaction transaction;

  const ReceiptStatusChip({super.key, required this.transaction});

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final (label, icon) = switch (transaction) {
      _ when transaction.receiptProcessing => (l.receiptProcessing, Icons.hourglass_top),
      _ when transaction.receiptNeedsReview => (l.receiptNeedsReview, Icons.error_outline),
      _ when transaction.receiptFailed => (l.receiptFailed, Icons.error_outline),
      _ => (null, null),
    };
    if (label == null) return const SizedBox.shrink();

    // SureChip sizes to its label, which can be wider than the row beside the
    // amount (Swedish especially); a label that doesn't fit is scaled down.
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: SureChip(label: label, leading: Icon(icon, size: 14)),
    );
  }
}
