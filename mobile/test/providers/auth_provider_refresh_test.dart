import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/auth_tokens.dart';
import 'package:sure_mobile/models/user.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/services/auth_service.dart';
import 'package:sure_mobile/services/device_service.dart';

class _Tokens extends AuthTokens {
  _Tokens(String accessToken)
      : super(
          accessToken: accessToken,
          refreshToken: 'refresh-$accessToken',
          tokenType: 'Bearer',
          expiresIn: 3600,
          createdAt: 0,
        );

  bool expired = false;

  @override
  bool get isExpired => expired;
}

/// Stores one set of tokens and accepts each refresh token once, like the
/// server, which revokes it on use.
class _FakeAuthService implements AuthService {
  _FakeAuthService(this.stored);

  final _Tokens stored;
  final Set<String> usedRefreshTokens = {};
  final Completer<void> refreshGate = Completer<void>();
  int refreshCalls = 0;
  int logoutCalls = 0;

  @override
  Future<String?> getStoredAuthMode() async => 'token';

  @override
  Future<AuthTokens?> getStoredTokens() async => stored;

  @override
  Future<User?> getStoredUser() async => null;

  @override
  Future<Map<String, dynamic>> refreshToken({
    required String refreshToken,
    required Map<String, String> deviceInfo,
  }) async {
    refreshCalls++;
    await refreshGate.future;
    if (!usedRefreshTokens.add(refreshToken)) return {'success': false, 'error': 'revoked'};
    return {'success': true, 'tokens': _Tokens('new')};
  }

  @override
  Future<void> logout() async => logoutCalls++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeDeviceService implements DeviceService {
  @override
  Future<Map<String, String>> getDeviceInfo() async => const {};

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('concurrent callers share one token refresh', () async {
    final stored = _Tokens('old');
    final service = _FakeAuthService(stored);
    final provider = AuthProvider(authService: service, deviceService: _FakeDeviceService());
    while (provider.isInitializing) {
      await Future<void>.delayed(Duration.zero);
    }
    stored.expired = true;

    final first = provider.getValidAccessToken();
    final second = provider.getValidAccessToken();
    service.refreshGate.complete();

    expect(await Future.wait([first, second]), ['new', 'new']);
    expect(service.refreshCalls, 1);
    expect(service.logoutCalls, 0);
  });

  testWidgets('logout drops cached images so the next session cannot see them',
      (tester) async {
    await tester.runAsync(() async {
      final provider = AuthProvider(
          authService: _FakeAuthService(_Tokens('old')),
          deviceService: _FakeDeviceService());
      while (provider.isInitializing) {
        await Future<void>.delayed(Duration.zero);
      }

      final cache = PaintingBinding.instance.imageCache;
      final image = await createTestImage();
      const key = 'https://sure.test/api/v1/receipts/1/attachments/1';
      cache.putIfAbsent(
          key,
          () => OneFrameImageStreamCompleter(
              SynchronousFuture(ImageInfo(image: image))));
      expect(cache.containsKey(key), isTrue);

      await provider.logout();

      expect(cache.containsKey(key), isFalse);
      expect(cache.liveImageCount, 0);
    });
  });
}
