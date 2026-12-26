import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sure_mobile/models/custom_proxy_header.dart';
import 'package:sure_mobile/services/api_config.dart';
import 'package:sure_mobile/services/auth_service.dart';

void main() {
  const defaultClient = kIsWeb ? 'flutter_web' : 'flutter_android';

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    SharedPreferences.setMockInitialValues({});
    ApiConfig.clearApiKeyAuth();
    ApiConfig.setBaseUrl(ApiConfig.defaultBaseUrl);
    ApiConfig.setCustomProxyHeaders([]);
  });

  test('adds custom proxy headers to token auth headers', () {
    ApiConfig.setCustomProxyHeaders([
      CustomProxyHeader(name: 'X-Auth-Id', value: 'id'),
      CustomProxyHeader(name: 'X-Auth-Secret', value: 'secret'),
    ]);

    expect(ApiConfig.getAuthHeaders('token'), {
      'X-Auth-Id': 'id',
      'X-Auth-Secret': 'secret',
      'Authorization': 'Bearer token',
      'X-Sure-Client': defaultClient,
      'Accept': 'application/json',
    });
  });

  test('adds custom proxy headers to unauthenticated json headers', () {
    ApiConfig.setCustomProxyHeaders([
      CustomProxyHeader(name: 'X-Mobile-Bypass', value: 'pass'),
    ]);

    expect(ApiConfig.jsonHeaders(), {
      'X-Mobile-Bypass': 'pass',
      'Content-Type': 'application/json',
      'X-Sure-Client': defaultClient,
      'Accept': 'application/json',
    });
  });

  test('drops headers with reserved names', () {
    ApiConfig.setCustomProxyHeaders([
      CustomProxyHeader(name: 'Accept', value: 'text/plain'),
      CustomProxyHeader(name: 'Authorization', value: 'should-be-dropped'),
      CustomProxyHeader(name: 'X-Api-Key', value: 'should-be-dropped-too'),
      CustomProxyHeader(name: 'Content-Type', value: 'application/xml'),
      CustomProxyHeader(name: 'x-SuRe-ClIeNt', value: 'sure_cli'),
      CustomProxyHeader(name: 'X-Auth-Id', value: 'id'),
    ]);

    final result = ApiConfig.customProxyHeaders;
    expect(result.length, 1);
    expect(result.first.name, 'X-Auth-Id');
  });

  test('deduplicates headers by normalized name keeping the last value', () {
    ApiConfig.setCustomProxyHeaders([
      CustomProxyHeader(name: 'X-Auth-Id', value: 'first'),
      CustomProxyHeader(name: 'x-auth-id', value: 'second'),
      CustomProxyHeader(name: 'X-Auth-Id', value: 'third'),
    ]);

    final result = ApiConfig.customProxyHeaders;
    expect(result.length, 1);
    expect(result.first.name, 'X-Auth-Id');
    expect(result.first.value, 'third');
  });

  test('app managed headers win over custom headers', () {
    ApiConfig.setCustomProxyHeaders([
      CustomProxyHeader(name: 'Accept', value: 'text/plain'),
      CustomProxyHeader(name: 'X-Auth-Id', value: 'id'),
    ]);

    expect(ApiConfig.htmlHeaders(), {
      'X-Auth-Id': 'id',
      'X-Sure-Client': defaultClient,
      'Accept': 'text/html',
    });
  });

  test('API key verification identifies the client before sign-in', () async {
    ApiConfig.setApiKeyAuth('current-key');
    ApiConfig.setCustomProxyHeaders([
      CustomProxyHeader(name: 'X-Auth-Id', value: 'id'),
    ]);
    late http.Request sent;
    await http.runWithClient(
      () => AuthService().loginWithApiKey(apiKey: 'candidate-key'),
      () => MockClient((request) async {
        sent = request;
        return http.Response('{}', 401);
      }),
    );

    expect(sent.headers['X-Sure-Client'], defaultClient);
    expect(sent.headers['X-Auth-Id'], 'id');
    expect(sent.headers['X-Api-Key'], 'candidate-key');
    expect(sent.headers.containsKey('Authorization'), isFalse);
    expect(ApiConfig.getAuthHeaders('')['X-Api-Key'], 'current-key');
  });

  for (final entry in const {
    TargetPlatform.android: 'flutter_android',
    TargetPlatform.iOS: 'flutter_ios',
    TargetPlatform.linux: 'flutter_desktop',
    TargetPlatform.macOS: 'flutter_desktop',
    TargetPlatform.windows: 'flutter_desktop',
    TargetPlatform.fuchsia: 'other',
  }.entries) {
    test('all headers identify the client on ${entry.key.name}', () {
      debugDefaultTargetPlatformOverride = entry.key;
      final expected = kIsWeb ? 'flutter_web' : entry.value;
      expect(ApiConfig.getAuthHeaders('token')['X-Sure-Client'], expected);
      ApiConfig.setApiKeyAuth('api-key');
      expect(ApiConfig.getAuthHeaders('')['X-Sure-Client'], expected);
      expect(ApiConfig.jsonHeaders()['X-Sure-Client'], expected);
      expect(ApiConfig.htmlHeaders()['X-Sure-Client'], expected);
    });
  }
}
