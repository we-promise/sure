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
  @override
  Future<String?> getValidAccessToken() async => null;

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
}

OfflineTransaction _row(Map<String, dynamic> receipt) => OfflineTransaction.fromTransaction(
      Transaction.fromJson({
        'id': 'tx_1',
        'name': 'Groceries',
        'date': '2026-06-01',
        'amount': r'$10.00',
        'currency': 'USD',
        'classification': 'expense',
        'account': {'id': 'acct_1', 'name': 'Checking'},
        'receipt': receipt,
      }),
      localId: 'local_tx_1',
      syncStatus: SyncStatus.synced,
    );

void main() {
  testWidgets('shows the receipt once it is read while the screen is open', (tester) async {
    final processing = _row({'status': 'processing'});
    final transactions = _FakeTransactionsProvider([processing]);

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider<AuthProvider>.value(value: _FakeAuthProvider()),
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
        home: TransactionEditScreen(transaction: processing),
      ),
    ));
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
}
