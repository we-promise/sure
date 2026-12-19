import 'package:cunning_document_scanner/cunning_document_scanner.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../l10n/app_localizations.dart';
import '../models/account.dart';
import '../models/receipt_scan.dart';
import '../providers/accounts_provider.dart';
import '../providers/auth_provider.dart';
import '../providers/privacy_provider.dart';
import '../providers/transactions_provider.dart';
import '../services/app_lock_guard.dart';
import '../services/preferences_service.dart';
import '../services/receipts_service.dart';
import '../utils/money_masker.dart';

/// Scan (or pick) a receipt and upload it to the account it was paid from.
/// The camera goes through the system document scanner, which finds the
/// receipt's edges and straightens it, so only the receipt reaches the server.
/// The server creates the transaction and reads the receipt afterwards.
class ReceiptCaptureScreen extends StatefulWidget {
  static const maxPhotos = 5;

  /// The accounts to choose from. When null, the screen follows
  /// [AccountsProvider], so accounts that load after it opens still appear.
  final List<Account>? accounts;
  final String? initialAccountId;

  /// Closed by the screen once it is gone and no upload runs.
  final ReceiptsService? service;
  final PreferencesService? preferences;
  final Future<String?> Function()? accessTokenLoader;

  /// Returns the scanned pages, or null when the user cancels.
  final Future<List<XFile>?> Function(int maxPages)? scanDocument;
  /// Returns at most [limit] photos from the gallery.
  final Future<List<XFile>> Function(int limit)? pickFromGallery;

  /// Called when the server accepted the receipt, also when the user closed
  /// this screen while the upload ran, so the list underneath can fetch the
  /// new transaction then.
  final void Function(ReceiptScan scan)? onUploaded;

  const ReceiptCaptureScreen({
    super.key,
    this.accounts,
    this.initialAccountId,
    this.service,
    this.preferences,
    this.accessTokenLoader,
    this.scanDocument,
    this.pickFromGallery,
    this.onUploaded,
  });

  @override
  State<ReceiptCaptureScreen> createState() => _ReceiptCaptureScreenState();
}

/// Opens the gallery for at most [limit] photos, so the picker doesn't
/// convert and save photos that wouldn't fit. The multi-photo picker takes a
/// limit of two or more, so a single free slot uses the single-photo picker.
/// Platforms may ignore the limit; the screen caps the photos it keeps too.
@visibleForTesting
Future<List<XFile>> pickGalleryPhotos(ImagePicker picker, int limit) async {
  const maxSide = 2000.0;
  const quality = 85;
  if (limit <= 1) {
    final photo = await picker.pickImage(
      source: ImageSource.gallery,
      imageQuality: quality,
      maxWidth: maxSide,
      maxHeight: maxSide,
    );
    return photo == null ? const [] : [photo];
  }
  return picker.pickMultiImage(
    imageQuality: quality,
    maxWidth: maxSide,
    maxHeight: maxSide,
    limit: limit,
  );
}

class _ReceiptCaptureScreenState extends State<ReceiptCaptureScreen> {
  final List<XFile> _photos = [];
  // The user's choice, also pinned when an upload starts. It wins over the
  // initial account and the remembered one, which is read asynchronously.
  String? _pickedAccountId;
  String? _rememberedAccountId;
  bool _uploading = false;
  // Sent with every attempt at uploading these photos to one account: when an
  // attempt that looked failed did reach the server, the retry gets that scan
  // back instead of adding the receipt twice. Replaced when the photos or the
  // account change, so a receipt moved to another account isn't answered with
  // the earlier account's scan.
  String _clientUploadId = const Uuid().v4();
  String? _clientUploadAccountId;
  late final ReceiptsService _service = widget.service ?? ReceiptsService();
  late final PreferencesService _preferences =
      widget.preferences ?? PreferencesService.instance;

  @override
  void initState() {
    super.initState();
    _preferences.getLastReceiptAccountId().then((lastId) {
      if (mounted && lastId != null) {
        setState(() => _rememberedAccountId = lastId);
      }
    }).catchError((Object _) {
      // Only the preselection is lost; the initial or first account stays.
    });
  }

  @override
  void dispose() {
    // An upload still running keeps the connection; it closes the service
    // when it ends.
    if (!_uploading) _service.close();
    super.dispose();
  }

