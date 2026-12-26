import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/user.dart';
import '../models/auth_tokens.dart';
import '../models/sso_provider.dart';
import '../models/amount_format.dart';
import '../services/auth_service.dart';
import '../services/device_service.dart';
import '../services/user_service.dart';
import '../services/api_config.dart';
import '../services/log_service.dart';
import '../services/telemetry_service.dart';

class AuthProvider with ChangeNotifier {
  final AuthService _authService = AuthService();
  final DeviceService _deviceService = DeviceService();

  User? _user;
  AuthTokens? _tokens;
  String? _apiKey;
  bool _isApiKeyAuth = false;
  bool _isLoading = true;
  bool _isInitializing = true; // Track initial auth check separately
  String? _errorMessage;
  bool _mfaRequired = false;
  bool _showMfaInput = false; // Track if we should show MFA input field

  // Auth responses can arrive after the session they belong to has ended.
  // Increment this whenever tokens or the signed-in user change, and check it
  // before applying a late profile response or writing it to secure storage.
  int _sessionGeneration = 0;
  // Concurrent refreshes can finish out of order. Only the newest request for
  // the current session may update the profile.
  int _profileRequestSequence = 0;
  // Serializes profile writes so a logout's delete cannot interleave with a
  // stale write and leave a removed user behind in secure storage.
  Future<void> _persistenceQueue = Future<void>.value();

  // SSO onboarding state
  bool _ssoOnboardingPending = false;
  String? _ssoLinkingCode;
  String? _ssoEmail;
  String? _ssoFirstName;
  String? _ssoLastName;
  bool _ssoAllowAccountCreation = false;
  bool _ssoHasPendingInvitation = false;

  User? get user => _user;
  AmountFormat get amountFormat => _user?.amountFormat ?? const AmountFormat();
  bool get isIntroLayout => _user?.isIntroLayout ?? false;
  bool get aiEnabled => _user?.aiEnabled ?? false;
  AuthTokens? get tokens => _tokens;
  bool get isLoading => _isLoading;
  bool get isInitializing => _isInitializing; // Expose initialization state
  bool get isApiKeyAuth => _isApiKeyAuth;
  bool get isAuthenticated =>
      (_isApiKeyAuth && _apiKey != null) ||
      (_tokens != null && !_tokens!.isExpired);
  String? get errorMessage => _errorMessage;
  bool get mfaRequired => _mfaRequired;
  bool get showMfaInput => _showMfaInput; // Expose MFA input state

  // SSO onboarding getters
  bool get ssoOnboardingPending => _ssoOnboardingPending;
  String? get ssoLinkingCode => _ssoLinkingCode;
  String? get ssoEmail => _ssoEmail;
  String? get ssoFirstName => _ssoFirstName;
  String? get ssoLastName => _ssoLastName;
  bool get ssoAllowAccountCreation => _ssoAllowAccountCreation;
  bool get ssoHasPendingInvitation => _ssoHasPendingInvitation;

  AuthProvider() {
    _loadStoredAuth();
  }

  void _logAuthException(String operation, Object error) {
    LogService.instance.error(
      'AuthProvider',
      '$operation failed with ${error.runtimeType}',
    );
  }

  /// Starts a new auth generation and waits for writes from the previous
  /// session to settle before the caller persists new credentials.
  Future<void> _beginSessionChange() async {
    _sessionGeneration++;
    await _persistenceQueue;
  }

