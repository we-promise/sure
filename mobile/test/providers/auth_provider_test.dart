import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sure_mobile/models/auth_tokens.dart';
import 'package:sure_mobile/models/user.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/services/api_config.dart';
import 'package:sure_mobile/services/auth_service.dart';

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Sure',
      packageName: 'com.sure.mobile',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  tearDown(() {
    ApiConfig.setBaseUrl(ApiConfig.defaultBaseUrl);
  });

  test('applies and persists a profile for the current session', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'GET' && request.uri.path == '/api/v1/users/me') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(_userPayload(
            id: 'user-a',
            email: 'refreshed@example.test',
          )));
        await request.response.close();
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    final tokens = AuthTokens(
      accessToken: 'access-a',
      refreshToken: 'refresh-a',
      tokenType: 'Bearer',
      expiresIn: 3600,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final storedUser = User.fromJson(_userPayload(
      id: 'user-a',
      email: 'stored@example.test',
    ));
    FlutterSecureStorage.setMockInitialValues({
      'auth_tokens': jsonEncode(tokens.toJson()),
      'user_data': jsonEncode(storedUser.toJson()),
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await _waitForInitialization(provider);

      await provider.refreshCurrentUser();

      expect(provider.user?.email, 'refreshed@example.test');
      expect(
        (await AuthService().getStoredUser())?.email,
        'refreshed@example.test',
      );
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('does not let an older profile response overwrite a newer one',
      () async {
    final olderRequestStarted = Completer<void>();
    final releaseOlderResponse = Completer<void>();
    final olderResponseSent = Completer<void>();
    var requestCount = 0;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'GET' && request.uri.path == '/api/v1/users/me') {
        requestCount++;
        if (requestCount == 1) {
          if (!olderRequestStarted.isCompleted) olderRequestStarted.complete();
          await releaseOlderResponse.future;
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(_userPayload(
              id: 'user-a',
              email: 'older@example.test',
            )));
          await request.response.close();
          if (!olderResponseSent.isCompleted) olderResponseSent.complete();
        } else {
          request.response
            ..statusCode = 200
            ..headers.contentType = ContentType.json
            ..write(jsonEncode(_userPayload(
              id: 'user-a',
              email: 'newer@example.test',
            )));
          await request.response.close();
        }
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    final tokens = AuthTokens(
      accessToken: 'access-a',
      refreshToken: 'refresh-a',
      tokenType: 'Bearer',
      expiresIn: 3600,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final storedUser = User.fromJson(_userPayload(
      id: 'user-a',
      email: 'stored@example.test',
    ));
    FlutterSecureStorage.setMockInitialValues({
      'auth_tokens': jsonEncode(tokens.toJson()),
      'user_data': jsonEncode(storedUser.toJson()),
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await olderRequestStarted.future.timeout(const Duration(seconds: 5));

      await provider.refreshCurrentUser();

      expect(provider.user?.email, 'newer@example.test');
      expect(
        (await AuthService().getStoredUser())?.email,
        'newer@example.test',
      );

      releaseOlderResponse.complete();
      await olderResponseSent.future.timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(provider.user?.email, 'newer@example.test');
      expect(
        (await AuthService().getStoredUser())?.email,
        'newer@example.test',
      );
    } finally {
      if (!releaseOlderResponse.isCompleted) releaseOlderResponse.complete();
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('a stale profile response does not overwrite the AI state', () async {
    final profileStarted = Completer<void>();
    final releaseProfile = Completer<void>();
    final profileSent = Completer<void>();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/auth/login') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'access_token': 'access-a',
            'refresh_token': 'refresh-a',
            'token_type': 'Bearer',
            'expires_in': 3600,
            'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'user': _userPayload(id: 'user-a'),
          }));
        await request.response.close();
      } else if (request.method == 'GET' &&
          request.uri.path == '/api/v1/users/me') {
        if (!profileStarted.isCompleted) profileStarted.complete();
        await releaseProfile.future;
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(_userPayload(id: 'user-a')));
        await request.response.close();
        if (!profileSent.isCompleted) profileSent.complete();
      } else if (request.method == 'PATCH' &&
          request.uri.path == '/api/v1/auth/enable_ai') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'user': _userPayload(id: 'user-a', aiEnabled: true),
          }));
        await request.response.close();
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await _waitForInitialization(provider);

      expect(
        await provider.login(
          email: 'user@example.test',
          password: 'password',
        ),
        isTrue,
      );
      expect(provider.user?.aiEnabled, isFalse);

      final profile = provider.refreshCurrentUser();
      await profileStarted.future.timeout(const Duration(seconds: 5));

      expect(await provider.enableAi(), isTrue);
      expect(provider.user?.aiEnabled, isTrue);

      releaseProfile.complete();
      await profileSent.future.timeout(const Duration(seconds: 5));
      await profile;

      expect(provider.user?.aiEnabled, isTrue);
      expect((await AuthService().getStoredUser())?.aiEnabled, isTrue);
    } finally {
      if (!releaseProfile.isCompleted) releaseProfile.complete();
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('does not persist an AI update that finishes after logout', () async {
    final enableStarted = Completer<void>();
    final releaseEnable = Completer<void>();
    final enableSent = Completer<void>();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/auth/login') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'access_token': 'access-a',
            'refresh_token': 'refresh-a',
            'token_type': 'Bearer',
            'expires_in': 3600,
            'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'user': _userPayload(id: 'user-a'),
          }));
        await request.response.close();
      } else if (request.method == 'PATCH' &&
          request.uri.path == '/api/v1/auth/enable_ai') {
        if (!enableStarted.isCompleted) enableStarted.complete();
        await releaseEnable.future;
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'user': _userPayload(id: 'user-a', aiEnabled: true),
          }));
        await request.response.close();
        if (!enableSent.isCompleted) enableSent.complete();
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await _waitForInitialization(provider);

      expect(
        await provider.login(
          email: 'user@example.test',
          password: 'password',
        ),
        isTrue,
      );
      expect(provider.user?.aiEnabled, isFalse);

      final enable = provider.enableAi();
      await enableStarted.future.timeout(const Duration(seconds: 5));

      await provider.logout();
      releaseEnable.complete();
      await enableSent.future.timeout(const Duration(seconds: 5));

      expect(await enable, isFalse);
      expect(provider.user, isNull);
      expect(await AuthService().getStoredUser(), isNull);
      expect(await AuthService().getStoredTokens(), isNull);
    } finally {
      if (!releaseEnable.isCompleted) releaseEnable.complete();
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('logout detaches credentials before persistence completes', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/auth/login') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'access_token': 'access-a',
            'refresh_token': 'refresh-a',
            'token_type': 'Bearer',
            'expires_in': 3600,
            'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'user': _userPayload(id: 'user-a'),
          }));
        await request.response.close();
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await _waitForInitialization(provider);

      expect(
        await provider.login(
          email: 'user@example.test',
          password: 'password',
        ),
        isTrue,
      );
      expect(provider.tokens, isNotNull);

      final logout = provider.logout();
      expect(provider.tokens, isNull);
      expect(await provider.getValidAccessToken(), isNull);

      await logout;
      expect(await AuthService().getStoredTokens(), isNull);
      expect(await AuthService().getStoredUser(), isNull);
    } finally {
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('does not restore credentials when logout happens during renewal',
      () async {
    final refreshStarted = Completer<void>();
    final releaseRefresh = Completer<void>();
    final refreshResponseSent = Completer<void>();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'POST' &&
          request.uri.path == '/api/v1/auth/login') {
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'access_token': 'expired-access',
            'refresh_token': 'refresh-old',
            'token_type': 'Bearer',
            'expires_in': 0,
            'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
            'user': _userPayload(id: 'user-a'),
          }));
        await request.response.close();
      } else if (request.method == 'POST' &&
          request.uri.path == '/api/v1/auth/refresh') {
        if (!refreshStarted.isCompleted) refreshStarted.complete();
        await releaseRefresh.future;
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'access_token': 'renewed-access',
            'refresh_token': 'renewed-refresh',
            'token_type': 'Bearer',
            'expires_in': 3600,
            'created_at': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          }));
        await request.response.close();
        if (!refreshResponseSent.isCompleted) refreshResponseSent.complete();
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await _waitForInitialization(provider);

      expect(
        await provider.login(
          email: 'user@example.test',
          password: 'password',
        ),
        isTrue,
      );
      expect(provider.tokens?.accessToken, 'expired-access');

      final accessToken = provider.getValidAccessToken();
      await refreshStarted.future.timeout(const Duration(seconds: 5));

      await provider.logout();
      expect(provider.tokens, isNull);

      releaseRefresh.complete();
      await refreshResponseSent.future.timeout(const Duration(seconds: 5));

      expect(await accessToken, isNull);
      expect(provider.tokens, isNull);
      expect(await AuthService().getStoredTokens(), isNull);
      expect(await AuthService().getStoredUser(), isNull);
    } finally {
      if (!releaseRefresh.isCompleted) releaseRefresh.complete();
      await subscription.cancel();
      await server.close(force: true);
    }
  });

  test('does not restore or persist a profile fetched before logout', () async {
    final requestStarted = Completer<void>();
    final releaseResponse = Completer<void>();
    final responseSent = Completer<void>();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen((request) async {
      if (request.method == 'GET' && request.uri.path == '/api/v1/users/me') {
        if (!requestStarted.isCompleted) requestStarted.complete();
        await releaseResponse.future;
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode(_userPayload(id: 'user-a')));
        await request.response.close();
        if (!responseSent.isCompleted) responseSent.complete();
      } else {
        request.response.statusCode = 404;
        await request.response.close();
      }
    });

    final tokens = AuthTokens(
      accessToken: 'access-a',
      refreshToken: 'refresh-a',
      tokenType: 'Bearer',
      expiresIn: 3600,
      createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );
    final storedUser = User.fromJson(_userPayload(id: 'user-a'));
    FlutterSecureStorage.setMockInitialValues({
      'auth_tokens': jsonEncode(tokens.toJson()),
      'user_data': jsonEncode(storedUser.toJson()),
    });

    try {
      ApiConfig.setBaseUrl('http://${server.address.host}:${server.port}');
      final provider = AuthProvider();
      await requestStarted.future.timeout(const Duration(seconds: 5));
      expect(provider.user?.id, 'user-a');

      await provider.logout();
      expect(provider.user, isNull);

      releaseResponse.complete();
      await responseSent.future.timeout(const Duration(seconds: 5));
      await pumpEventQueue();

      expect(provider.user, isNull);
      expect(await AuthService().getStoredUser(), isNull);
    } finally {
      if (!releaseResponse.isCompleted) releaseResponse.complete();
      await subscription.cancel();
      await server.close(force: true);
    }
  });
}

Future<void> _waitForInitialization(AuthProvider provider) async {
  if (!provider.isInitializing) return;

  final initialized = Completer<void>();
  void listener() {
    if (!provider.isInitializing && !initialized.isCompleted) {
      initialized.complete();
    }
  }

  provider.addListener(listener);
  try {
    await initialized.future.timeout(const Duration(seconds: 5));
  } finally {
    provider.removeListener(listener);
  }
}

Map<String, dynamic> _userPayload({
  required String id,
  String? email,
  bool aiEnabled = false,
}) {
  return {
    'id': id,
    'email': email ?? '$id@example.test',
    'first_name': 'Test',
    'last_name': 'User',
    'ui_layout': 'dashboard',
    'ai_enabled': aiEnabled,
  };
}
