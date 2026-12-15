import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/category.dart' as models;
import 'package:sure_mobile/models/merchant.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/models/transaction_tag.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/providers/categories_provider.dart';
import 'package:sure_mobile/providers/merchants_provider.dart';
import 'package:sure_mobile/providers/privacy_provider.dart';
import 'package:sure_mobile/providers/tags_provider.dart';
import 'package:sure_mobile/providers/transaction_splits_provider.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/screens/transaction_edit_screen.dart';
import 'package:sure_mobile/services/transaction_splits_service.dart';
import 'package:sure_mobile/theme/sure_theme.dart';

class _FakeAuthProvider extends ChangeNotifier implements AuthProvider {
  _FakeAuthProvider([this.token]);

  final String? token;

  @override
  Future<String?> getValidAccessToken() async => token;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeCategoriesProvider extends CategoriesProvider {
  @override
  List<models.Category> get categories => const [];
}

class _FakeMerchantsProvider extends MerchantsProvider {
  @override
  List<Merchant> get merchants => const [];
}

class _FakeTagsProvider extends TagsProvider {
  @override
  List<TransactionTag> get tags => const [];
}

/// Serves rows that a test replaces, as a list poll would.
class _FakeTransactionsProvider extends TransactionsProvider {
  _FakeTransactionsProvider(this.rows);

  List<OfflineTransaction> rows;

  void replaceRows(List<OfflineTransaction> next) {
    rows = next;
    notifyListeners();
  }

  @override
  List<OfflineTransaction> get offlineTransactions => rows;

  /// The name each save sent; null when it left the name out.
  final List<String?> savedNames = [];

  /// The transaction each save targeted.
  final List<String?> savedIds = [];

  @override
  Future<bool> updateTransaction({
    required String accessToken,
    required OfflineTransaction transaction,
    String? name,
    String? notes,
    String? categoryId,
    String? merchantId,
    List<String>? tagIds,
  }) async {
    savedNames.add(name);
    savedIds.add(transaction.id);
    return true;
  }
}

OfflineTransaction _row(Map<String, dynamic> receipt, {String name = 'Groceries', String id = 'tx_1'}) =>
    OfflineTransaction.fromTransaction(
      Transaction.fromJson({
        'id': id,
        'name': name,
        'date': '2026-06-01',
        'amount': r'$10.00',
        'currency': 'USD',
        'classification': 'expense',
        'account': {'id': 'acct_1', 'name': 'Checking'},
        'receipt': receipt,
      }),
      localId: 'local_$id',
      syncStatus: SyncStatus.synced,
    );

void main() {
  Future<void> pump(WidgetTester tester, _FakeTransactionsProvider transactions, OfflineTransaction transaction,
      {String? token}) async {
    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AuthProvider>.value(value: _FakeAuthProvider(token)),
        ChangeNotifierProvider<CategoriesProvider>.value(value: _FakeCategoriesProvider()),
        ChangeNotifierProvider<MerchantsProvider>.value(value: _FakeMerchantsProvider()),
        ChangeNotifierProvider<TagsProvider>.value(value: _FakeTagsProvider()),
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
        home: const SizedBox(),
      ),
    ));
    // Opened over another route, as from the list, so a save can close it.
    tester.state<NavigatorState>(find.byType(Navigator)).push(
        MaterialPageRoute<void>(builder: (_) => TransactionEditScreen(transaction: transaction)));
    await tester.pump();
  }

  testWidgets('shows the receipt once it is read while the screen is open', (tester) async {
    final processing = _row({'status': 'processing'});
    final transactions = _FakeTransactionsProvider([processing]);

    await pump(tester, transactions, processing);
    await tester.pump();
    expect(find.text('Processing receipt…'), findsOneWidget);

    transactions.replaceRows([
      _row({
        'status': 'needs_review',
        'review_reasons': [
          {'reason': 'items_total_mismatch'},
        ],
        'line_items': [
          {'name': 'Cheese', 'amount': '30.00'},
        ],
      }),
    ]);
    await tester.pump();

    expect(find.text('Processing receipt…'), findsNothing);
    expect(find.text('Needs review'), findsOneWidget);
    expect(find.text("The receipt items don't add up to the total."), findsOneWidget);
    expect(find.text('Cheese'), findsOneWidget);
    expect(find.text('30.00 USD'), findsOneWidget);
  });

  Future<void> save(WidgetTester tester) async {
    await tester.scrollUntilVisible(find.byIcon(Icons.save), 200, scrollable: find.byType(Scrollable).first);
    await tester.tap(find.byIcon(Icons.save));
    await tester.pumpAndSettle();
  }

  testWidgets('an untouched name follows the one the receipt gave', (tester) async {
    final processing = _row({'status': 'processing'}, name: 'Receipt');
    final transactions = _FakeTransactionsProvider([processing]);
    await pump(tester, transactions, processing, token: 'token');
    await tester.pumpAndSettle();

    transactions.replaceRows([_row({'status': 'completed'}, name: 'Corner Grocer')]);
    await tester.pump();

    expect(find.widgetWithText(TextFormField, 'Corner Grocer'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextFormField, 'Corner Grocer'), 'Corner Grocer');
    await save(tester);

    // The name is the server's, so the save leaves it out.
    expect(transactions.savedNames, [null]);
  });

  testWidgets("a name the user typed stays when the receipt's arrives", (tester) async {
    final processing = _row({'status': 'processing'}, name: 'Receipt');
    final transactions = _FakeTransactionsProvider([processing]);
    await pump(tester, transactions, processing, token: 'token');
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextFormField, 'Receipt'), 'Lunch');
    transactions.replaceRows([_row({'status': 'completed'}, name: 'Corner Grocer')]);
    await tester.pump();

    expect(find.widgetWithText(TextFormField, 'Lunch'), findsOneWidget);

    await save(tester);

    expect(transactions.savedNames, ['Lunch']);
  });

  testWidgets('reopens on the bank transaction a receipt is matched to', (tester) async {
    final placeholder = _row({'scan_id': 'scan_1', 'status': 'processing'}, name: 'Receipt');
    final transactions = _FakeTransactionsProvider([placeholder]);
    await pump(tester, transactions, placeholder, token: 'token');
    await tester.pumpAndSettle();
    expect(find.text('Processing receipt…'), findsOneWidget);

    // The server merged the placeholder into the bank's charge and deleted it.
    transactions.replaceRows([
      _row({'scan_id': 'scan_1', 'status': 'completed'}, name: 'Card payment', id: 'tx_bank'),
    ]);
    await tester.pumpAndSettle();

    expect(find.text('Processing receipt…'), findsNothing);
    expect(find.widgetWithText(TextFormField, 'Card payment'), findsOneWidget);
    expect(find.byType(TransactionEditScreen), findsOneWidget);

    await save(tester);

    expect(transactions.savedIds, ['tx_bank']);
  });
}