  Future<T> _queuePersistence<T>(Future<T> Function() write) {
    final result = _persistenceQueue.then((_) => write());
    _persistenceQueue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  bool _isCurrentSession(int generation, String accessToken) {
    return generation == _sessionGeneration &&
        !_isApiKeyAuth &&
        _tokens?.accessToken == accessToken;
  }

  /// Refreshes the signed-in user from the API, including the resolved amount
  /// format, and persists it for the next cold start.
  ///
  /// Failures are ignored on purpose: a stale cached user must never interrupt
  /// an existing session.
  Future<void> refreshCurrentUser() async {
    if (_isApiKeyAuth) return;

    final accessToken = await getValidAccessToken();
    if (accessToken == null || accessToken.isEmpty || _isApiKeyAuth) return;

    final generation = _sessionGeneration;
    final requestId = ++_profileRequestSequence;

    try {
      final payload = await UserService.fetchCurrentUser(accessToken);
      if (requestId != _profileRequestSequence ||
          !_isCurrentSession(generation, accessToken)) {
        return;
      }

      final refreshed = User.fromJson(payload);
      _user = refreshed;
      notifyListeners();

      await _queuePersistence(() async {
        // Logout, a new sign-in, or a newer user update may have happened
        // while this write waited. Never let it replace newer state.
        if (requestId != _profileRequestSequence ||
            !_isCurrentSession(generation, accessToken)) {
          return;
        }
        await _authService.saveUser(refreshed);
      });
    } catch (e) {
      _logAuthException('refreshCurrentUser', e);
    }
  }

  Future<void> _loadStoredAuth() async {
    _isLoading = true;
    _isInitializing = true;
    notifyListeners();

    try {
      final authMode = await _authService.getStoredAuthMode();

      if (authMode == 'api_key') {
        _apiKey = await _authService.getStoredApiKey();
        if (_apiKey != null) {
          _isApiKeyAuth = true;
          ApiConfig.setApiKeyAuth(_apiKey!);
        }
      } else {
        _tokens = await _authService.getStoredTokens();
        _user = await _authService.getStoredUser();

        // If tokens exist but are expired, try to refresh only when online
        if (_tokens != null && _tokens!.isExpired) {
          final results = await Connectivity().checkConnectivity();
          final isOnline = results.any((r) =>
              r == ConnectivityResult.mobile ||
              r == ConnectivityResult.wifi ||
              r == ConnectivityResult.ethernet ||
              r == ConnectivityResult.vpn ||
              r == ConnectivityResult.bluetooth);
          if (isOnline) {
            await _refreshToken();
          } else {
            await logout();
          }
        }

        if (_tokens != null && !_tokens!.isExpired && _user != null) {
          unawaited(refreshCurrentUser());
        }
      }
      _updateTelemetryUser(_user);
      _addTelemetryBreadcrumb(
        'auth',
        'stored_auth_loaded',
        data: {
          'authenticated': isAuthenticated,
          'api_key_mode': _isApiKeyAuth,
        },
      );
    } catch (e, stackTrace) {
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.load_stored',
      );
      _tokens = null;
      _user = null;
      _apiKey = null;
      _isApiKeyAuth = false;
      _clearTelemetryUser();
    }

    _isLoading = false;
    _isInitializing = false;
    notifyListeners();
  }

