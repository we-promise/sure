import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/category.dart';
import 'api_config.dart';

class CategoriesService {
  /// The API caps `per_page` at 100 (`safe_per_page_param`).
  static const int maxPerPage = 100;

  /// Upper bound on the pages [getAllCategories] follows, so a bad
  /// `total_pages` cannot loop forever.
  static const int maxPages = 100;

  /// Fetches every page of categories matching the filters.
  ///
  /// Returns the same shape as [getCategories], with every page's categories
  /// in `categories` and the last page's `pagination`. If any page fails, that
  /// page's failure is returned and no categories are, so a caller never
  /// keeps a partial list.
  Future<Map<String, dynamic>> getAllCategories({
    required String accessToken,
    int perPage = maxPerPage,
    bool? rootsOnly,
    String? parentId,
  }) async {
    final categories = <Category>[];
    Map<String, dynamic>? pagination;
    var page = 1;
    var totalPages = 1;

    while (page <= totalPages && page <= maxPages) {
      final result = await getCategories(
        accessToken: accessToken,
        page: page,
        perPage: perPage,
        rootsOnly: rootsOnly,
        parentId: parentId,
      );
      if (result['success'] != true) return result;

      categories.addAll((result['categories'] as List).cast<Category>());
      final raw = result['pagination'];
      pagination = raw is Map ? Map<String, dynamic>.from(raw) : null;
      totalPages = (pagination?['total_pages'] as num?)?.toInt() ?? 1;
      if (totalPages > maxPages) {
        return {
          'success': false,
          'error': 'Too many category pages to load ($totalPages)',
        };
      }
      page++;
    }

    return {
      'success': true,
      'categories': categories,
      'pagination': pagination,
    };
  }

  Future<Map<String, dynamic>> getCategories({
    required String accessToken,
    int? page,
    int? perPage,
    bool? rootsOnly,
    String? parentId,
  }) async {
    final Map<String, String> queryParams = {};

    if (page != null) {
      queryParams['page'] = page.toString();
    }
    if (perPage != null) {
      queryParams['per_page'] = perPage.toString();
    }
    if (rootsOnly == true) {
      queryParams['roots_only'] = 'true';
    }
    if (parentId != null) {
      queryParams['parent_id'] = parentId;
    }

    final baseUri = Uri.parse('${ApiConfig.baseUrl}/api/v1/categories');
    final url = queryParams.isNotEmpty
        ? baseUri.replace(queryParameters: queryParams)
        : baseUri;

    try {
      final response = await http.get(
        url,
        headers: {
          ...ApiConfig.getAuthHeaders(accessToken),
          'Content-Type': 'application/json',
        },
      ).timeout(const Duration(seconds: 30));

      if (response.statusCode == 200) {
        final responseData = jsonDecode(response.body);

        List<dynamic> categoriesJson;
        if (responseData is List) {
          categoriesJson = responseData;
        } else if (responseData is Map &&
            responseData.containsKey('categories')) {
          categoriesJson = responseData['categories'];
        } else {
          categoriesJson = [];
        }

        final categories =
            categoriesJson.map((json) => Category.fromJson(json)).toList();

        final rawPagination =
            responseData is Map ? responseData['pagination'] : null;
        final pagination = rawPagination is Map
            ? Map<String, dynamic>.from(rawPagination)
            : null;

        return {
          'success': true,
          'categories': categories,
          'pagination': pagination,
        };
      } else if (response.statusCode == 401) {
        return {
          'success': false,
          'error': 'unauthorized',
        };
      } else {
        return {
          'success': false,
          'error': 'Failed to fetch categories',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'error': 'Network error: ${e.toString()}',
      };
    }
  }
}
