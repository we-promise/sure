import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/account.dart';
import 'package:sure_mobile/models/category.dart' as models;
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/models/receipt_scan.dart';
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/providers/accounts_provider.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/providers/categories_provider.dart';
import 'package:sure_mobile/providers/privacy_provider.dart';
import 'package:sure_mobile/providers/transaction_splits_provider.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/screens/receipt_capture_screen.dart';
import 'package:sure_mobile/screens/transactions_list_screen.dart';
import 'package:sure_mobile/services/preferences_service.dart';
import 'package:sure_mobile/services/transaction_splits_service.dart';
import 'package:sure_mobile/theme/sure_theme.dart';

class _FakeAuthProvider extends ChangeNotifier implements AuthProvider {
  @override
  Future<String?> getValidAccessToken() async => 'token';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCategoriesProvider extends CategoriesProvider {
  @override
  List<models.Category> get categories => const [];

  @override
  Future<void> fetchCategories({required String accessToken}) async {}
}

/// Serves fixed rows and records how each fetch was asked for.
class _RecordingTransactionsProvider extends TransactionsProvider {
  _RecordingTransactionsProvider(this.rows);

  List<OfflineTransaction> rows;
  final List<({bool forceSync, bool background})> fetches = [];

  @override
  List<OfflineTransaction> get offlineTransactions => rows;

  @override
  List<Transaction> get transactions => [for (final row in rows) row.toTransaction()];

  @override
  bool get isLoading => false;

  @override
  String? get error => null;

  @override
  Future<void> fetchTransactions({
    required String accessToken,
    String? accountId,
    bool forceSync = false,
    bool background = false,
  }) async {
    fetches.add((forceSync: forceSync, background: background));
  }
}

OfflineTransaction _row({String? receiptStatus, String scanId = 'scan_1'}) => OfflineTransaction.fromTransaction(
      Transaction.fromJson({
        'id': 'tx_1',
        'name': 'Groceries',
        'date': '2026-06-01',
        'amount': r'$10.00',
        'currency': 'USD',
        'classification': 'expense',
        'account': {'id': 'acct_1', 'name': 'Checking'},
        if (receiptStatus != null)
          'receipt': {'scan_id': scanId, 'status': receiptStatus},
      }),
      localId: 'local_tx_1',
      syncStatus: SyncStatus.synced,
    );

void main() {
  final account = Account(
    id: 'acct_1',
    name: 'Checking',
    balance: r'$100.00',
    currency: 'USD',
    accountType: 'depository',
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PreferencesService.resetForTest();
  });

  Future<void> pump(WidgetTester tester, _RecordingTransactionsProvider transactions) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AuthProvider>.value(value: _FakeAuthProvider()),
        ChangeNotifierProvider<AccountsProvider>(create: (_) => AccountsProvider()),
        ChangeNotifierProvider<CategoriesProvider>.value(value: _FakeCategoriesProvider()),
        ChangeNotifierProvider<PrivacyProvider>(create: (_) => PrivacyProvider(initialHidden: false)),
        ChangeNotifierProvider<TransactionsProvider>.value(value: transactions),
        ChangeNotifierProvider<TransactionSplitsProvider>(
          create: (_) => TransactionSplitsProvider(
            service: TransactionSplitsService(client: MockClient((_) async => http.Response('{}', 404))),
          ),
        ),
      ],
      child: MaterialApp(
        theme: SureTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TransactionsListScreen(account: account),
      ),
    ));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('pull to refresh asks the server', (tester) async {
    final transactions = _RecordingTransactionsProvider([_row()]);
    await pump(tester, transactions);
    expect(transactions.fetches, [(forceSync: false, background: false)]);

    await tester.fling(find.text('Groceries'), const Offset(0, 400), 1000);
    await tester.pumpAndSettle();

    expect(transactions.fetches.last, (forceSync: true, background: false));
  });

  testWidgets('polling for a receipt keeps the rows on screen', (tester) async {
    final transactions = _RecordingTransactionsProvider([_row(receiptStatus: 'processing')]);
    await pump(tester, transactions);

    await tester.pump(const Duration(seconds: 6));

    expect(transactions.fetches.last, (forceSync: true, background: true));
    expect(find.text('Groceries'), findsOneWidget);

    // Leave the screen so the next poll timer is cancelled.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('an upload that finishes after its screen closed refreshes the list', (tester) async {
    final transactions = _RecordingTransactionsProvider([_row()]);
    await pump(tester, transactions);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Scan receipt'));
    await tester.pumpAndSettle();
    final onUploaded = tester.widget<ReceiptCaptureScreen>(find.byType(ReceiptCaptureScreen)).onUploaded!;

    // Back, with or without an upload running: nothing to fetch yet, and no spinner.
    final fetchesBeforeClosing = transactions.fetches.length;
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(transactions.fetches, hasLength(fetchesBeforeClosing));
    final fetchesAfterClosing = transactions.fetches.length;

    onUploaded(const ReceiptScan(id: 'scan_1', status: 'processing', accountId: 'acct_other'));
    await tester.pump();
    expect(transactions.fetches, hasLength(fetchesAfterClosing));

    onUploaded(const ReceiptScan(id: 'scan_2', status: 'processing', accountId: 'acct_1'));
    await tester.pump();
    expect(transactions.fetches, hasLength(fetchesAfterClosing + 1));
    expect(transactions.fetches.last, (forceSync: true, background: true));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('polls until a refresh lists the uploaded receipt', (tester) async {
    final transactions = _RecordingTransactionsProvider([_row()]);
    await pump(tester, transactions);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Scan receipt'));
    await tester.pumpAndSettle();
    final onUploaded = tester.widget<ReceiptCaptureScreen>(find.byType(ReceiptCaptureScreen)).onUploaded!;
    await tester.pageBack();
    await tester.pumpAndSettle();

    // The first refresh failed, so the cached rows don't hold the receipt yet.
    onUploaded(const ReceiptScan(id: 'scan_2', status: 'processing', accountId: 'acct_1'));
    await tester.pump();
    final fetchesAfterUpload = transactions.fetches.length;

    await tester.pump(const Duration(seconds: 6));
    expect(transactions.fetches, hasLength(fetchesAfterUpload + 1));

    transactions.rows = [_row(), _row(receiptStatus: 'completed', scanId: 'scan_2')];
    await tester.pump(const Duration(seconds: 6));
    final fetchesOnceListed = transactions.fetches.length;

    await tester.pump(const Duration(seconds: 6));
    expect(transactions.fetches, hasLength(fetchesOnceListed));
  });
}
