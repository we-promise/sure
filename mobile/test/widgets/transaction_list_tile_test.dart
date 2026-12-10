import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/offline_transaction.dart';
import 'package:sure_mobile/theme/sure_theme.dart';
import 'package:sure_mobile/widgets/transaction_list_tile.dart';

void main() {
  OfflineTransaction buildTransaction({
    SyncStatus syncStatus = SyncStatus.synced,
  }) {
    return OfflineTransaction(
      id: 'txn-1',
      localId: 'local-1',
      accountId: 'acct-1',
      name: 'Coffee Shop',
      date: '2026-12-01',
      amount: r'$4.50',
      currency: 'USD',
      nature: 'expense',
      merchantName: 'Blue Bottle',
      tagNames: const ['treats'],
      syncStatus: syncStatus,
    );
  }

  Future<void> pumpTile(WidgetTester tester, TransactionListTile tile) {
    return tester.pumpWidget(
      MaterialApp(
        theme: SureTheme.light,
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Scaffold(body: ListView(children: [tile])),
      ),
    );
  }

  testWidgets('shows category, account, merchant and tags', (tester) async {
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(),
        flipSign: false,
        hideAmounts: false,
        categoryLabel: 'Dining',
        accountName: 'Checking',
        onEdit: () {},
      ),
    );

    expect(find.text('Coffee Shop'), findsOneWidget);
    expect(find.text('Dining'), findsOneWidget);
    expect(find.text('Checking'), findsOneWidget);
    expect(find.text('Blue Bottle'), findsOneWidget);
    expect(find.text('treats'), findsOneWidget);
  });

  testWidgets('edit button and row tap both open edit when synced',
      (tester) async {
    var edits = 0;
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(),
        flipSign: false,
        hideAmounts: false,
        onEdit: () => edits++,
      ),
    );

    await tester.tap(find.byIcon(Icons.edit));
    await tester.tap(find.text('Coffee Shop'));
    expect(edits, 2);
  });

  testWidgets('hides edit while the transaction is pending', (tester) async {
    var edits = 0;
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(syncStatus: SyncStatus.pending),
        flipSign: false,
        hideAmounts: false,
        onEdit: () => edits++,
      ),
    );

    expect(find.byIcon(Icons.edit), findsNothing);
    await tester.tap(find.text('Coffee Shop'));
    expect(edits, 0);
  });

  testWidgets('row tap toggles selection in selection mode', (tester) async {
    var edits = 0;
    var toggles = 0;
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(),
        flipSign: false,
        hideAmounts: false,
        selectionMode: true,
        onToggleSelected: () => toggles++,
        onEdit: () => edits++,
      ),
    );

    expect(find.byIcon(Icons.edit), findsNothing);
    await tester.tap(find.text('Coffee Shop'));
    expect(toggles, 1);
    expect(edits, 0);
  });
}