  Future<bool> login({
    required String email,
    required String password,
    String? otpCode,
  }) async {
    _errorMessage = null;
    _mfaRequired = false;
    _isLoading = true;
    // Don't reset _showMfaInput if we're submitting OTP code
    if (otpCode == null) {
      _showMfaInput = false;
    }
    notifyListeners();
    await _beginSessionChange();

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      final result = await _authService.login(
        email: email,
        password: password,
        deviceInfo: deviceInfo,
        otpCode: otpCode,
      );

      LogService.instance.debug(
        'AuthProvider',
        'Login result received: success=${result['success'] == true}, mfa_required=${result['mfa_required'] == true}',
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        _mfaRequired = false;
        _showMfaInput = false; // Reset on successful login
        _updateTelemetryUser(_user);
        _addTelemetryBreadcrumb('auth', 'login_success');
        _isLoading = false;
        notifyListeners();
        return true;
      } else {
        if (result['mfa_required'] == true) {
          _mfaRequired = true;
          _showMfaInput = true; // Show MFA input field
          LogService.instance.debug(
              'AuthProvider', 'MFA required! Setting _showMfaInput to true');

          // If user already submitted an OTP code, this is likely an invalid OTP error
          // Show the error message so user knows the code was wrong
          if (otpCode != null && otpCode.isNotEmpty) {
            // Backend returns "Two-factor authentication required" for both cases
            // Replace with clearer message when OTP was actually submitted
            _errorMessage = 'Invalid authentication code. Please try again.';
          } else {
            // First time requesting MFA - don't show error message, it's a normal flow
            _errorMessage = null;
          }
        } else {
          _errorMessage = result['error'] as String?;
          // If user submitted an OTP (is in MFA flow) but got error, keep MFA input visible
          if (otpCode != null) {
            _showMfaInput = true;
          }
        }
        _addTelemetryBreadcrumb(
          'auth',
          'login_failed',
          data: {
            'mfa_required': _mfaRequired,
            'otp_submitted': otpCode != null,
          },
        );
        _isLoading = false;
        notifyListeners();
        return false;
      }
    } catch (e, stackTrace) {
      _logAuthException('Login', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.login',
      );
      _errorMessage =
          'Unable to connect. Please check your network and try again.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<bool> loginWithApiKey({
    required String apiKey,
  }) async {
    _errorMessage = null;
    _isLoading = true;
    notifyListeners();
    await _beginSessionChange();

    try {
      final result = await _authService.loginWithApiKey(apiKey: apiKey);

      LogService.instance.debug(
        'AuthProvider',
        'API key login result received: success=${result['success'] == true}',
      );

      if (result['success'] == true) {
        _apiKey = apiKey;
        _isApiKeyAuth = true;
        ApiConfig.setApiKeyAuth(apiKey);
        _clearTelemetryUser();
        _addTelemetryBreadcrumb(
          'auth',
          'api_key_login_success',
        );
        _isLoading = false;
        notifyListeners();
        return true;
      } else {
        _addTelemetryBreadcrumb(
          'auth',
          'api_key_login_failed',
        );
        _errorMessage = result['error'] as String?;
        _isLoading = false;
        notifyListeners();
        return false;
      }
    } catch (e, stackTrace) {
      _logAuthException('API key login', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.api_key_login',
      );
      _errorMessage =
          'Unable to connect. Please check your network and try again.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<bool> signup({
    required String email,
    required String password,
    required String firstName,
    required String lastName,
    String? inviteCode,
  }) async {
    _errorMessage = null;
    _isLoading = true;
    notifyListeners();
    await _beginSessionChange();

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      final result = await _authService.signup(
        email: email,
        password: password,
        firstName: firstName,
        lastName: lastName,
        deviceInfo: deviceInfo,
        inviteCode: inviteCode,
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        _updateTelemetryUser(_user);
        _addTelemetryBreadcrumb('auth', 'signup_success');
        _isLoading = false;
        notifyListeners();
        return true;
      } else {
        _addTelemetryBreadcrumb('auth', 'signup_failed');
        _errorMessage = result['error'] as String?;
        _isLoading = false;
        notifyListeners();
        return false;
      }
    } catch (e, stackTrace) {
      _logAuthException('Signup', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.signup',
      );
      _errorMessage =
          'Unable to connect. Please check your network and try again.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<List<SsoProvider>?> fetchSsoProviders() =>
      _authService.fetchSsoProviders();

  Future<void> startSsoLogin(String provider) async {
    _errorMessage = null;
    _isLoading = true;
    notifyListeners();

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      final ssoUrl = _authService.buildSsoUrl(
        provider: provider,
        deviceInfo: deviceInfo,
      );

      final launched = await launchUrl(Uri.parse(ssoUrl),
          mode: LaunchMode.externalApplication);
      _addTelemetryBreadcrumb(
        'auth',
        'sso_launch_result',
        data: {'launched': launched},
      );
      if (!launched) {
        _errorMessage = 'Unable to open browser for sign-in.';
      }
    } catch (e, stackTrace) {
      _logAuthException('SSO launch', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.sso_launch',
      );
      _errorMessage = 'Unable to start sign-in. Please try again.';
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<bool> handleSsoCallback(Uri uri) async {
    _errorMessage = null;
    _isLoading = true;
    notifyListeners();
    await _beginSessionChange();

    try {
      final result = await _authService.handleSsoCallback(uri);

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        _ssoOnboardingPending = false;
        _updateTelemetryUser(_user);
        _addTelemetryBreadcrumb(
          'auth',
          'sso_callback_success',
        );
        _isLoading = false;
        notifyListeners();
        return true;
      } else if (result['account_not_linked'] == true) {
        // SSO onboarding needed - store linking data
        _ssoOnboardingPending = true;
        _ssoLinkingCode = result['linking_code'] as String?;
        _ssoEmail = result['email'] as String?;
        _ssoFirstName = result['first_name'] as String?;
        _ssoLastName = result['last_name'] as String?;
        _ssoAllowAccountCreation = result['allow_account_creation'] == true;
        _ssoHasPendingInvitation = result['has_pending_invitation'] == true;
        _addTelemetryBreadcrumb(
          'auth',
          'sso_onboarding_required',
          data: {
            'account_creation_allowed': _ssoAllowAccountCreation,
            'has_pending_invitation': _ssoHasPendingInvitation,
          },
        );
        _isLoading = false;
        notifyListeners();
        return false;
      } else {
        _addTelemetryBreadcrumb(
          'auth',
          'sso_callback_failed',
        );
        _errorMessage = result['error'] as String?;
        _isLoading = false;
        notifyListeners();
        return false;
      }
    } catch (e, stackTrace) {
      _logAuthException('SSO callback', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.sso_callback',
      );
      _errorMessage = 'Sign-in failed. Please try again.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<bool> ssoLinkAccount({
    required String email,
    required String password,
  }) async {
    if (_ssoLinkingCode == null) {
      _errorMessage = 'No pending SSO session. Please try signing in again.';
      notifyListeners();
      return false;
    }

    _errorMessage = null;
    _isLoading = true;
    notifyListeners();
    await _beginSessionChange();

    try {
      final result = await _authService.ssoLink(
        linkingCode: _ssoLinkingCode!,
        email: email,
        password: password,
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        _clearSsoOnboardingState();
        _updateTelemetryUser(_user);
        _addTelemetryBreadcrumb(
          'auth',
          'sso_link_success',
        );
        _isLoading = false;
        notifyListeners();
        return true;
      } else {
        _addTelemetryBreadcrumb('auth', 'sso_link_failed');
        _errorMessage = result['error'] as String?;
        _isLoading = false;
        notifyListeners();
        return false;
      }
    } catch (e, stackTrace) {
      _logAuthException('SSO link', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.sso_link',
      );
      _errorMessage = 'Failed to link account. Please try again.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  Future<bool> ssoCreateAccount({
    String? firstName,
    String? lastName,
  }) async {
    if (_ssoLinkingCode == null) {
      _errorMessage = 'No pending SSO session. Please try signing in again.';
      notifyListeners();
      return false;
    }

    _errorMessage = null;
    _isLoading = true;
    notifyListeners();
    await _beginSessionChange();

    try {
      final result = await _authService.ssoCreateAccount(
        linkingCode: _ssoLinkingCode!,
        firstName: firstName,
        lastName: lastName,
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        _clearSsoOnboardingState();
        _updateTelemetryUser(_user);
        _addTelemetryBreadcrumb(
          'auth',
          'sso_create_account_success',
        );
        _isLoading = false;
        notifyListeners();
        return true;
      } else {
        _addTelemetryBreadcrumb(
          'auth',
          'sso_create_account_failed',
        );
        _errorMessage = result['error'] as String?;
        _isLoading = false;
        notifyListeners();
        return false;
      }
    } catch (e, stackTrace) {
      _logAuthException('SSO create account', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.sso_create_account',
      );
      _errorMessage = 'Failed to create account. Please try again.';
      _isLoading = false;
      notifyListeners();
      return false;
    }
  }

  void cancelSsoOnboarding() {
    _clearSsoOnboardingState();
    notifyListeners();
  }

  void _clearSsoOnboardingState() {
    _ssoOnboardingPending = false;
    _ssoLinkingCode = null;
    _ssoEmail = null;
    _ssoFirstName = null;
    _ssoLastName = null;
    _ssoAllowAccountCreation = false;
    _ssoHasPendingInvitation = false;
  }

  Future<void> logout() async {
    _sessionGeneration++;
    // Detach credentials before waiting for queued writes. Otherwise code
    // running during that wait could still see the ending session's tokens
    // and start a renewal that outlives the logout.
    _tokens = null;
    _user = null;
    _apiKey = null;
    _isApiKeyAuth = false;
    _errorMessage = null;
    _mfaRequired = false;
    ApiConfig.clearApiKeyAuth();
    // Queue the delete after any profile write that was already accepted, so
    // a stale refresh cannot recreate user_data after logout clears it.
    await _queuePersistence(_authService.logout);
    _safeTelemetry(() async {
      TelemetryService.instance.addBreadcrumb('auth', 'logout');
      await TelemetryService.instance.clearUser();
    });
    notifyListeners();
  }

  Future<bool> _refreshToken() async {
    final currentTokens = _tokens;
    if (currentTokens == null) return false;

    // Capture before any await so a logout or new sign-in can invalidate the
    // renewal before its tokens are saved or installed.
    final generation = _sessionGeneration;

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      if (generation != _sessionGeneration || _isApiKeyAuth) return false;

      final result = await _authService.refreshToken(
        refreshToken: currentTokens.refreshToken,
        deviceInfo: deviceInfo,
      );

      if (result['success'] == true) {
        final refreshed = result['tokens'] as AuthTokens?;
        if (refreshed == null) return false;
        if (generation != _sessionGeneration || _isApiKeyAuth) return false;

        await _queuePersistence(() async {
          // Logout may have started while this write waited for earlier
          // persistence work, so re-check immediately before saving.
          if (generation != _sessionGeneration || _isApiKeyAuth) return;
          await _authService.saveTokens(refreshed);
        });

        if (generation != _sessionGeneration || _isApiKeyAuth) return false;
        _tokens = refreshed;
        return true;
      }

      // A failed renewal from an obsolete session must not sign out the
      // session that replaced it.
      if (generation == _sessionGeneration && !_isApiKeyAuth) {
        await logout();
      }
      return false;
    } catch (e) {
      if (generation == _sessionGeneration && !_isApiKeyAuth) {
        await logout();
      }
      return false;
    }
  }

  Future<void> _setTelemetryUser(User? user) async {
    if (user == null) {
      await TelemetryService.instance.clearUser();
      return;
    }

    await TelemetryService.instance.setUserId(user.id);
  }

  void _updateTelemetryUser(User? user) {
    _safeTelemetry(() => _setTelemetryUser(user));
  }

  void _clearTelemetryUser() {
    _safeTelemetry(() => TelemetryService.instance.clearUser());
  }

  void _addTelemetryBreadcrumb(
    String category,
    String message, {
    Map<String, dynamic>? data,
  }) {
    _safeTelemetry(
      () => TelemetryService.instance.addBreadcrumb(
        category,
        message,
        data: data,
      ),
    );
  }

  void _captureTelemetryException(
    Object error,
    StackTrace stackTrace, {
    required String operation,
  }) {
    _safeTelemetry(
      () => TelemetryService.instance.captureHandledException(
        error,
        stackTrace,
        operation: operation,
      ),
    );
  }

  void _safeTelemetry(FutureOr<void> Function() action) {
    unawaited(Future<void>(() async {
      try {
        await action();
      } catch (error) {
        LogService.instance.warning(
          'AuthProvider',
          'Telemetry operation failed: ${error.runtimeType}',
        );
      }
    }));
  }

  Future<String?> getValidAccessToken() async {
    if (_isApiKeyAuth && _apiKey != null) {
      return _apiKey;
    }

    if (_tokens == null) return null;

    if (_tokens!.isExpired) {
      final refreshed = await _refreshToken();
      if (!refreshed) return null;
    }

    return _tokens?.accessToken;
  }

  Future<bool> enableAi() async {
    final accessToken = await getValidAccessToken();
    if (accessToken == null) {
      _errorMessage = 'Session expired. Please login again.';
      notifyListeners();
      return false;
    }

    final generation = _sessionGeneration;
    final result = await _authService.enableAi(accessToken: accessToken);
    if (result['success'] == true) {
      if (generation != _sessionGeneration) return false;

      final updated = result['user'] as User?;
      if (updated == null) return false;

      // Invalidate profile requests that started before this update so their
      // stale ai_enabled value cannot replace it.
      _profileRequestSequence++;
      _user = updated;
      _errorMessage = null;
      notifyListeners();

      try {
        await _queuePersistence(() async {
          // Logout or another sign-in may have happened while this write
          // waited for earlier persistence work.
          if (generation != _sessionGeneration) return;
          await _authService.saveUser(updated);
        });
      } catch (e) {
        _logAuthException('enableAi persistence', e);
      }
      return true;
    }

    _errorMessage = result['error'] as String?;
    notifyListeners();
    return false;
  }

  void clearError() {
    _errorMessage = null;
    notifyListeners();
  }
}
