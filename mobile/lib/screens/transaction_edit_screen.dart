import 'package:flutter/material.dart';
import '../services/api_config.dart';
import '../widgets/receipt_details_section.dart';
import 'package:provider/provider.dart';
import '../models/category.dart' as models;
import '../models/merchant.dart';
import '../models/offline_transaction.dart';
import '../models/transaction.dart';
import '../models/transaction_tag.dart';
import '../providers/auth_provider.dart';
import '../providers/categories_provider.dart';
import '../providers/merchants_provider.dart';
import '../providers/privacy_provider.dart';
import '../providers/tags_provider.dart';
import '../providers/transaction_splits_provider.dart';
import '../providers/transactions_provider.dart';
import '../widgets/transaction_split_section.dart';
import '../l10n/app_localizations.dart';

class TransactionEditScreen extends StatefulWidget {
  final OfflineTransaction transaction;

  const TransactionEditScreen({super.key, required this.transaction});

  @override
  State<TransactionEditScreen> createState() => _TransactionEditScreenState();
}

class _TransactionEditScreenState extends State<TransactionEditScreen> {
  static const _maxNameLength = 255;
  static const _maxNotesLength = 2000;

  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _nameController;
  late final TextEditingController _notesController;
  late final Future<String?> _receiptImageToken =
      Provider.of<AuthProvider>(context, listen: false).getValidAccessToken();
  // The name the server last gave, which polling may replace while the
  // screen is open (a receipt's merchant, once read).
  late String _serverName;
  late final TransactionsProvider _transactions;
  String? _selectedCategoryId;
  String? _selectedMerchantId;
  late Set<String> _selectedTagIds;
  bool _isSaving = false;
  bool _reopened = false;

