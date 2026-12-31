import 'package:flutter/foundation.dart';
import '../models/category.dart' as models;
import '../services/categories_service.dart';
import '../services/log_service.dart';

class CategoriesProvider with ChangeNotifier {
  final CategoriesService _categoriesService = CategoriesService();
  final LogService _log = LogService.instance;

  List<models.Category> _categories = [];
  bool _isLoading = false;
  String? _error;
  bool _hasFetched = false;

  List<models.Category> get categories => List.unmodifiable(_categories);

  /// The current display name ("Parent > Child") of [categoryId], or
  /// [fallback] when the id is null or not loaded.
  String? displayNameFor(String? categoryId, String? fallback) {
    if (categoryId == null) return fallback;
    for (final category in _categories) {
      if (category.id == categoryId) return category.displayName;
    }
    return fallback;
  }

  bool get isLoading => _isLoading;
  String? get error => _error;
  bool get hasFetched => _hasFetched;

  Future<void> fetchCategories({required String accessToken}) async {
    if (_isLoading || _hasFetched) return;

    _isLoading = true;
    _error = null;
    notifyListeners();

    try {
      final result = await _categoriesService.getAllCategories(
        accessToken: accessToken,
      );

      if (result['success'] == true) {
        _categories = result['categories'] as List<models.Category>;
        _hasFetched = true;
        _log.info('CategoriesProvider', 'Fetched ${_categories.length} categories');
      } else {
        _error = result['error'] as String?;
        _log.error('CategoriesProvider', 'Failed to fetch categories: $_error');
      }
    } catch (e) {
      _error = 'Failed to load categories';
      _log.error('CategoriesProvider', 'Exception fetching categories: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void clear() {
    _categories = [];
    _hasFetched = false;
    _error = null;
    notifyListeners();
  }
}
