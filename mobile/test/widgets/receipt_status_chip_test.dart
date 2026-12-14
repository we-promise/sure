import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/theme/sure_theme.dart';
import 'package:sure_mobile/widgets/receipt_status_chip.dart';

void main() {
  Transaction transaction(String? status) => Transaction(
        accountId: 'acct_1',
        name: 'Corner Grocer',
        date: '2026-11-14',
        amount: r'$50.00',
        currency: 'USD',
        nature: 'expense',
        receipt: status == null ? null : TransactionReceipt(status: status),
      );

  Future<void> pump(WidgetTester tester, Transaction t, {Locale? locale, double? width}) =>
      tester.pumpWidget(MaterialApp(
        theme: SureTheme.light,
        locale: locale,
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [ReceiptStatusChip(transaction: t)],
              ),
            ),
          ),
        ),
      ));

  testWidgets('shows needs review', (tester) async {
    await pump(tester, transaction('needs_review'));
    expect(find.text('Needs review'), findsOneWidget);
  });

  testWidgets('shows a receipt that could not be read', (tester) async {
    await pump(tester, transaction('failed'));
    expect(find.text("Couldn't read the receipt"), findsOneWidget);
  });

  testWidgets('shows processing', (tester) async {
    await pump(tester, transaction('processing'));
    expect(find.text('Processing receipt…'), findsOneWidget);
  });

  testWidgets('a long label fits a narrow transaction row', (tester) async {
    for (final status in ['processing', 'needs_review', 'failed']) {
      await pump(tester, transaction(status), locale: const Locale('sv'), width: 160);
      expect(tester.takeException(), isNull, reason: status);
      expect(tester.getSize(find.byType(ReceiptStatusChip)).width, lessThanOrEqualTo(160));
    }
  });

  testWidgets('keeps its size when the label fits', (tester) async {
    await pump(tester, transaction('needs_review'));
    final roomy = tester.getSize(find.byType(ReceiptStatusChip));

    await pump(tester, transaction('needs_review'), width: roomy.width + 40);

    expect(tester.getSize(find.byType(ReceiptStatusChip)), roomy);
  });

  testWidgets('shows nothing for a read receipt or no receipt', (tester) async {
    await pump(tester, transaction('completed'));
    expect(find.byType(Text), findsNothing);

    await pump(tester, transaction(null));
    expect(find.byType(Text), findsNothing);
  });
}
