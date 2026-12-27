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
  Future<String?> getStoredAuthMode() async => null;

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
  }

  @override
  Future<void> clearSessionOwner() async {}

  @override
  Future<void> logout() async {
    logoutCalls++;
    final error = logoutError;
    logoutError = null;
    if (error != null) throw error;
  }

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

  test('a failed logout still erases local data before the next sign-in',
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
  });

  test('a sign-in superseded while saving its owner keeps the newer session',
      () async {
    final gate = Completer<void>();
    final authService = _FakeAuthService()..ownerSaveGate = gate;
    final provider = AuthProvider(authService: authService);
    await _settle(provider);

    final superseded = provider.loginWithApiKey(apiKey: 'key-A');
    while (authService.savedOwners.isEmpty) {
      await Future<void>.delayed(Duration.zero);
    }
    authService.ownerSaveGate = null;
    await provider.invalidateAuthentication();
    expect(await provider.loginWithApiKey(apiKey: 'key-B'), isTrue);
    final marker = provider.sessionMarker;

    gate.complete();
    expect(await superseded, isFalse);
    expect(provider.isAuthenticated, isTrue);
    expect(provider.sessionMarker, marker);
    expect(provider.errorMessage, isNull);
  });

  test('a sign-in superseded during cleanup keeps the newer session', () async {
    final gate = Completer<void>();
    var clearCalls = 0;
    final provider = AuthProvider(
      authService: _FakeAuthService(),
      clearSessionData: () async {
        if (++clearCalls == 1) await gate.future;
      },
    );
    await _settle(provider);

    final superseded = provider.loginWithApiKey(apiKey: 'key-A');
    while (clearCalls == 0) {
      await Future<void>.delayed(Duration.zero);
    }
    await provider.invalidateAuthentication();
    expect(await provider.loginWithApiKey(apiKey: 'key-B'), isTrue);
    final marker = provider.sessionMarker;

    gate.complete();
    expect(await superseded, isFalse);
    expect(provider.isAuthenticated, isTrue);
    expect(provider.sessionMarker, marker);
    expect(provider.errorMessage, isNull);
  });
}
