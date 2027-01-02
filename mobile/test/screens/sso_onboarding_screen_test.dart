import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sure_mobile/l10n/app_localizations.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/screens/sso_onboarding_screen.dart';
import 'package:sure_mobile/theme/sure_theme.dart';

class _FakeAuthProvider extends AuthProvider {
  _FakeAuthProvider({required this.ssoEmailNotVerified});

  @override
  final bool ssoEmailNotVerified;
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  Future<void> pumpOnboarding(
    WidgetTester tester, {
    required bool emailNotVerified,
  }) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<AuthProvider>(
        create: (_) => _FakeAuthProvider(ssoEmailNotVerified: emailNotVerified),
        child: MaterialApp(
          theme: SureTheme.light,
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: const SsoOnboardingScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('explains why an unverified email can only link', (tester) async {
    await pumpOnboarding(tester, emailNotVerified: true);

    expect(
      find.textContaining('did not confirm your email address'),
      findsOneWidget,
    );
    expect(find.text('Link Account'), findsOneWidget);
  });

  testWidgets('shows no such note otherwise', (tester) async {
    await pumpOnboarding(tester, emailNotVerified: false);

    expect(
      find.textContaining('did not confirm your email address'),
      findsNothing,
    );
  });
}
