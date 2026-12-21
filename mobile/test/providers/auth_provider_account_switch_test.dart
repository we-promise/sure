import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/auth_tokens.dart';
import 'package:sure_mobile/models/user.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/services/auth_service.dart';

/// Auth service stub that returns canned results without touching the network
/// or secure storage, so the provider's session-reconciliation logic can be
/// exercised directly.
class _FakeAuthService implements AuthService {
  String? storedOwner;
  final List<String> savedOwners = [];
  int logoutCalls = 0;

  @override
  Future<String?> getStoredSessionOwner() async => storedOwner;

  @override
  Future<String?> getStoredAuthMode() async => null;

  @override
  Future<AuthTokens?> getStoredTokens() async => null;

  @override
  Future<User?> getStoredUser() async => null;

  @override
  Future<Map<String, dynamic>> loginWithApiKey({required String apiKey}) async =>
      {'success': true};

  @override
  Future<void> saveSessionOwner(String owner) async => savedOwners.add(owner);

  @override
  Future<void> clearSessionOwner() async {}

  @override
  Future<void> logout() async => logoutCalls++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _settle(AuthProvider provider) async {
  for (var i = 0; i < 5 && provider.isInitializing; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  test(
      'a failed local-data clear rejects an account switch instead of exposing '
      'the new session', () async {
    var clearCalls = 0;
    var invalidateCalls = 0;
    final provider = AuthProvider(
      authService: _FakeAuthService(),
      clearSessionData: () async {
        clearCalls++;
        throw StateError('disk full');
      },
      invalidateSessionWork: () => invalidateCalls++,
    );
    await _settle(provider);

    // First sign-in establishes session owner A without any reconciliation.
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(provider.isAuthenticated, isTrue);
    expect(clearCalls, 0);

    // Switching to owner B must erase A's cached data first. That clear fails,
    // so the switch is rejected and B's session is never exposed.
    expect(await provider.loginWithApiKey(apiKey: 'key-B'), isFalse);
    expect(clearCalls, 1);
    // In-flight session work was invalidated before the (failed) clear ran.
    expect(invalidateCalls, 1);
    expect(provider.isAuthenticated, isFalse);
    expect(
      provider.errorMessage,
      'Unable to safely switch accounts. Please try signing in again.',
    );
  });

  test('a successful local-data clear lets an account switch through', () async {
    var clearCalls = 0;
    final authService = _FakeAuthService();
    final provider = AuthProvider(
      authService: authService,
      clearSessionData: () async => clearCalls++,
      invalidateSessionWork: () {},
    );
    await _settle(provider);

    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    final ownerA = provider.sessionOwnerId;

    // The owner changes, the clear succeeds, and the new session is recorded.
    expect(await provider.loginWithApiKey(apiKey: 'key-B'), isTrue);
    expect(clearCalls, 1);
    expect(provider.isAuthenticated, isTrue);
    expect(provider.sessionOwnerId, isNot(ownerA));
    expect(authService.savedOwners.length, 2);
  });
}