  String? _selectedAccountId(List<Account> accounts) {
    bool listed(String? id) =>
        id != null && accounts.any((account) => account.id == id);
    for (final id in [
      _pickedAccountId,
      widget.initialAccountId,
      _rememberedAccountId
    ]) {
      if (listed(id)) return id;
    }
    return accounts.isNotEmpty ? accounts.first.id : null;
  }

  int get _remainingSlots => ReceiptCaptureScreen.maxPhotos - _photos.length;

  Future<List<XFile>?> _scan(int maxPages) async {
    if (widget.scanDocument != null) return widget.scanDocument!(maxPages);

    // The scanner and the picker are native screens: opening them mustn't
    // lock the app and ask for Face ID again.
    final paths = await AppLockGuard.instance.whileNativeScreenOpen(
      () => CunningDocumentScanner.getPictures(
        noOfPages: maxPages,
        scannerSource: ScannerSource.camera,
        iosScannerOptions: IosScannerOptions(
          imageFormat: IosImageFormat.jpg,
          jpgCompressionQuality: 0.85,
          showFilterBar: false,
        ),
      ),
    );
    return paths?.map(XFile.new).toList();
  }

  Future<List<XFile>> _pickFromGallery(int limit) {
    if (widget.pickFromGallery != null) return widget.pickFromGallery!(limit);
    return AppLockGuard.instance
        .whileNativeScreenOpen(() => pickGalleryPhotos(ImagePicker(), limit));
  }