  @override
  void initState() {
    super.initState();
    _serverName = widget.transaction.name;
    _nameController = TextEditingController(text: _serverName);
    _transactions = Provider.of<TransactionsProvider>(context, listen: false)
      ..addListener(_followServer);
    _notesController = TextEditingController(
      text: widget.transaction.notes ?? '',
    );
    _selectedCategoryId = widget.transaction.categoryId;
    _selectedMerchantId = widget.transaction.merchantId;
    _selectedTagIds = widget.transaction.tagIds.toSet();
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadMetadata());
  }

  @override
  void dispose() {
    _transactions.removeListener(_followServer);
    _nameController.dispose();
    _notesController.dispose();
    super.dispose();
  }

  void _followServer() {
    if (!_reopenOnMergedTransaction()) _followServerName();
  }

  // Reading a receipt can match it to a bank transaction: the server moves
  // the receipt there and deletes this placeholder, so saving here would
  // target a deleted transaction. The editor reopens on the one that now
  // carries the receipt. Returns whether it did.
  bool _reopenOnMergedTransaction() {
    final id = widget.transaction.id;
    final scanId = widget.transaction.receipt?.scanId;
    if (_reopened) return true;
    if (!mounted || id == null || scanId == null) return false;
    final rows = _transactions.offlineTransactions;
    if (rows.any((row) => row.id == id)) return false;
    final merged = rows
        .where((row) => row.id != null && row.receipt?.scanId == scanId)
        .firstOrNull;
    // Not while a menu or dialog is open over the editor: replacing would
    // close that instead. Saving checks again.
    if (merged == null || !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return false;
    }
    _reopened = true;
    Navigator.of(context).pushReplacement(MaterialPageRoute<bool>(
      builder: (_) => TransactionEditScreen(transaction: merged),
    ));
    return true;
  }

  // A name the user hasn't touched follows the server's, so saving another
  // field doesn't send the name the screen opened with back over it.
  void _followServerName() {
    final id = widget.transaction.id;
    if (id == null) return;
    for (final row in _transactions.offlineTransactions) {
      if (row.id != id) continue;
      if (row.name == _serverName) return;
      if (_nameController.text == _serverName) _nameController.text = row.name;
      _serverName = row.name;
      return;
    }
  }

  Future<void> _loadMetadata() async {
    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final categoriesProvider = Provider.of<CategoriesProvider>(
      context,
      listen: false,
    );
    final merchantsProvider = Provider.of<MerchantsProvider>(
      context,
      listen: false,
    );
    final tagsProvider = Provider.of<TagsProvider>(context, listen: false);
    final accessToken = await authProvider.getValidAccessToken();
    if (accessToken == null || !mounted) return;

    try {
      await Future.wait([
        categoriesProvider.fetchCategories(accessToken: accessToken),
        merchantsProvider.fetchMerchants(accessToken: accessToken),
        tagsProvider.fetchTags(accessToken: accessToken),
      ]);
    } catch (_) {
      // Providers expose their own error state; avoid an uncaught async error.
    }
  }

  Future<void> _save() async {
    final l = AppLocalizations.of(context);
    final id = widget.transaction.id;
    if (_reopenOnMergedTransaction()) return;
    if (!_formKey.currentState!.validate() || id == null) {
      return;
    }
    // Re-check: the API rejects direct edits to split children.
    final splits = Provider.of<TransactionSplitsProvider>(
      context,
      listen: false,
    );
    if (!splits.canEditAfterLookup(id) || splits.isSplitChild(id)) return;

    setState(() {
      _isSaving = true;
    });

    final authProvider = Provider.of<AuthProvider>(context, listen: false);
    final transactionsProvider = Provider.of<TransactionsProvider>(
      context,
      listen: false,
    );
    final accessToken = await authProvider.getValidAccessToken();

    if (accessToken == null) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(l.transactionEditSessionExpired),
          backgroundColor: Colors.red,
        ),
      );
      setState(() {
        _isSaving = false;
      });
      return;
    }

    // Empty notes intentionally clear the server-side note.
    final notesText = _notesController.text.trim();
    // Only a changed name is sent: a name the server saves counts as the
    // user's, which reading the receipt then leaves alone.
    final name = _nameController.text.trim();

    final success = await transactionsProvider.updateTransaction(
      accessToken: accessToken,
      transaction: widget.transaction,
      name: name == _serverName.trim() ? null : name,
      notes: notesText,
      categoryId: _selectedCategoryId,
      merchantId: _selectedMerchantId,
      tagIds: _selectedTagIds.toList(),
    );

    if (!mounted) return;

    setState(() {
      _isSaving = false;
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          success
              ? l.transactionEditUpdated
              : transactionsProvider.error ?? l.transactionEditUpdateFailed,
        ),
        backgroundColor: success ? Colors.green : Colors.red,
      ),
    );

    if (success) {
      Navigator.pop(context, true);
    }
  }

  String? _validateName(String? value) {
    final l = AppLocalizations.of(context);
    if (value == null || value.trim().isEmpty) {
      return l.transactionEditNameRequired;
    }

    if (value.trim().length > _maxNameLength) {
      return l.transactionEditNameMaxLength(_maxNameLength);
    }

    if (_containsControlCharacter(value)) {
      return l.transactionEditNameInvalidChars;
    }

    return null;
  }

  String? _validateNotes(String? value) {
    final l = AppLocalizations.of(context);
    if (value == null || value.trim().isEmpty) {
      return null;
    }

    if (value.trim().length > _maxNotesLength) {
      return l.transactionEditNotesMaxLength(_maxNotesLength);
    }

    if (_containsControlCharacter(value, allowWhitespace: true)) {
      return l.transactionEditNotesInvalidChars;
    }

    return null;
  }

  bool _containsControlCharacter(
    String value, {
    bool allowWhitespace = false,
  }) {
    for (final codeUnit in value.codeUnits) {
      if (codeUnit == 127) return true;
      if (codeUnit < 32) {
        final allowedWhitespace = allowWhitespace &&
            (codeUnit == 9 || codeUnit == 10 || codeUnit == 13);
        if (!allowedWhitespace) return true;
      }
    }

    return false;
  }

  List<DropdownMenuItem<String?>> _categoryItems(
    List<models.Category> categories,
  ) {
    final l = AppLocalizations.of(context);
    final items = <DropdownMenuItem<String?>>[];
    if (_selectedCategoryId == null) {
      items.add(
        DropdownMenuItem<String?>(
          value: null,
          child: Text(l.transactionEditNoCategory),
        ),
      );
    }

    final hasCurrent = _selectedCategoryId == null ||
        categories.any((category) => category.id == _selectedCategoryId);
    if (!hasCurrent) {
      items.add(
        DropdownMenuItem<String?>(
          value: _selectedCategoryId,
          child: Text(widget.transaction.categoryName ?? l.transactionEditCurrentCategory),
        ),
      );
    }

    items.addAll(
      categories.map((category) {
        return DropdownMenuItem<String?>(
          value: category.id,
          child: Text(category.displayName),
        );
      }),
    );

    return items;
  }

  List<DropdownMenuItem<String?>> _merchantItems(List<Merchant> merchants) {
    final l = AppLocalizations.of(context);
    final items = <DropdownMenuItem<String?>>[];
    if (_selectedMerchantId == null) {
      items.add(
        DropdownMenuItem<String?>(
          value: null,
          child: Text(l.transactionEditNoMerchant),
        ),
      );
    }

    final hasCurrent = _selectedMerchantId == null ||
        merchants.any((merchant) => merchant.id == _selectedMerchantId);
    if (!hasCurrent) {
      items.add(
        DropdownMenuItem<String?>(
          value: _selectedMerchantId,
          child: Text(widget.transaction.merchantName ?? l.transactionEditCurrentMerchant),
        ),
      );
    }

    items.addAll(
      merchants.map((merchant) {
        return DropdownMenuItem<String?>(
          value: merchant.id,
          child: Text(merchant.name),
        );
      }),
    );

    return items;
  }

  Widget _buildTags(List<TransactionTag> tags, {required bool enabled}) {
    final l = AppLocalizations.of(context);
    if (tags.isEmpty && _selectedTagIds.isEmpty) {
      return Text(l.transactionEditNoTags);
    }

    final tagById = {for (final tag in tags) tag.id: tag};
    final combinedTags = [...tags];
    for (final selectedId in _selectedTagIds) {
      if (!tagById.containsKey(selectedId)) {
        final nameIndex = widget.transaction.tagIds.indexOf(selectedId);
        final fallbackName =
            nameIndex >= 0 && nameIndex < widget.transaction.tagNames.length
                ? widget.transaction.tagNames[nameIndex]
                : '';
        combinedTags.add(
          TransactionTag(
            id: selectedId,
            name: fallbackName.isNotEmpty ? fallbackName : l.transactionEditUnknownTag,
          ),
        );
      }
    }

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: combinedTags.map((tag) {
        final selected = _selectedTagIds.contains(tag.id);
        return FilterChip(
          label: Text(tag.name),
          selected: selected,
          onSelected: enabled
              ? (value) {
                  setState(() {
                    if (value) {
                      _selectedTagIds.add(tag.id);
                    } else {
                      _selectedTagIds.remove(tag.id);
                    }
                  });
                }
              : null,
        );
      }).toList(),
    );
  }

  // The list keeps polling a receipt that is still being read while this
  // screen is open, so its latest state comes from the provider. Only the
  // receipt follows it: the form keeps what the user has typed.
  TransactionReceipt? _currentReceipt(BuildContext context) {
    final id = widget.transaction.id;
    return context.select<TransactionsProvider, TransactionReceipt?>(
        (transactions) {
      if (id != null) {
        for (final row in transactions.offlineTransactions) {
          if (row.id == id) return row.receipt;
        }
      }
      return widget.transaction.receipt;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final transactionId = widget.transaction.id;
    // Split children are owned by their parent's split: the API rejects direct
    // edits to them, so only the split editor can change them. The transaction
    // index omits split membership, so the form stays locked until the split
    // lookup below has confirmed this is not a split child.
    final splits = context.watch<TransactionSplitsProvider>();
    final isSplitChild =
        transactionId != null && splits.isSplitChild(transactionId);
    final isSynced = transactionId != null &&
        widget.transaction.syncStatus == SyncStatus.synced;
    final splitStatusPending = transactionId != null &&
        isSynced &&
        !splits.canEditAfterLookup(transactionId);
    final canEdit = isSynced && !splitStatusPending && !isSplitChild;

    final l = AppLocalizations.of(context);
    final receipt = _currentReceipt(context);

    return Scaffold(
      appBar: AppBar(title: Text(l.transactionEditTitle)),
      body: Form(
        key: _formKey,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (receipt != null) ...[
              FutureBuilder<String?>(
                future: _receiptImageToken,
                builder: (context, snapshot) => ReceiptDetailsSection(
                  receipt: receipt,
                  imageHeaders: snapshot.data == null ? null : ApiConfig.getAuthHeaders(snapshot.data!),
                  hideAmounts: context.watch<PrivacyProvider>().hidden,
                  fallbackCurrency: widget.transaction.currency,
                ),
              ),
              const SizedBox(height: 16),
            ],
            if (isSplitChild) ...[
              SplitNoticeBanner(
                text: l.splitChildEditLocked,
                icon: Icons.lock_outline,
              ),
              const SizedBox(height: 16),
            ] else if (splitStatusPending) ...[
              SplitNoticeBanner(text: l.splitStatusUnknownLocked),
              const SizedBox(height: 16),
            ] else if (!isSynced) ...[
              Card(
                color: colorScheme.errorContainer,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    l.transactionEditSyncedOnly,
                    style: TextStyle(color: colorScheme.onErrorContainer),
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
            TextFormField(
              controller: _nameController,
              enabled: canEdit && !_isSaving,
              validator: _validateName,
              maxLength: _maxNameLength,
              decoration: InputDecoration(
                labelText: l.transactionEditNameLabel,
                prefixIcon: const Icon(Icons.label),
              ),
            ),
            const SizedBox(height: 16),
            TextFormField(
              controller: _notesController,
              enabled: canEdit && !_isSaving,
              validator: _validateNotes,
              maxLength: _maxNotesLength,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: l.transactionEditNotesLabel,
                prefixIcon: const Icon(Icons.notes),
              ),
            ),
            const SizedBox(height: 16),
            Consumer<CategoriesProvider>(
              builder: (context, categoriesProvider, _) {
                return DropdownButtonFormField<String?>(
                  value: _selectedCategoryId,
                  decoration: InputDecoration(
                    labelText: l.transactionEditCategoryLabel,
                    prefixIcon: const Icon(Icons.category),
                    helperText: l.transactionEditCategoryHelper,
                  ),
                  isExpanded: true,
                  items: _categoryItems(categoriesProvider.categories),
                  onChanged: canEdit && !_isSaving
                      ? (value) => setState(() => _selectedCategoryId = value)
                      : null,
                );
              },
            ),
            const SizedBox(height: 16),
            Consumer<MerchantsProvider>(
              builder: (context, merchantsProvider, _) {
                return DropdownButtonFormField<String?>(
                  value: _selectedMerchantId,
                  decoration: InputDecoration(
                    labelText: l.transactionEditMerchantLabel,
                    prefixIcon: const Icon(Icons.storefront),
                    helperText: l.transactionEditMerchantHelper,
                  ),
                  isExpanded: true,
                  items: _merchantItems(merchantsProvider.merchants),
                  onChanged: canEdit && !_isSaving
                      ? (value) => setState(() => _selectedMerchantId = value)
                      : null,
                );
              },
            ),
            const SizedBox(height: 24),
            Text(l.transactionEditTagsLabel, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            Consumer<TagsProvider>(
              builder: (context, tagsProvider, _) =>
                  _buildTags(tagsProvider.tags, enabled: canEdit && !_isSaving),
            ),
            const SizedBox(height: 32),
            ElevatedButton.icon(
              onPressed: canEdit && !_isSaving ? _save : null,
              icon: _isSaving
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save),
              label: Text(_isSaving ? l.transactionEditSaving : l.commonSave),
            ),
            const SizedBox(height: 24),
            TransactionSplitSection(
              transaction: widget.transaction,
              // After a split write the list behind this screen is reloading;
              // close when this transaction itself was replaced or removed.
              onChanged: (removed) {
                if (removed && mounted) Navigator.pop(context, true);
              },
            ),
          ],
        ),
      ),
    );
  }
}
