import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/auth_tokens.dart';
import 'package:sure_mobile/models/user.dart';
import 'package:sure_mobile/providers/auth_provider.dart';
import 'package:sure_mobile/services/api_config.dart';
import 'package:sure_mobile/services/auth_service.dart';

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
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

Map<String, dynamic> _userPayload({required String id, String? email}) {
  return {
    'id': id,
    'email': email ?? '$id@example.test',
    'first_name': 'Test',
    'last_name': 'User',
    'ui_layout': 'dashboard',
    'ai_enabled': false,
  };
}