  Future<void> _scanReceipt() async {
    final List<XFile>? scanned;
    try {
      scanned = await _scan(_remainingSlots);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(AppLocalizations.of(context)
                .receiptScannerFailed(error.toString()))),
      );
      return;
    }
    _addPhotos(scanned ?? []);
  }

  Future<void> _chooseFromGallery() async {
    final List<XFile> picked;
    try {
      picked = await _pickFromGallery(_remainingSlots);
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(AppLocalizations.of(context)
                .receiptGalleryFailed(error.toString()))),
      );
      return;
    }
    _addPhotos(picked);
  }

  void _addPhotos(List<XFile> picked) {
    if (!mounted || picked.isEmpty) return;
    setState(() {
      _photos.addAll(picked.take(_remainingSlots));
      _startNewUpload();
    });
  }

  void _startNewUpload() {
    _clientUploadId = const Uuid().v4();
    _clientUploadAccountId = null;
  }

  Future<String?> _accessToken() {
    if (widget.accessTokenLoader != null) return widget.accessTokenLoader!();
    return context.read<AuthProvider>().getValidAccessToken();
  }

  Future<void> _upload(String accountId) async {
    final l = AppLocalizations.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final route = ModalRoute.of(context);
    final transactions = context.read<TransactionsProvider>();
    final onUploaded = widget.onUploaded;

    setState(() {
      _uploading = true;
      _pickedAccountId = accountId;
    });
    try {
      final token = await _accessToken();
      if (token == null) {
        throw const ReceiptUploadException('unauthorized', unauthorized: true);
      }

      if (_clientUploadAccountId != null &&
          _clientUploadAccountId != accountId) {
        _startNewUpload();
      }
      _clientUploadAccountId = accountId;
      final scan = await _service.upload(
          accessToken: token,
          accountId: accountId,
          files: _photos,
          clientUploadId: _clientUploadId);
      _startNewUpload();
      // Whichever list shows this account next must fetch the new row, even
      // with the account's transactions cached.
      transactions.markAccountStale(scan.accountId);
      onUploaded?.call(scan);
      try {
        await _preferences.setLastReceiptAccountId(accountId);
      } catch (_) {
        // Only the next preselection is lost. Reporting it would make a
        // finished upload look failed and invite a retry.
      }

      messenger.showSnackBar(SnackBar(content: Text(l.receiptUploaded)));
      // The screen may have been closed during the upload, or have another
      // route over it; only this screen's own route is closed.
      if (mounted && (route?.isCurrent ?? false) && navigator.canPop()) {
        navigator.pop(true);
      }
    } catch (error) {
      // The id's earlier upload is on an account the user can no longer see;
      // retrying with it would fail the same way.
      if (error is ReceiptUploadException && error.conflict) _startNewUpload();
      final message = switch (error) {
        ReceiptUploadException(timedOut: true) => l.receiptUploadTimedOut,
        ReceiptUploadException(interrupted: true) => l.receiptUploadInterrupted,
        _ => l.receiptUploadFailed(error.toString()),
      };
      messenger.showSnackBar(SnackBar(content: Text(message)));
    } finally {
      if (mounted) {
        setState(() => _uploading = false);
      } else {
        _service.close();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final hideAmounts = context.watch<PrivacyProvider>().hidden;
    final accountsProvider =
        widget.accounts == null ? context.watch<AccountsProvider>() : null;
    final accounts = widget.accounts ?? accountsProvider!.accounts;
    final accountsLoading = accountsProvider != null &&
        (accountsProvider.isLoading || accountsProvider.isInitializing);
    final accountId = _selectedAccountId(accounts);
    final canAddMore =
        _photos.length < ReceiptCaptureScreen.maxPhotos && !_uploading;
    final canUpload = _photos.isNotEmpty && accountId != null && !_uploading;

    return Scaffold(
      appBar: AppBar(title: Text(l.receiptScanTitle)),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_photos.isNotEmpty)
              SizedBox(
                height: 120,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _photos.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (context, index) => _PhotoThumbnail(
                    photo: _photos[index],
                    removeTooltip: l.receiptRemovePhoto,
                    onRemove: _uploading
                        ? null
                        : () => setState(() {
                              _photos.removeAt(index);
                              _startNewUpload();
                            }),
                  ),
                ),
              ),
            const SizedBox(height: 8),
            Text(l.receiptMaxPhotos(ReceiptCaptureScreen.maxPhotos),
                style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: canAddMore ? _scanReceipt : null,
                    icon: const Icon(Icons.document_scanner_outlined),
                    label: Text(l.receiptTakePhoto),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: canAddMore ? _chooseFromGallery : null,
                    icon: const Icon(Icons.photo_library_outlined),
                    label: Text(l.receiptChooseFromGallery),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 24),
            DropdownButtonFormField<String>(
              value: accountId,
              isExpanded: true,
              decoration: InputDecoration(labelText: l.receiptAccountLabel),
              items: [
                for (final account in accounts)
                  DropdownMenuItem(
                    value: account.id,
                    child: _AccountOption(
                        account: account, hideAmounts: hideAmounts),
                  ),
              ],
              onChanged: _uploading
                  ? null
                  : (value) => setState(() => _pickedAccountId = value),
            ),
            if (accounts.isEmpty) ...[
              const SizedBox(height: 8),
              if (accountsLoading)
                const LinearProgressIndicator()
              else
                Text(l.receiptNoAccounts,
                    style: Theme.of(context).textTheme.bodySmall),
            ],
            const SizedBox(height: 24),
            FilledButton(
              onPressed: canUpload ? () => _upload(accountId) : null,
              child: _uploading
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : Text(l.receiptUpload),
            ),
          ],
        ),
      ),
    );
  }
}

class _PhotoThumbnail extends StatelessWidget {
  final XFile photo;
  final String removeTooltip;
  final VoidCallback? onRemove;

  const _PhotoThumbnail(
      {required this.photo, required this.removeTooltip, this.onRemove});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(8),
          child: FutureBuilder(
            future: photo.readAsBytes(),
            builder: (context, snapshot) => snapshot.hasData
                ? Image.memory(snapshot.data!,
                    width: 90,
                    height: 120,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const _ThumbnailPlaceholder())
                : const _ThumbnailPlaceholder(),
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: IconButton(
            tooltip: removeTooltip,
            icon: const Icon(Icons.close),
            onPressed: onRemove,
          ),
        ),
      ],
    );
  }
}

class _ThumbnailPlaceholder extends StatelessWidget {
  const _ThumbnailPlaceholder();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 90,
      height: 120,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: const Icon(Icons.receipt_long_outlined),
    );
  }
}

class _AccountOption extends StatelessWidget {
  final Account account;
  final bool hideAmounts;

  const _AccountOption({required this.account, required this.hideAmounts});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Expanded(child: Text(account.name, overflow: TextOverflow.ellipsis)),
        const SizedBox(width: 8),
        Text(MoneyMasker.mask(account.balance, hidden: hideAmounts)),
        const SizedBox(width: 4),
        Text(
          account.currency,
          style: theme.textTheme.bodySmall
              ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}
