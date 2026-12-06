import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/account.dart';
import '../models/pay_schedule.dart';
import 'api_config.dart';
import 'log_service.dart';
import 'preferences_service.dart';

/// Why [WidgetBridgeService.testApiKey] rejected a key.
enum WidgetKeyTestFailure { rejected, serverError, unreachable }

/// Result of [WidgetBridgeService.testApiKey]: [failure] is null on success;
/// [statusCode] is set for [WidgetKeyTestFailure.serverError].
class WidgetKeyTestResult {
  const WidgetKeyTestResult(this.failure, [this.statusCode]);
  final WidgetKeyTestFailure? failure;
  final int? statusCode;
  bool get ok => failure == null;
}

/// Shares account balances and connection details with the iOS home screen
/// widget through the App Group.
///
/// The widget fetches on its own with an API key: either the key the app is
/// logged in with, or a separate (ideally read-only) key saved for the widget.
/// The app's login tokens are never shared, because refreshing them from the
/// widget would log the app out.
///
/// Key changes and channel calls run one at a time, in call order. [clear]
/// bumps [epoch], and any work started before it is dropped, so no
/// pre-logout write can land after the widget data is cleared. Callers that
/// await something slow (a server fetch, a key test) before writing read
/// [epoch] first and pass it in, so a logout in between still cancels them.
class WidgetBridgeService {
  WidgetBridgeService._();
  static final WidgetBridgeService instance = WidgetBridgeService._();

  static const MethodChannel _channel = MethodChannel('am.sure.mobile/widget');
  static const String _widgetApiKeyKey = 'widget_api_key';

  /// Who saved the widget key (see [_currentOwner]). A key is only used while
  /// that same account is signed in.
  static const String _widgetApiKeyOwnerKey = 'widget_api_key_owner';

  /// Set when logout couldn't delete the widget key, so the next account never
  /// uses it. Cleared once the key is deleted or replaced.
  static const String _keyRevokedPref = 'widget_api_key_revoked';

  /// Set on logout until a server fetch is shared again: the offline account
  /// cache isn't tied to an account, so it may hold the previous user's data.
  static const String _cacheBlockedPref = 'widget_cache_blocked';

  /// Set when logout couldn't invalidate the widget files; retried before any
  /// later write so an old in-flight widget fetch can't restore old balances.
  static const String _clearPendingPref = 'widget_clear_pending';
  final FlutterSecureStorage _storage = const FlutterSecureStorage();

  int _epoch = 0;
  bool _keyRevoked = false;
  // In-memory copies of the two flags below, in case the preference write fails.
  bool _cacheBlocked = false;
  bool _clearPending = false;

  /// The signed-in user's id, kept current by AuthProvider. Null when signed
  /// out or logged in with an API key.
  String? userId;
  Future<void> _queue = Future.value();

  /// Changes on every logout. Read it before slow work and pass it to the
  /// write that follows.
  int get epoch => _epoch;

  /// Advances [epoch] as a logout would, without the platform work.
  @visibleForTesting
  void debugAdvanceEpoch() => _epoch++;

  /// The widget extension needs iOS 17 (WidgetKit app intents), while the app
  /// itself still runs on iOS 15.
  bool get isSupported =>
      !kIsWeb && Platform.isIOS && iosMajorVersion(Platform.operatingSystemVersion) >= 17;

  /// Reads the major iOS version from [Platform.operatingSystemVersion], e.g.
  /// "Version 17.4.1 (Build 21E236)" or "17.4.1". Returns 0 if it can't tell.
  @visibleForTesting
  static int iosMajorVersion(String osVersion) {
    final match = RegExp(r'(\d+)(?:\.\d+)*').firstMatch(osVersion);
    return match == null ? 0 : int.parse(match.group(1)!);
  }

