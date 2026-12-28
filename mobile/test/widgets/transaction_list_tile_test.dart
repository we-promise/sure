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
    String? kind,
    bool? transferMatched,
    bool? transferPayment,
    bool? transferCategorizable,
    String? notes,
    bool? excluded,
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
      kind: kind,
      transferMatched: transferMatched,
      transferPayment: transferPayment,
      transferCategorizable: transferCategorizable,
      notes: notes,
      excluded: excluded,
    );
  }

  Future<void> pumpTile(
    WidgetTester tester,
    TransactionListTile tile, {
    EdgeInsets listPadding = EdgeInsets.zero,
  }) {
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
        home: Scaffold(
          body: ListView(padding: listPadding, children: [tile]),
        ),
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

  // (kind, matched, payment, categorizable) -> label, as the web app shows
  // it.
  for (final (kind, matched, payment, categorizable, label) in [
    (null, null, null, null, 'Uncategorized'),
    ('standard', null, null, null, 'Uncategorized'),
    ('funds_movement', false, null, null, 'Uncategorized'),
    ('cc_payment', false, null, null, 'Uncategorized'),
    ('funds_movement', true, false, false, 'Transfer'),
    ('cc_payment', true, true, false, 'Payment'),
    // A card payment's inflow leg on the card.
    ('funds_movement', true, true, false, 'Payment'),
    // A loan payment: both legs fall back to "Uncategorized".
    ('loan_payment', true, true, true, 'Uncategorized'),
    ('funds_movement', true, true, true, 'Uncategorized'),
    ('investment_contribution', true, false, true, 'Uncategorized'),
    // Cached before match state was stored: fall back to the kind.
    ('funds_movement', null, null, null, 'Transfer'),
    ('cc_payment', null, null, null, 'Payment'),
    ('loan_payment', null, null, null, 'Uncategorized'),
  ]) {
    testWidgets(
        'an uncategorized $kind row (matched: $matched, payment: $payment, '
        'categorizable: $categorizable) shows "$label"', (tester) async {
      await pumpTile(
        tester,
        TransactionListTile(
          transaction: buildTransaction(
            kind: kind,
            transferMatched: matched,
            transferPayment: payment,
            transferCategorizable: categorizable,
          ),
          flipSign: false,
          hideAmounts: false,
        ),
      );

      expect(find.text(label), findsOneWidget);
    });
  }

  testWidgets('shows notes under the date', (tester) async {
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(notes: 'Team lunch'),
        flipSign: false,
        hideAmounts: false,
      ),
    );
    expect(find.text('Team lunch'), findsOneWidget);
  });

  testWidgets('excluded rows are dimmed', (tester) async {
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(excluded: true),
        flipSign: false,
        hideAmounts: false,
      ),
    );
    expect(tester.widget<Opacity>(find.byType(Opacity).first).opacity, 0.5);
  });

  testWidgets('a split parent without a category gets no fallback pill',
      (tester) async {
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(),
        flipSign: false,
        hideAmounts: false,
        isSplitParent: true,
      ),
    );

    expect(find.text('Uncategorized'), findsNothing);
  });

  testWidgets(
      'on a narrow phone in selection mode the pill does not squeeze '
      'the name', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Future<double> nameWidth(String? categoryLabel) async {
      await pumpTile(
        tester,
        TransactionListTile(
          transaction: buildTransaction(),
          flipSign: false,
          hideAmounts: false,
          categoryLabel: categoryLabel,
          accountName: 'Checking',
          isSplitChild: true,
          selectionMode: true,
          onToggleSelected: () {},
        ),
        listPadding: const EdgeInsets.all(16),
      );
      expect(tester.takeException(), isNull);
      return tester.getSize(find.text('Coffee Shop')).width;
    }

    final withoutPill = await nameWidth('Dining');
    final withLongPill = await nameWidth('Food & Dining > Groceries');
    expect(withLongPill, withoutPill);
  });

  testWidgets('a long category label leaves room for the name', (tester) async {
    tester.view.physicalSize = const Size(412, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpTile(
      tester,
      TransactionListTile(
        transaction: buildTransaction(),
        flipSign: false,
        hideAmounts: false,
        categoryLabel: 'Food & Dining > Groceries',
        onEdit: () {},
      ),
    );

    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.text('Coffee Shop')).width, greaterThan(80));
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
