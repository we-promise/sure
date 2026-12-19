import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sure_mobile/models/custom_proxy_header.dart';
import 'package:sure_mobile/services/api_config.dart';

void main() {
  const androidCategory = kIsWeb ? 'other' : 'flutter_android';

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
      'X-Sure-Client': androidCategory,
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
      'X-Sure-Client': androidCategory,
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
      'X-Sure-Client': androidCategory,
      'Accept': 'text/html',
    });
  });

  test('client category follows platform for both authentication modes', () {
    for (final entry in {
      TargetPlatform.android: androidCategory,
      TargetPlatform.iOS: kIsWeb ? 'other' : 'flutter_ios',
      TargetPlatform.linux: 'other',
    }.entries) {
      debugDefaultTargetPlatformOverride = entry.key;
      ApiConfig.clearApiKeyAuth();
      expect(ApiConfig.getAuthHeaders('token')['X-Sure-Client'], entry.value);
      ApiConfig.setApiKeyAuth('api-key');
      expect(ApiConfig.getAuthHeaders('')['X-Sure-Client'], entry.value);
      expect(ApiConfig.jsonHeaders()['X-Sure-Client'], entry.value);
      expect(ApiConfig.htmlHeaders()['X-Sure-Client'], entry.value);
    }
  });
}