  Future<bool> isAvailable() async {
    if (!isSupported) return false;
    try {
      return await _channel.invokeMethod<bool>('isAvailable') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// The widget's own API key, unless logout couldn't delete it or it was
  /// saved while another account was signed in.
  Future<String?> getWidgetApiKey() async {
    if (await _isKeyRevoked()) return null;
    final key = await _storage.read(key: _widgetApiKeyKey);
    if (key == null || key.isEmpty) return null;
    final owner = _currentOwner();
    if (owner == null || await _storage.read(key: _widgetApiKeyOwnerKey) != owner) {
      return null;
    }
    return key;
  }

  /// Whether a widget key can be saved now: it is tied to the signed-in
  /// account, so that account must be known.
  bool get canSaveWidgetKey => _currentOwner() != null;

  /// Identifies the signed-in account: the user id, or for API-key logins a
  /// hash of the login key (the key itself is never stored twice).
  String? _currentOwner() {
    if (ApiConfig.isApiKeyAuth) {
      final loginKey = ApiConfig.apiKey;
      if (loginKey == null || loginKey.isEmpty) return null;
      return 'apikey:${const Uuid().v5(Namespace.url.value, 'sure-widget:$loginKey')}';
    }
    final id = userId;
    return id == null || id.isEmpty ? null : 'user:$id';
  }

  /// Saves (or removes, when empty) the widget's own API key and pushes the
  /// updated connection details to the widget.
  ///
  /// Returns false if the key couldn't be stored or the widget couldn't be
  /// updated. Nothing is written if a logout happened after [sinceEpoch]
  /// (defaults to now).
  Future<bool> setWidgetApiKey(String? apiKey, {int? sinceEpoch}) {
    final epoch = sinceEpoch ?? _epoch;
    final trimmed = apiKey?.trim() ?? '';
    return _enqueue(() async {
      if (epoch != _epoch) return false;
      if (trimmed.isEmpty) {
        await _storage.delete(key: _widgetApiKeyKey);
        await _storage.delete(key: _widgetApiKeyOwnerKey);
      } else {
        final owner = _currentOwner();
        if (owner == null) return false;
        await _storage.write(key: _widgetApiKeyKey, value: trimmed);
        await _storage.write(key: _widgetApiKeyOwnerKey, value: owner);
      }
      await _setKeyRevoked(false);
      return _update(epoch, () async => {'config': await _config()});
    });
  }

  /// Re-shares the server URL, key and privacy setting, e.g. after login or a
  /// server change. Returns whether the widget files were written (true when
  /// there is no widget on this device).
  Future<bool> pushConfig({int? sinceEpoch}) async {
    if (!isSupported) return true;
    final epoch = sinceEpoch ?? _epoch;
    return _enqueue(() => _update(epoch, () async => {'config': await _config()}));
  }

  /// Shares a privacy-mode change, retrying a few times if the widget can't
  /// be updated, so the widget doesn't keep showing balances the app hides.
  /// Retries stop after a logout, which clears the widget anyway.
  Future<void> pushPrivacy() async {
    const delays = [Duration(seconds: 2), Duration(seconds: 10), Duration(seconds: 30)];
    final epoch = _epoch;
    if (await pushConfig(sinceEpoch: epoch)) return;
    for (final delay in delays) {
      await Future<void>.delayed(delay);
      if (epoch != _epoch) return;
      if (await pushConfig(sinceEpoch: epoch)) return;
    }
    LogService.instance.warning('WidgetBridge', 'privacy setting not shared with the widget');
  }

  /// Payday schedules per Sure account id (see [PaySchedule]), from the App
  /// Group: empty if there are none, null if they can't be read.
  Future<Map<String, PaySchedule>?> getPaydays() async {
    if (!isSupported) return {};
    try {
      final json = await _channel.invokeMethod<String>('getPaydays') ?? '{}';
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      return {
        for (final entry in decoded.entries)
          if (PaySchedule.fromJson(entry.value) case final schedule?)
            entry.key as String: schedule,
      };
    } catch (e) {
      LogService.instance.warning('WidgetBridge', 'paydays read failed: ${e.runtimeType}');
      return null;
    }
  }

  /// Saves the payday schedules for the widget. Returns whether they were written.
  Future<bool> setPaydays(Map<String, PaySchedule> schedules) {
    if (!isSupported) return Future.value(false);
    return _enqueue(() async {
      try {
        final json = jsonEncode({for (final e in schedules.entries) e.key: e.value.toJson()});
        return await _channel.invokeMethod<bool>('setPaydays', json) ?? false;
      } catch (e) {
        LogService.instance.warning('WidgetBridge', 'paydays write failed: ${e.runtimeType}');
        return false;
      }
    });
  }

  /// Whether the widget can connect to [baseUrl]. The widget extension
  /// enforces App Transport Security, which allows plain HTTP only to IP
  /// addresses, `.local` names and unqualified hostnames.
  static bool widgetAllowsServer(String baseUrl) {
    if (!isValidServerUrl(baseUrl)) return false;
    final uri = Uri.parse(baseUrl);
    if (uri.scheme == 'https') return true;
    final host = uri.host;
    return InternetAddress.tryParse(host) != null ||
        host.endsWith('.local') ||
        !host.contains('.');
  }

  /// Whether [baseUrl] is an http(s) URL with a host.
  static bool isValidServerUrl(String baseUrl) {
    final uri = Uri.tryParse(baseUrl);
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty;
  }

  /// The key the widget will use, if any.
  Future<String?> effectiveApiKey() async {
    final widgetKey = await getWidgetApiKey();
    if (widgetKey != null && widgetKey.isNotEmpty) return widgetKey;
    return ApiConfig.apiKey;
  }

  /// Checks that [apiKey] can read accounts from the configured server.
  Future<WidgetKeyTestResult> testApiKey(String apiKey) async {
    try {
      final response = await http
          .get(
            Uri.parse('${ApiConfig.baseUrl}/api/v1/accounts?per_page=1'),
            headers: {
              ...ApiConfig.customProxyHeaderMap,
              'X-Api-Key': apiKey.trim(),
              'Accept': 'application/json',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode == 200) return const WidgetKeyTestResult(null);
      if (response.statusCode == 401 || response.statusCode == 403) {
        return const WidgetKeyTestResult(WidgetKeyTestFailure.rejected);
      }
      return WidgetKeyTestResult(WidgetKeyTestFailure.serverError, response.statusCode);
    } catch (_) {
      return const WidgetKeyTestResult(WidgetKeyTestFailure.unreachable);
    }
  }

  /// Gives the widget the latest balances so it has something to show even
  /// before (or without) fetching on its own.
  ///
  /// [fromServer] is false for accounts loaded from the app's offline cache;
  /// those only fill an empty widget and never replace newer data.
  /// [netWorth] is the server-formatted net worth from the balance sheet.
  /// Pass the [epoch] read before fetching as [sinceEpoch], so accounts fetched
  /// before a logout are dropped.
  ///
  /// [netWorthAt] is when [netWorth] was loaded from the server; the widget
  /// only takes a cached net worth that is newer than the one it has.
  Future<void> syncAccounts(
    List<Account> accounts, {
    required bool fromServer,
    String? netWorth,
    DateTime? netWorthAt,
    int? sinceEpoch,
  }) async {
    if (!isSupported) return;
    final epoch = sinceEpoch ?? _epoch;
    // The offline cache may not keep update times; then the widget is told
    // the time is unknown instead of treating old balances as current.
    final cachedAt = fromServer ? null : _latestUpdate(accounts);
    final updatedAt = cachedAt ?? DateTime.now();
    await _enqueue(() async {
      // Checked in the queue, so a logout or connection change queued before
      // this has already set the block.
      if (!fromServer && await _isCacheBlocked()) return;
      final written = await _update(epoch, () async => {
        'config': await _config(),
        'replaceExisting': fromServer,
        'snapshot': {
          'updatedAt': _iso8601Seconds(updatedAt),
          if (!fromServer) 'cached': true,
          if (!fromServer && cachedAt == null) 'timeUnknown': true,
          if (netWorth != null) 'netWorth': netWorth,
          if (netWorth != null && netWorthAt != null)
            'netWorthUpdatedAt': _iso8601Seconds(netWorthAt),
          'accounts': [
            for (final a in accounts)
              if (a.status == null || a.status == 'active')
                {
                  'id': a.id,
                  'name': a.name,
                  'balance': a.balance,
                  if (a.balanceCents != null) 'balanceCents': a.balanceCents,
                  'currency': a.currency,
                  if (a.classification != null) 'classification': a.classification,
                  'accountType': a.accountType,
                  if (a.institutionName != null) 'institutionName': a.institutionName,
                },
          ],
        },
      });
      // A server load lifts the cache block, but only for the connection it
      // was loaded for: inside the queue and after an epoch check, so a
      // logout or connection change during the write keeps the block (their
      // own queued block write runs after this).
      if (fromServer && written && epoch == _epoch) {
        _cacheBlocked = false;
        await _setPref(_cacheBlockedPref, false);
      }
    });
  }

  /// Logout cleanup: removes the widget's saved key, so it can't be reused by
  /// the next account, and the balances and connection details the widget can
  /// see.
  ///
  /// If the key can't be deleted it is marked revoked instead, and
  /// [getWidgetApiKey] ignores it until a new key is saved. The native side
  /// invalidates the widget files before deleting them and reports failure,
  /// in which case it is tried once more.
  Future<void> clear() {
    if (!isSupported) return Future.value();
    _epoch++;
    // Set right away (like connectionChanged), not only once the queue gets
    // here, so the offline cache is refused from this moment on.
    _cacheBlocked = true;
    return _enqueue(() async {
      await _setPref(_cacheBlockedPref, true);
      try {
        await _storage.delete(key: _widgetApiKeyKey);
        await _storage.delete(key: _widgetApiKeyOwnerKey);
        if (_keyRevoked) await _setKeyRevoked(false);
      } catch (e) {
        LogService.instance.warning('WidgetBridge', 'key delete failed: ${e.runtimeType}');
        _keyRevoked = true;
        try {
          await _setKeyRevoked(true);
        } catch (e) {
          LogService.instance.warning('WidgetBridge', 'key revoke failed: ${e.runtimeType}');
        }
      }
      if (await _invalidateWidget()) return;
      LogService.instance.warning('WidgetBridge', 'widget data could not be invalidated');
      // Retried before every later write (see _update).
      _clearPending = true;
      await _setPref(_clearPendingPref, true);
    });
  }

  /// Call when the server connection changes (e.g. proxy headers). Like a
  /// logout for in-flight work: fetches started before it are dropped, and
  /// the offline cache, which may hold the old connection's accounts, isn't
  /// shared until a server load for the new connection has been.
  void connectionChanged() {
    if (!isSupported) return;
    _epoch++;
    _cacheBlocked = true;
    unawaited(_enqueue(() => _setPref(_cacheBlockedPref, true)));
  }

  /// Asks the native side to invalidate and delete the widget files, twice at
  /// most. Returns whether the invalidation was recorded.
  Future<bool> _invalidateWidget() async {
    for (var attempt = 1; attempt <= 2; attempt++) {
      try {
        if (await _channel.invokeMethod<bool>('clear') == true) {
          _clearPending = false;
          await _setPref(_clearPendingPref, false);
          return true;
        }
      } catch (e) {
        LogService.instance.warning('WidgetBridge', 'clear failed: ${e.runtimeType}');
      }
    }
    return false;
  }

  /// Fails closed: if the preference can't be read, the key counts as revoked.
  Future<bool> _isKeyRevoked() async {
    if (_keyRevoked) return true;
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_keyRevokedPref) ?? false;
    } catch (_) {
      return true;
    }
  }

  Future<bool> _isCacheBlocked() async => _cacheBlocked || await _readPref(_cacheBlockedPref);

  /// Whether the widget is waiting for accounts loaded from the server (it
  /// won't take the offline cache after a logout), so the app should fetch
  /// them instead of only reading its cache.
  Future<bool> wantsServerAccounts() async => isSupported && await _isCacheBlocked();

  /// Reads a flag, treating a read failure as set (fail closed).
  Future<bool> _readPref(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(key) ?? false;
    } catch (_) {
      return true;
    }
  }

