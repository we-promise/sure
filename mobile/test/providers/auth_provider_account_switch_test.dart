import 'dart:async';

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
  String? storedApiKey;
  bool localCleanupPending = false;
  bool credentialWritePending = false;
  final ssoResponses = <Uri, Completer<Map<String, dynamic>>>{};
  final List<String> savedOwners = [];
  int logoutCalls = 0;
  Completer<void>? ownerReadGate;
  Completer<void>? ownerSaveGate;
  Object? logoutError;

  @override
  Future<String?> getStoredSessionOwner() async {
    await ownerReadGate?.future;
    return storedOwner;
  }

  @override
  Future<String?> getStoredAuthMode() async =>
      storedApiKey == null ? null : 'api_key';

  @override
  Future<String?> getStoredApiKey() async => storedApiKey;

  @override
  Future<bool> hasPendingLocalCleanup() async => localCleanupPending;

  @override
  Future<void> markLocalCleanupPending() async => localCleanupPending = true;

  @override
  Future<void> clearLocalCleanupPending() async => localCleanupPending = false;

  @override
  Future<bool> hasPendingCredentialWrite() async => credentialWritePending;

  @override
  Future<void> clearPendingCredentialWrite() async =>
      credentialWritePending = false;

  @override
  Future<void> saveAuthenticatedSession({
    AuthTokens? tokens,
    User? user,
    String? apiKey,
  }) async {
    storedApiKey = apiKey;
  }

  @override
  Future<Map<String, dynamic>> handleSsoCallback(Uri uri) =>
      ssoResponses[uri]!.future;

  @override
  Future<AuthTokens?> getStoredTokens() async => null;

  @override
  Future<User?> getStoredUser() async => null;

  @override
  Future<Map<String, dynamic>> loginWithApiKey({required String apiKey}) async =>
      {'success': true};

  @override
  Future<void> saveSessionOwner(String owner) async {
    savedOwners.add(owner);
    await ownerSaveGate?.future;
    storedOwner = owner;
  }

  @override
  Future<void> clearSessionOwner() async => storedOwner = null;

  @override
  Future<void> logout() async {
    logoutCalls++;
    final error = logoutError;
    logoutError = null;
    if (error != null) throw error;
    storedApiKey = null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _settle(AuthProvider provider) async {
  for (var i = 0; i < 5 && provider.isInitializing; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Map<String, dynamic> _ssoSuccess(String userId) => {
      'success': true,
      'tokens': AuthTokens(
        accessToken: 'token-$userId',
        refreshToken: 'refresh-$userId',
        tokenType: 'Bearer',
        expiresIn: 3600,
        createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      ),
      'user': User(
        id: userId,
        email: '$userId@example.test',
        uiLayout: 'dashboard',
        aiEnabled: false,
      ),
    };

void main() {
  test(
      'a failed local-data clear rejects an account switch instead of exposing '
      'the new session', () async {
    var clearCalls = 0;
    var invalidateCalls = 0;
    var failClear = false;
    final provider = AuthProvider(
      authService: _FakeAuthService(),
      clearSessionData: () async {
        clearCalls++;
        if (failClear) throw StateError('disk full');
      },
      invalidateSessionWork: () => invalidateCalls++,
    );
    await _settle(provider);

    // First sign-in establishes session owner A.
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(provider.isAuthenticated, isTrue);
    clearCalls = 0;
    invalidateCalls = 0;
    failClear = true;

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
    clearCalls = 0;

    // The owner changes, the clear succeeds, and the new session is recorded.
    expect(await provider.loginWithApiKey(apiKey: 'key-B'), isTrue);
    expect(clearCalls, 1);
    expect(provider.isAuthenticated, isTrue);
    expect(provider.sessionOwnerId, isNot(ownerA));
    expect(authService.savedOwners.length, 2);
  });

  test('a sign-in with no recorded owner erases leftover local data', () async {
    var clearCalls = 0;
    final provider = AuthProvider(
      authService: _FakeAuthService(),
      clearSessionData: () async => clearCalls++,
    );
    await _settle(provider);

    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(clearCalls, 1);
  });

  test('re-authenticating as the same owner keeps local data', () async {
    var clearCalls = 0;
    final provider = AuthProvider(
      authService: _FakeAuthService(),
      clearSessionData: () async => clearCalls++,
    );
    await _settle(provider);
    await provider.loginWithApiKey(apiKey: 'key-A');
    clearCalls = 0;

    await provider.invalidateAuthentication();
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(clearCalls, 0);
  });

  test('a sign-in waits for the stored owner before reconciling', () async {
    // Learn the owner id this key maps to.
    final first = _FakeAuthService();
    final firstProvider = AuthProvider(authService: first);
    await firstProvider.loginWithApiKey(apiKey: 'key-A');

    var clearCalls = 0;
    final authService = _FakeAuthService()
      ..storedOwner = first.savedOwners.single
      ..ownerReadGate = Completer<void>();
    final provider = AuthProvider(
      authService: authService,
      clearSessionData: () async => clearCalls++,
    );
    final login = provider.loginWithApiKey(apiKey: 'key-A');
    await Future<void>.delayed(Duration.zero);
    authService.ownerReadGate!.complete();

    expect(await login, isTrue);
    expect(clearCalls, 0);
  });

  test('a logout while the owner is being saved rejects the sign-in', () async {
    final authService = _FakeAuthService()..ownerSaveGate = Completer<void>();
    final provider = AuthProvider(authService: authService);
    await _settle(provider);

    final login = provider.loginWithApiKey(apiKey: 'key-A');
    while (authService.savedOwners.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    final logout = provider.logout();
    authService.ownerSaveGate!.complete();

    expect(await login, isFalse);
    await logout;
    expect(provider.isAuthenticated, isFalse);
    expect(provider.sessionMarker, isNull);
  });

  test('retrying a failed session expiry does not erase local data', () async {
    var clearCalls = 0;
    final authService = _FakeAuthService();
    final provider = AuthProvider(
      authService: authService,
      clearSessionData: () async => clearCalls++,
    );
    await _settle(provider);
    await provider.loginWithApiKey(apiKey: 'key-A');
    clearCalls = 0;

    authService.logoutError = StateError('keystore busy');
    await expectLater(provider.invalidateAuthentication(), throwsStateError);
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(clearCalls, 0);
  });

  test(
    'a failed logout still erases local data before the next sign-in',
    () async {
      var clearCalls = 0;
      var failClear = false;
      final provider = AuthProvider(
        authService: _FakeAuthService(),
        clearSessionData: () async {
          clearCalls++;
          if (failClear) throw StateError('database locked');
        },
      );
      await _settle(provider);
      await provider.loginWithApiKey(apiKey: 'key-A');

      failClear = true;
      await expectLater(provider.logout(), throwsStateError);
      clearCalls = 0;
      expect(await provider.loginWithApiKey(apiKey: 'key-A'), isFalse);
      expect(clearCalls, 1);

      failClear = false;
      expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    },
  );

  test(
    'failed explicit logout cleanup resumes before restoring after restart',
    () async {
      final service = _FakeAuthService();
      final provider = AuthProvider(
        authService: service,
        clearSessionData: () async {
          if (service.storedOwner != null) throw StateError('disk busy');
        },
      );
      expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
      await expectLater(provider.logout(), throwsStateError);
      expect(service.localCleanupPending, isTrue);
      expect(service.storedApiKey, isNull);

      var cleared = false;
      final restarted = AuthProvider(
        authService: service,
        clearSessionData: () async => cleared = true,
      );
      await _settle(restarted);
      expect(cleared, isTrue);
      expect(service.localCleanupPending, isFalse);
      expect(restarted.isAuthenticated, isFalse);
      expect(await restarted.loginWithApiKey(apiKey: 'key-A'), isTrue);
    },
  );

  test('interrupted credential writes are discarded on startup', () async {
    final service = _FakeAuthService()
      ..credentialWritePending = true
      ..storedApiKey = 'partial-key';
    var cleared = false;
    final provider = AuthProvider(
      authService: service,
      clearSessionData: () async => cleared = true,
    );
    await _settle(provider);
    expect(await provider.getValidAccessToken(), isNull);
    expect(service.storedApiKey, isNull);
    expect(await provider.loginWithApiKey(apiKey: 'key-B'), isTrue);
    expect(cleared, isTrue);
  });

  test(
    'a sign-in superseded while saving its owner keeps the newer session',
    () async {
      final gate = Completer<void>();
      final authService = _FakeAuthService()..ownerSaveGate = gate;
      final provider = AuthProvider(authService: authService);

      final superseded = provider.loginWithApiKey(apiKey: 'key-A');
      while (authService.savedOwners.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      authService.ownerSaveGate = null;
      final newer = provider.loginWithApiKey(apiKey: 'key-B');
      expect(await provider.getValidAccessToken(), isNull);

      gate.complete();
      expect(await superseded, isFalse);
      expect(await newer, isTrue);
      expect(await provider.getValidAccessToken(), 'key-B');
      expect(authService.storedOwner, provider.sessionOwnerId);
      expect(provider.errorMessage, isNull);
    },
  );

  test('replacement sign-in waits for suspended owner cleanup', () async {
    final gate = Completer<void>();
    final cleanupStarted = Completer<void>();
    var blockCleanup = false;
    final authService = _FakeAuthService();
    final provider = AuthProvider(
      authService: authService,
      clearSessionData: () async {
        if (!blockCleanup) return;
        blockCleanup = false;
        cleanupStarted.complete();
        await gate.future;
      },
    );
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);

    blockCleanup = true;
    final superseded = provider.loginWithApiKey(apiKey: 'key-B');
    await cleanupStarted.future;
    expect(await provider.getValidAccessToken(), isNull);
    expect(authService.storedApiKey, isNull);
    final invalidate = provider.invalidateAuthentication();
    final newer = provider.loginWithApiKey(apiKey: 'key-C');
    await Future<void>.delayed(Duration.zero);
    expect(provider.isAuthenticated, isFalse);

    gate.complete();
    expect(await superseded, isFalse);
    await invalidate;
    expect(await newer, isTrue);
    expect(await provider.getValidAccessToken(), 'key-C');
    expect(authService.storedOwner, provider.sessionOwnerId);
  });

  test(
    'a late SSO response cannot replace a newer authenticated user',
    () async {
      final service = _FakeAuthService();
      final provider = AuthProvider(authService: service);
      await _settle(provider);
      final a = Uri.parse('sureapp://oauth?code=a');
      final b = Uri.parse('sureapp://oauth?code=b');
      service.ssoResponses[a] = Completer<Map<String, dynamic>>();
      service.ssoResponses[b] = Completer<Map<String, dynamic>>();

      final first = provider.handleSsoCallback(a);
      await Future<void>.delayed(Duration.zero);
      final second = provider.handleSsoCallback(b);
      service.ssoResponses[b]!.complete(_ssoSuccess('b'));
      expect(await second, isTrue);
      final marker = provider.sessionMarker;
      service.ssoResponses[a]!.complete(_ssoSuccess('a'));
      expect(await first, isFalse);
      expect(await provider.getValidAccessToken(), 'token-b');
      expect(service.storedOwner, 'user:b');
      expect(provider.sessionMarker, marker);
    },
  );

  test('overlapping sign-ins share the retry of a failed logout', () async {
    final service = _FakeAuthService();
    final retryStarted = Completer<void>();
    final releaseRetry = Completer<void>();
    var eraseCount = 0;
    final provider = AuthProvider(
      authService: service,
      clearSessionData: () async {
        final attempt = ++eraseCount;
        if (attempt == 2) throw StateError('disk busy');
        if (attempt == 3) {
          retryStarted.complete();
          await releaseRetry.future;
        }
      },
    );
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    await expectLater(provider.logout(), throwsStateError);
    final first = provider.loginWithApiKey(apiKey: 'key-B');
    await retryStarted.future;
    final second = provider.loginWithApiKey(apiKey: 'key-C');
    await Future<void>.delayed(Duration.zero);
    expect(eraseCount, 3);
    expect(provider.isAuthenticated, isFalse);

    releaseRetry.complete();
    expect(await first, isFalse);
    expect(await second, isTrue);
    expect(eraseCount, 3);
    expect(await provider.getValidAccessToken(), 'key-C');
  });

}
