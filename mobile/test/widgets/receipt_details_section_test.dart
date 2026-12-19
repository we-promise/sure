import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/transaction.dart';
import 'package:sure_mobile/services/api_config.dart';
import 'package:sure_mobile/theme/sure_theme.dart';
import 'package:sure_mobile/widgets/receipt_details_section.dart';

void main() {
  Future<void> pump(WidgetTester tester, TransactionReceipt? receipt,
          {Map<String, String>? headers,
          bool hideAmounts = false,
          String? fallbackCurrency,
          Locale? locale}) =>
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
            body: ReceiptDetailsSection(
                receipt: receipt,
                imageHeaders: headers,
                hideAmounts: hideAmounts,
                fallbackCurrency: fallbackCurrency)),
      ));

  testWidgets('lists items, review reasons and the status', (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'needs_review',
        reviewReasons: const ['items_total_mismatch'],
        lineItems: const [
          ReceiptLineItem(
              name: 'Cheese', amount: '30.00', categoryName: 'Food & Drink')
        ],
      ),
    );

    expect(find.text('Receipt'), findsOneWidget);
    expect(find.text('Needs review'), findsOneWidget);
    expect(find.text("The receipt items don't add up to the total."),
        findsOneWidget);
    expect(find.text('Cheese'), findsOneWidget);
    expect(find.text('Food & Drink'), findsOneWidget);
    expect(find.text('30.00'), findsOneWidget);
  });

  testWidgets('shows review reasons in the app language', (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'needs_review',
        reviewReasons: const ['items_total_mismatch'],
      ),
      locale: const Locale('sv'),
    );

    expect(find.text('Kvittots varor summerar inte till totalbeloppet.'),
        findsOneWidget);
  });

  testWidgets('shows a review reason the app does not know as words',
      (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'needs_review',
        reviewReasons: const ['some_new_check'],
      ),
    );

    expect(find.text('Some new check'), findsOneWidget);
  });

  testWidgets('shows an item amount after its discount', (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'completed',
        lineItems: const [
          ReceiptLineItem(name: 'Cheese', amount: '30.00', discount: '5.00')
        ],
      ),
    );

    expect(find.text('25.00'), findsOneWidget);
    expect(find.text('30.00'), findsNothing);
  });

  testWidgets('shows item amounts in the receipt currency', (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'completed',
        currency: 'EUR',
        lineItems: const [ReceiptLineItem(name: 'Cheese', amount: '30.00')],
      ),
      fallbackCurrency: 'PLN',
    );

    expect(find.text('30.00 EUR'), findsOneWidget);
  });

  testWidgets('shows item amounts in the transaction currency without a receipt one',
      (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'completed',
        lineItems: const [ReceiptLineItem(name: 'Cheese', amount: '30.00')],
      ),
      fallbackCurrency: 'PLN',
    );

    expect(find.text('30.00 PLN'), findsOneWidget);
  });

  testWidgets('masks item amounts when amounts are hidden', (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'completed',
        lineItems: const [
          ReceiptLineItem(
              name: 'Cheese', amount: '30.00', categoryName: 'Food & Drink')
        ],
      ),
      hideAmounts: true,
    );

    expect(find.text('30.00'), findsNothing);
    expect(find.text('••••'), findsOneWidget);
  });

  testWidgets('renders nothing without a receipt', (tester) async {
    await pump(tester, null);

    expect(find.text('Receipt'), findsNothing);
  });

  testWidgets('loads receipt photos with the API credentials', (tester) async {
    ApiConfig.setBaseUrl('https://sure.test');
    addTearDown(() => ApiConfig.setBaseUrl(ApiConfig.defaultBaseUrl));
    await pump(
      tester,
      TransactionReceipt(
        status: 'completed',
        attachments: const [
          TransactionAttachment(
            url: 'https://sure.test/api/v1/transactions/t/attachments/a',
            thumbnailUrl:
                'https://sure.test/api/v1/transactions/t/attachments/a?variant=thumbnail',
            contentType: 'image/jpeg',
            filename: 'r.jpg',
          ),
        ],
      ),
      headers: const {'X-Api-Key': 'key'},
    );

    final image =
        tester.widget<Image>(find.byType(Image)).image as NetworkImage;
    expect(image.url, endsWith('?variant=thumbnail'));
    expect(image.headers, {'X-Api-Key': 'key'});
  });

  testWidgets('keeps the API credentials from photos on another host', (tester) async {
    ApiConfig.setBaseUrl('https://sure.test');
    addTearDown(() => ApiConfig.setBaseUrl(ApiConfig.defaultBaseUrl));
    for (final url in [
      'https://elsewhere.test/r.jpg',
      'http://sure.test/api/v1/transactions/t/attachments/a',
      'https://sure.test:8443/api/v1/transactions/t/attachments/a',
    ]) {
      await pump(
        tester,
        TransactionReceipt(
          status: 'completed',
          attachments: [TransactionAttachment(url: url, contentType: 'image/jpeg', filename: 'r.jpg')],
        ),
        headers: const {'X-Api-Key': 'key'},
      );

      final image = tester.widget<Image>(find.byType(Image)).image as NetworkImage;
      expect(image.url, url);
      expect(image.headers, isNull, reason: url);
    }
  });

  testWidgets('waits for the API credentials before loading receipt photos',
      (tester) async {
    await pump(
      tester,
      TransactionReceipt(
        status: 'completed',
        attachments: const [
          TransactionAttachment(
            url: 'https://sure.test/api/v1/transactions/t/attachments/a',
            contentType: 'image/jpeg',
            filename: 'r.jpg',
          ),
        ],
        lineItems: const [ReceiptLineItem(name: 'Cheese', amount: '30.00')],
      ),
    );

    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(Icons.receipt_long_outlined), findsOneWidget);
    expect(find.text('Cheese'), findsOneWidget);
  });

  testWidgets('asks for a split once the bank has booked the payment', (tester) async {
    await pump(
      tester,
      TransactionReceipt(status: 'needs_review', reviewReasons: const ['split_after_booking']),
    );

    expect(find.text('Split this receipt by category once the bank has booked the payment.'), findsOneWidget);
  });

  testWidgets('asks for a split once the reading is checked', (tester) async {
    await pump(
      tester,
      TransactionReceipt(status: 'needs_review', reviewReasons: const ['split_after_review']),
    );

    expect(
        find.text('This receipt has items in several categories. Check what was read, then split it by category.'),
        findsOneWidget);
  });
}
