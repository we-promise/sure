import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sure_mobile/providers/categories_provider.dart';

/// Serves `GET /api/v1/categories` the way the API pages it: `per_page` outside
/// 1..100 becomes 25, and categories are named `Category 001`, `Category 002`,
/// ... in order.
MockClient categoriesClient({
  required int total,
  List<http.Request>? log,
  int? failOnPage,
  int? reportedTotalPages,
}) {
  return MockClient((request) async {
    log?.add(request);
    final page = int.parse(request.url.queryParameters['page'] ?? '1');
    var perPage =
        int.tryParse(request.url.queryParameters['per_page'] ?? '') ?? 25;
    if (perPage < 1 || perPage > 100) perPage = 25;
    if (page == failOnPage) {
      return http.Response(jsonEncode({'error': 'Server error'}), 500);
    }
    final first = (page - 1) * perPage;
    final last = (first + perPage).clamp(0, total);
    final categories = [
      for (var i = first; i < last; i++)
        {
          'id': 'cat_$i',
          'name': 'Category ${(i + 1).toString().padLeft(3, '0')}',
          'subcategories_count': 0,
        },
    ];
    final totalPages = reportedTotalPages ?? (total / perPage).ceil();
    return http.Response(
      jsonEncode({
        'categories': categories,
        'pagination': {
          'page': page,
          'per_page': perPage,
          'total_count': total,
          'total_pages': totalPages,
        },
      }),
      200,
    );
  });
}

Future<CategoriesProvider> fetchCategories(MockClient client) {
  final provider = CategoriesProvider();
  return http.runWithClient(() async {
    await provider.fetchCategories(accessToken: 'token');
    return provider;
  }, () => client);
}

void main() {
  test('loads every category when the family has more than 100', () async {
    final requests = <http.Request>[];
    final provider = await fetchCategories(
      categoriesClient(total: 101, log: requests),
    );

    expect(provider.error, isNull);
    expect(provider.hasFetched, isTrue);
    final categories = provider.categories;
    expect(categories, hasLength(101));
    expect(categories.last.name, 'Category 101');
    expect(categories.map((c) => c.id).toSet(), hasLength(101));
    expect(
      requests.map((r) => r.url.queryParameters['page']),
      ['1', '2'],
    );
    expect(requests.first.url.queryParameters['per_page'], '100');
  });

  test('makes one request when every category fits on one page', () async {
    final requests = <http.Request>[];
    final provider = await fetchCategories(
      categoriesClient(total: 3, log: requests),
    );

    expect(provider.categories, hasLength(3));
    expect(requests, hasLength(1));
    expect(requests.single.url.queryParameters['per_page'], '100');
  });

  test('keeps no categories when a later page fails', () async {
    final provider = await fetchCategories(
      categoriesClient(total: 150, failOnPage: 2),
    );

    expect(provider.categories, isEmpty);
    expect(provider.hasFetched, isFalse);
    expect(provider.error, 'Failed to fetch categories');
  });

  test('does not follow an absurd total_pages', () async {
    final requests = <http.Request>[];
    final provider = await fetchCategories(
      categoriesClient(
        total: 100,
        reportedTotalPages: 10001,
        log: requests,
      ),
    );

    expect(provider.categories, isEmpty);
    expect(provider.hasFetched, isFalse);
    expect(provider.error, contains('Too many category pages'));
    expect(requests, hasLength(1));
  });
}