  Future<void> _setPref(String key, bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (value) {
        await prefs.setBool(key, true);
      } else {
        await prefs.remove(key);
      }
    } catch (e) {
      LogService.instance.warning('WidgetBridge', 'pref write failed: ${e.runtimeType}');
    }
  }

  Future<void> _setKeyRevoked(bool revoked) async {
    _keyRevoked = revoked;
    final prefs = await SharedPreferences.getInstance();
    if (revoked) {
      await prefs.setBool(_keyRevokedPref, true);
    } else {
      await prefs.remove(_keyRevokedPref);
    }
  }

  Future<Map<String, dynamic>> _config() async {
    final apiKey = await effectiveApiKey();
    return {
      'baseUrl': ApiConfig.baseUrl,
      'headers': ApiConfig.customProxyHeaderMap,
      if (apiKey != null) 'apiKey': apiKey,
      'hideBalances': await _moneyHidden(),
    };
  }

  /// The app's privacy mode; masked if it can't be read, like the app itself.
  Future<bool> _moneyHidden() async {
    try {
      return await PreferencesService.instance.getMoneyHidden();
    } catch (_) {
      return true;
    }
  }

  /// Runs [operation] after everything queued before it. Errors reach the
  /// caller but don't stop later operations.
  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final next = _queue.then((_) => operation());
    _queue = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Sends an update unless [clear] ran since [epoch] was read. Must run inside
  /// the queue. The epoch is re-checked after building the payload, because
  /// that reads secure storage. Returns whether the widget files were written.
  Future<bool> _update(
    int epoch,
    Future<Map<String, dynamic>> Function() buildPayload,
  ) async {
    if (!isSupported || epoch != _epoch) return false;
    // A logout whose invalidation failed must finish before anything new is
    // written, or an old widget fetch could still save the old account's data.
    if ((_clearPending || await _readPref(_clearPendingPref)) && !await _invalidateWidget()) {
      return false;
    }
    try {
      final payload = await buildPayload();
      if (epoch != _epoch) return false;
      // Round-trip through JSON so only plain JSON types cross the channel.
      final plain = jsonDecode(jsonEncode(payload));
      final written = await _channel.invokeMethod<bool>('update', plain) ?? false;
      if (!written) LogService.instance.warning('WidgetBridge', 'update not written');
      return written;
    } catch (e) {
      LogService.instance.warning('WidgetBridge', 'update failed: ${e.runtimeType}');
      return false;
    }
  }

  static DateTime? _latestUpdate(List<Account> accounts) {
    DateTime? latest;
    for (final account in accounts) {
      final updated = account.updatedAt;
      if (updated != null && (latest == null || updated.isAfter(latest))) {
        latest = updated;
      }
    }
    return latest;
  }

  /// The widget's decoder expects ISO 8601 without fractional seconds.
  static String _iso8601Seconds(DateTime time) {
    final utc = time.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}'
        'T${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}Z';
  }
}
