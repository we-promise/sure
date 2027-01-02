import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/l10n/app_localizations_fr.dart';
import 'package:sure_mobile/l10n/auth_error_message.dart';
import 'package:sure_mobile/models/auth_tokens.dart';
import 'package:sure_mobile/models/user.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/services/auth_service.dart';
import 'package:sure_mobile/services/api_config.dart';
import 'package:sure_mobile/services/device_service.dart';

/// Auth service stub that returns canned results without touching the network
/// or secure storage, so the provider's session-reconciliation logic can be
/// exercised directly.
class _FakeAuthService implements AuthService {
  String? storedOwner;
  String? storedApiKey;
  AuthTokens? storedTokens;
  User? storedUser;
  Object? ownerReadError;
  Object? markCleanupError;
  Object? saveUserError;
  bool localCleanupPending = false;
  bool credentialWritePending = false;
  final ssoResponses = <Uri, Completer<Map<String, dynamic>>>{};
  final List<String> savedOwners = [];
  int logoutCalls = 0;
  int refreshCalls = 0;
  Completer<void>? ownerReadGate;
  Completer<void>? ownerSaveGate;
  Object? logoutError;

  @override
  Future<String?> getStoredSessionOwner() async {
    await ownerReadGate?.future;
    final error = ownerReadError;
    ownerReadError = null;
    if (error != null) throw error;
    return storedOwner;
  }

  @override
  Future<String?> getStoredAuthMode() async =>
      storedApiKey == null ? null : 'api_key';

  @override
  Future<String?> getStoredApiKey() async => storedApiKey;

  @override
  Future<bool?> pendingLocalCleanupDiscardsWork() async =>
      localCleanupPending ? false : null;

