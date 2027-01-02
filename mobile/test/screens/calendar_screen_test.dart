import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/models/account.dart';
import 'package:sure_mobile/providers/accounts_provider.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/providers/privacy_provider.dart';
import 'package:sure_mobile/providers/transactions_provider.dart';
import 'package:sure_mobile/screens/calendar_screen.dart';

class _SignedOutAuthProvider extends ChangeNotifier implements AuthProvider {
  @override
  Future<String?> getValidAccessToken() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _EmptyAccountsProvider extends ChangeNotifier
    implements AccountsProvider {
  @override
  List<Account> get accounts => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _UnusedTransactionsProvider extends ChangeNotifier
    implements TransactionsProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  Future<void> pumpCalendar(WidgetTester tester, Locale locale) async {
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<AuthProvider>(
              create: (_) => _SignedOutAuthProvider()),
          ChangeNotifierProvider<AccountsProvider>(
              create: (_) => _EmptyAccountsProvider()),
          ChangeNotifierProvider<TransactionsProvider>(
              create: (_) => _UnusedTransactionsProvider()),
          ChangeNotifierProvider<PrivacyProvider>(
              create: (_) => PrivacyProvider(initialHidden: false)),
        ],
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const CalendarScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('names each weekday in Traditional Chinese', (tester) async {
    await pumpCalendar(tester, const Locale('zh', 'TW'));

    final offsets = [
      for (final day in ['日', '一', '二', '三', '四', '五', '六'])
        tester.getCenter(find.text(day)).dx,
    ];
    expect(offsets, orderedEquals([...offsets]..sort()));
  });

  testWidgets('keeps single-letter weekdays in English', (tester) async {
    await pumpCalendar(tester, const Locale('en'));

    expect(find.text('S'), findsNWidgets(2));
    expect(find.text('M'), findsOneWidget);
    expect(find.text('T'), findsNWidgets(2));
    expect(find.text('W'), findsOneWidget);
    expect(find.text('F'), findsOneWidget);
  });
}