  @override
  Future<void> markLocalCleanupPending({required bool discard}) async {
    if (markCleanupError case final error?) throw error;
    localCleanupPending = true;
  }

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
    storedTokens = tokens;
    storedUser = user;
  }

  @override
  Future<Map<String, dynamic>> handleSsoCallback(Uri uri) =>
      ssoResponses[uri]!.future;

  @override
  Future<AuthTokens?> getStoredTokens() async => storedTokens;

  @override
  Future<User?> getStoredUser() async => storedUser;

  @override
  Future<Map<String, dynamic>> enableAi({required String accessToken}) async =>
      {'success': true, 'user': storedUser};

  @override
  Future<void> saveUser(User user) async {
    if (saveUserError case final error?) throw error;
    storedUser = user;
  }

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
  Future<Map<String, dynamic>> refreshToken({
    required String refreshToken,
    required Map<String, String> deviceInfo,
  }) async {
    refreshCalls++;
    return {'success': false};
  }

  @override
  Future<void> logout() async {
    logoutCalls++;
    final error = logoutError;
    logoutError = null;
    if (error != null) throw error;
    storedApiKey = null;
    storedTokens = null;
    storedUser = null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDeviceService extends DeviceService {
  @override
  Future<Map<String, String>> getDeviceInfo() async => {};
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
      clearSessionData: (_, __) async {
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
      provider.cleanupFailure,
      AuthCleanupFailure.unsafeSession,
    );
    final french = AppLocalizationsFr();
    expect(authErrorMessage(french, provider), french.authCleanupUnsafeSession);
  });

  test('a successful local-data clear lets an account switch through', () async {
    var clearCalls = 0;
    final authService = _FakeAuthService();
    final provider = AuthProvider(
      authService: authService,
      clearSessionData: (_, __) async => clearCalls++,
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
      clearSessionData: (_, __) async => clearCalls++,
    );
    await _settle(provider);

    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(clearCalls, 1);
  });

  test('re-authenticating as the same owner keeps local data', () async {
    var clearCalls = 0;
    final provider = AuthProvider(
      authService: _FakeAuthService(),
      clearSessionData: (_, __) async => clearCalls++,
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
      clearSessionData: (_, __) async => clearCalls++,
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
      clearSessionData: (_, __) async => clearCalls++,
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
        clearSessionData: (_, __) async {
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
        clearSessionData: (_, __) async {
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
        clearSessionData: (_, __) async => cleared = true,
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
      clearSessionData: (_, __) async => cleared = true,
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
      clearSessionData: (_, __) async {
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
      expect(service.storedOwner, endsWith('|user:b'));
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
      clearSessionData: (_, __) async {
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


  test('upgrade quarantines ownerless data before restoring credentials', () async {
    final service = _FakeAuthService()..storedApiKey = 'legacy-key';
    final owners = <String?>[];
    final provider = AuthProvider(
      authService: service,
      clearSessionData: (owner, discard) async {
        expect(discard, isFalse);
        owners.add(owner);
      },
    );
    await _settle(provider);
    expect(owners, [null]);
    expect(await provider.getValidAccessToken(), 'legacy-key');
    expect(service.storedOwner, isNotNull);
  });

  test('an unreadable owner is retried before same-owner sign-in', () async {
    final service = _FakeAuthService();
    final first = AuthProvider(authService: service);
    expect(await first.loginWithApiKey(apiKey: 'key-A'), isTrue);
    service.ownerReadError = StateError('keystore busy');
    var cleared = false;
    final restarted = AuthProvider(
      authService: service,
      clearSessionData: (_, __) async => cleared = true,
    );
    expect(await restarted.loginWithApiKey(apiKey: 'key-A'), isTrue);
    expect(cleared, isFalse);
  });

  test('a stored bearer token without a decoded user is never restored', () async {
    final service = _FakeAuthService()
      ..storedTokens = _ssoSuccess('a')['tokens'] as AuthTokens;
    var cleared = false;
    final provider = AuthProvider(
      authService: service,
      clearSessionData: (_, discard) async {
        expect(discard, isFalse);
        cleared = true;
      },
    );
    await _settle(provider);
    expect(await provider.getValidAccessToken(), isNull);
    expect(cleared, isTrue);
  });

  test('a surviving bearer token cannot restore a logged-out session', () async {
    final service = _FakeAuthService();
    final uri = Uri.parse('sureapp://oauth?code=a');
    service.ssoResponses[uri] =
        Completer<Map<String, dynamic>>()..complete(_ssoSuccess('a'));
    var cleaned = 0;
    final provider = AuthProvider(
      authService: service,
      clearSessionData: (_, __) async => cleaned++,
    );
    expect(await provider.handleSsoCallback(uri), isTrue);
    service.logoutError = StateError('credential deletion failed');
    await expectLater(provider.logout(), throwsStateError);
    expect(service.storedTokens, isNotNull);
    expect(service.localCleanupPending, isTrue);
    expect(cleaned, 2);

    final restarted = AuthProvider(authService: service);
    await _settle(restarted);
    expect(await restarted.getValidAccessToken(), isNull);
    expect(service.storedTokens, isNull);
    expect(service.localCleanupPending, isFalse);
  });

  test('a failed cleanup marker does not skip other cleanup steps', () async {
    final service = _FakeAuthService();
    var cleaned = 0;
    final provider = AuthProvider(
      authService: service,
      clearSessionData: (_, __) async => cleaned++,
    );
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isTrue);
    service.markCleanupError = StateError('could not write marker');
    await expectLater(provider.logout(), throwsStateError);
    expect(service.storedApiKey, isNull);
    expect(cleaned, 2);
    expect(await provider.loginWithApiKey(apiKey: 'key-A'), isFalse);
    expect(provider.cleanupFailure, AuthCleanupFailure.pendingCleanup);
    final french = AppLocalizationsFr();
    expect(authErrorMessage(french, provider), french.authCleanupPending);
  });

  test('same-owner SSO resets provider memory and keeps offline data', () async {
    final service = _FakeAuthService();
    var memoryClears = 0;
    var diskClears = 0;
    final provider = AuthProvider(
      authService: service,
      clearSessionMemory: () async => memoryClears++,
      clearSessionData: (_, __) async => diskClears++,
    );
    final uri = Uri.parse('sureapp://oauth?code=a');
    service.ssoResponses[uri] =
        Completer<Map<String, dynamic>>()..complete(_ssoSuccess('a'));
    expect(await provider.handleSsoCallback(uri), isTrue);
    expect(await provider.handleSsoCallback(uri), isTrue);
    expect(diskClears, 1);
    expect(memoryClears, 1);
  });

  test('SSO replacement and restart both use bearer headers', () async {
    final service = _FakeAuthService();
    final first = AuthProvider(authService: service);
    expect(await first.loginWithApiKey(apiKey: 'key-A'), isTrue);
    final uri = Uri.parse('sureapp://oauth?code=b');
    service.ssoResponses[uri] =
        Completer<Map<String, dynamic>>()..complete(_ssoSuccess('b'));
    expect(await first.handleSsoCallback(uri), isTrue);
    expect(service.storedApiKey, isNull);
    expect(ApiConfig.getAuthHeaders('token-b')['Authorization'], 'Bearer token-b');

    final restarted = AuthProvider(authService: service);
    await _settle(restarted);
    expect(await restarted.getValidAccessToken(), 'token-b');
    expect(ApiConfig.getAuthHeaders('token-b')['Authorization'], 'Bearer token-b');
  });

  test('AI preference storage failure returns false with a live session', () async {
    final service = _FakeAuthService();
    final provider = AuthProvider(authService: service);
    final uri = Uri.parse('sureapp://oauth?code=a');
    service.ssoResponses[uri] =
        Completer<Map<String, dynamic>>()..complete(_ssoSuccess('a'));
    expect(await provider.handleSsoCallback(uri), isTrue);
    service.saveUserError = StateError('keystore busy');
    expect(await provider.enableAi(), isFalse);
    expect(await provider.getValidAccessToken(), 'token-a');
  });


  test('rejected refresh returns no token when credential cleanup fails', () async {
    final service = _FakeAuthService();
    final provider = AuthProvider(
      authService: service,
      deviceService: _FakeDeviceService(),
    );
    final expired = _ssoSuccess('a')
      ..['tokens'] = AuthTokens(
        accessToken: 'expired', refreshToken: 'revoked', tokenType: 'Bearer',
        expiresIn: 1, createdAt: 0,
      );
    final uri = Uri.parse('sureapp://oauth?code=a');
    service.ssoResponses[uri] =
        Completer<Map<String, dynamic>>()..complete(expired);
    expect(await provider.handleSsoCallback(uri), isTrue);
    service.logoutError = StateError('keystore busy');

    expect(await provider.getValidAccessToken(), isNull);
    expect(service.refreshCalls, 1);
    expect(provider.cleanupFailure, AuthCleanupFailure.pendingCleanup);
  });

}
