import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';
import '../models/user.dart';
import '../models/auth_tokens.dart';
import '../models/sso_provider.dart';
import '../services/auth_service.dart';
import '../services/device_service.dart';
import '../services/api_config.dart';
import '../services/log_service.dart';
import '../services/telemetry_service.dart';

enum AuthCleanupFailure { pendingCleanup, unsafeSession }

class AuthProvider with ChangeNotifier {
  final AuthService _authService;
  final DeviceService _deviceService;
  final Future<void> Function(String? owner, bool discard)? _clearSessionData;
  final Future<void> Function(String owner)? _restorePendingTransactions;
  final Future<void> Function()? _clearSessionMemory;
  final VoidCallback? _invalidateSessionWork;
  Future<void> _sessionQueue = Future<void>.value();
  Future<bool>? _pendingTokenRefresh;
  late final Future<void> _storedAuthLoad;
  int _nextSessionMarker = 0;
  int? _sessionMarker;
  String? _sessionOwnerId;
  int _signInGeneration = 0;
  String? _cacheOwnerId;
  bool _cacheIsEmpty = false;
  bool _cleanupStateLoaded = false;
  bool _localDataClearPending = false;
  bool _discardPendingWork = false;
  bool _credentialClearPending = false;
  bool _memoryClearPending = false;

  User? _user;
  AuthTokens? _tokens;
  String? _apiKey;
  bool _isApiKeyAuth = false;
  bool _isLoading = true;
  bool _isInitializing = true; // Track initial auth check separately
  String? _errorMessage;
  AuthCleanupFailure? _cleanupFailure;
  bool _mfaRequired = false;
  bool _showMfaInput = false; // Track if we should show MFA input field

  // SSO onboarding state
  bool _ssoOnboardingPending = false;
  String? _ssoLinkingCode;
  String? _ssoEmail;
  String? _ssoFirstName;
  String? _ssoLastName;
  bool _ssoAllowAccountCreation = false;
  bool _ssoHasPendingInvitation = false;

  User? get user => _user;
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
  AuthCleanupFailure? get cleanupFailure => _cleanupFailure;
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
  int? get sessionMarker => _sessionMarker;
  String? get sessionOwnerId => _sessionOwnerId;

  AuthProvider({
    AuthService? authService,
    DeviceService? deviceService,
    Future<void> Function(String? owner, bool discard)? clearSessionData,
    Future<void> Function(String owner)? restorePendingTransactions,
    Future<void> Function()? clearSessionMemory,
    VoidCallback? invalidateSessionWork,
  })  : _authService = authService ?? AuthService(),
        _deviceService = deviceService ?? DeviceService(),
        _clearSessionData = clearSessionData,
        _restorePendingTransactions = restorePendingTransactions,
        _clearSessionMemory = clearSessionMemory,
        _invalidateSessionWork = invalidateSessionWork {
    _storedAuthLoad = _loadStoredAuth();
  }

  void _logAuthException(String operation, Object error) {
    LogService.instance.error(
      'AuthProvider',
      '$operation failed with ${error.runtimeType}',
    );
  }

  Future<void> _loadStoredAuth() async {
    _isLoading = true;
    _isInitializing = true;
    notifyListeners();

    try {
      await _serializeSessionChange(() async {
        await _loadCleanupState();
        await _finishPendingCleanup();

        final authMode = await _authService.getStoredAuthMode();
        final apiKey =
            authMode == 'api_key' ? await _authService.getStoredApiKey() : null;
        final tokens =
            authMode == 'api_key' ? null : await _authService.getStoredTokens();
        final user = tokens == null ? null : await _authService.getStoredUser();
        final owner = _ownerIdentity(user, apiKey);
        if (owner != null && (_cacheOwnerId == null || _cacheOwnerId == owner)) {
          if (_cacheOwnerId == null) {
            // Retained credentials identify the session, but cannot vouch
            // for rows left by versions that did not record a cache owner.
            _localDataClearPending = true;
            await _finishPendingCleanup();
            await _authService.saveSessionOwner(owner);
            _cacheOwnerId = owner;
          }
          _cacheIsEmpty = false;
          await _restorePendingTransactions?.call(owner);
          if (_isCurrentSignIn(0)) {
            _activateSession(owner, tokens: tokens, user: user, apiKey: apiKey);
          }
        } else if (apiKey != null || tokens != null) {
          _credentialClearPending = true;
          _localDataClearPending = true;
          await _finishPendingCleanup();
        }
      });

      if (_tokens?.isExpired == true && _signInGeneration == 0) {
        final results = await Connectivity().checkConnectivity();
        if (_signInGeneration == 0 && _tokens != null) {
          final isOnline = results.any((result) =>
              result == ConnectivityResult.mobile ||
              result == ConnectivityResult.wifi ||
              result == ConnectivityResult.ethernet ||
              result == ConnectivityResult.vpn ||
              result == ConnectivityResult.bluetooth);
          if (isOnline) {
            await _refreshToken();
          } else {
            await _invalidateAuthentication();
          }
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
      _captureTelemetryException(e, stackTrace, operation: 'auth.load_stored');
      _clearActiveCredentials();
      _clearTelemetryUser();
    }

    if (_signInGeneration == 0) _isLoading = false;
    _isInitializing = false;
    notifyListeners();
  }

  Future<bool> login({
    required String email,
    required String password,
    String? otpCode,
  }) async {
    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _mfaRequired = false;
    _isLoading = true;
    // Don't reset _showMfaInput if we're submitting OTP code
    if (otpCode == null) {
      _showMfaInput = false;
    }
    notifyListeners();

    if (!await _prepareSignIn(generation)) return false;

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      if (!_isCurrentSignIn(generation)) return false;
      final result = await _authService.login(
        email: email,
        password: password,
        deviceInfo: deviceInfo,
        otpCode: otpCode,
      );
      if (!_isCurrentSignIn(generation)) return false;

      LogService.instance.debug(
        'AuthProvider',
        'Login result received: success=${result['success'] == true}, mfa_required=${result['mfa_required'] == true}',
      );

      if (result['success'] == true) {
        if (!await _recordAuthenticatedSession(
              generation,
              tokens: result['tokens'] as AuthTokens?,
              user: result['user'] as User?,
            ) ||
            !_isCurrentSignIn(generation)) {
          return false;
        }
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
            _cleanupFailure = null;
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
      if (!_isCurrentSignIn(generation)) return false;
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

  Future<bool> loginWithApiKey({required String apiKey}) async {
    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _isLoading = true;
    notifyListeners();

    if (!await _prepareSignIn(generation)) return false;

    try {
      final result = await _authService.loginWithApiKey(apiKey: apiKey);
      if (!_isCurrentSignIn(generation)) return false;

      LogService.instance.debug(
        'AuthProvider',
        'API key login result received: success=${result['success'] == true}',
      );

      if (result['success'] == true) {
        if (!await _recordAuthenticatedSession(generation, apiKey: apiKey) ||
            !_isCurrentSignIn(generation)) {
          return false;
        }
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
      if (!_isCurrentSignIn(generation)) return false;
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
    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _isLoading = true;
    notifyListeners();

    if (!await _prepareSignIn(generation)) return false;

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      if (!_isCurrentSignIn(generation)) return false;
      final result = await _authService.signup(
        email: email,
        password: password,
        firstName: firstName,
        lastName: lastName,
        deviceInfo: deviceInfo,
        inviteCode: inviteCode,
      );
      if (!_isCurrentSignIn(generation)) return false;

      if (result['success'] == true) {
        if (!await _recordAuthenticatedSession(
              generation,
              tokens: result['tokens'] as AuthTokens?,
              user: result['user'] as User?,
            ) ||
            !_isCurrentSignIn(generation)) {
          return false;
        }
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
      if (!_isCurrentSignIn(generation)) return false;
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
    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _isLoading = true;
    notifyListeners();

    if (!await _prepareSignIn(generation)) return;

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      if (!_isCurrentSignIn(generation)) return;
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
      if (_isCurrentSignIn(generation) && !launched) {
        _errorMessage = 'Unable to open browser for sign-in.';
      }
    } catch (e, stackTrace) {
      _logAuthException('SSO launch', e);
      _captureTelemetryException(e, stackTrace, operation: 'auth.sso_launch');
      if (_isCurrentSignIn(generation)) {
        _errorMessage = 'Unable to start sign-in. Please try again.';
      }
    } finally {
      if (_isCurrentSignIn(generation)) {
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  Future<bool> handleSsoCallback(Uri uri) async {
    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _isLoading = true;
    notifyListeners();

    if (!await _prepareSignIn(generation)) return false;

    try {
      final result = await _authService.handleSsoCallback(uri);
      if (!_isCurrentSignIn(generation)) return false;

      if (result['success'] == true) {
        if (!await _recordAuthenticatedSession(
              generation,
              tokens: result['tokens'] as AuthTokens?,
              user: result['user'] as User?,
            ) ||
            !_isCurrentSignIn(generation)) {
          return false;
        }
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
      if (!_isCurrentSignIn(generation)) return false;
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

    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _isLoading = true;
    notifyListeners();

    if (!await _prepareSignIn(generation)) return false;

    try {
      final result = await _authService.ssoLink(
        linkingCode: _ssoLinkingCode!,
        email: email,
        password: password,
      );
      if (!_isCurrentSignIn(generation)) return false;

      if (result['success'] == true) {
        if (!await _recordAuthenticatedSession(
              generation,
              tokens: result['tokens'] as AuthTokens?,
              user: result['user'] as User?,
            ) ||
            !_isCurrentSignIn(generation)) {
          return false;
        }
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
      if (!_isCurrentSignIn(generation)) return false;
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

    final generation = ++_signInGeneration;
    _errorMessage = null;
    _cleanupFailure = null;
    _isLoading = true;
    notifyListeners();

    if (!await _prepareSignIn(generation)) return false;

    try {
      final result = await _authService.ssoCreateAccount(
        linkingCode: _ssoLinkingCode!,
        firstName: firstName,
        lastName: lastName,
      );
      if (!_isCurrentSignIn(generation)) return false;

      if (result['success'] == true) {
        if (!await _recordAuthenticatedSession(
              generation,
              tokens: result['tokens'] as AuthTokens?,
              user: result['user'] as User?,
            ) ||
            !_isCurrentSignIn(generation)) {
          return false;
        }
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
      if (!_isCurrentSignIn(generation)) return false;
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

  bool _isCurrentSignIn(int generation) => generation == _signInGeneration;

  Future<T> _serializeSessionChange<T>(Future<T> Function() change) {
    final next = _sessionQueue.then((_) => change());
    _sessionQueue = next.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return next;
  }

  Future<bool> _prepareSignIn(int generation) async {
    await _storedAuthLoad;
    if (!_isCurrentSignIn(generation)) return false;
    try {
      await _serializeSessionChange(() async {
        await _loadCleanupState();
        await _finishPendingCleanup();
      });
      return _isCurrentSignIn(generation);
    } catch (error, stackTrace) {
      return _signInCleanupFailed(
        generation, error, stackTrace, AuthCleanupFailure.pendingCleanup,
      );
    }
  }

  Future<bool> _recordAuthenticatedSession(
    int generation, {
    AuthTokens? tokens,
    User? user,
    String? apiKey,
  }) async {
    try {
      return await _serializeSessionChange(() async {
        if (!_isCurrentSignIn(generation)) return false;
        final owner = _ownerIdentity(user, apiKey);
        if (owner == null || (apiKey == null && tokens == null)) {
          throw StateError('Missing authenticated identity');
        }

        if (_sessionMarker != null ||
            (!_cacheIsEmpty && _cacheOwnerId != owner)) {
          _invalidateSessionWork?.call();
          _memoryClearPending = true;
        }
        _clearActiveCredentials();

        if (!_cacheIsEmpty && _cacheOwnerId != owner) {
          _localDataClearPending = true;
          _credentialClearPending = true;
        }
        await _finishPendingCleanup();
        if (!_isCurrentSignIn(generation)) return false;

        await _authService.saveSessionOwner(owner);
        _cacheOwnerId = owner;
        if (!_isCurrentSignIn(generation)) return false;

        // The persisted owner must identify active rows even if the app exits
        // before the credential write. A future owner will reconcile them.
        _cacheIsEmpty = false;
        await _restorePendingTransactions?.call(owner);
        if (!_isCurrentSignIn(generation)) return false;

        // A partial secure-storage write must be cleared before another
        // attempt, including after the app is restarted.
        _credentialClearPending = true;
        await _authService.saveAuthenticatedSession(
          tokens: tokens,
          user: user,
          apiKey: apiKey,
        );
        _credentialClearPending = false;
        if (!_isCurrentSignIn(generation)) return false;

        _activateSession(owner, tokens: tokens, user: user, apiKey: apiKey);
        return true;
      });
    } catch (error, stackTrace) {
      return _signInCleanupFailed(
        generation, error, stackTrace, AuthCleanupFailure.unsafeSession,
      );
    }
  }

  bool _signInCleanupFailed(
    int generation,
    Object error,
    StackTrace stackTrace,
    AuthCleanupFailure failure,
  ) {
    if (!_isCurrentSignIn(generation)) return false;
    _logAuthException('Session reconciliation', error);
    _captureTelemetryException(
      error,
      stackTrace,
      operation: 'auth.session_reconciliation',
    );
    _cleanupFailure = failure;
    _isLoading = false;
    notifyListeners();
    return false;
  }

  void _activateSession(
    String owner, {
    AuthTokens? tokens,
    User? user,
    String? apiKey,
  }) {
    _tokens = tokens;
    _user = user;
    _apiKey = apiKey;
    _isApiKeyAuth = apiKey != null;
    if (apiKey != null) ApiConfig.setApiKeyAuth(apiKey);
    _cacheIsEmpty = false;
    _sessionOwnerId = owner;
    _sessionMarker = ++_nextSessionMarker;
  }

  String? _ownerIdentity(User? user, String? apiKey) {
    final server = ApiConfig.baseUrl;
    if (apiKey != null && apiKey.isNotEmpty) {
      return '$server|api_key:${_fingerprintApiKey(apiKey)}';
    }
    if (user == null || user.id.isEmpty || user.id == 'null') return null;
    return '$server|user:${user.id}';
  }

  /// Produces a stable identifier without retaining the API key after an
  /// automatic authentication invalidation. Two independent 32-bit FNV-1a
  /// passes keep collision risk negligible for session ownership checks.
  String _fingerprintApiKey(String apiKey) {
    var left = 0x811c9dc5;
    var right = 0x9e3779b9;
    for (final codeUnit in apiKey.codeUnits) {
      left = ((left ^ codeUnit) * 0x01000193) & 0xffffffff;
      right = ((right ^ codeUnit) * 0x85ebca6b) & 0xffffffff;
    }
    return '${left.toRadixString(16).padLeft(8, '0')}'
        '${right.toRadixString(16).padLeft(8, '0')}';
  }

  Future<void> logout() => _endSession(clearLocalData: true);

  /// Clears the in-memory session without erasing persisted local data such as
  /// pending offline transactions. Use this when a session expired or the
  /// server rejected it, as opposed to an explicit user sign-out via [logout],
  /// so queued offline work survives until the user authenticates again.
  Future<void> invalidateAuthentication() => _invalidateAuthentication();

  Future<bool> logoutIfCurrentSession({
    required int marker,
    String? userId,
  }) async {
    // Decide from the session that is actually established now, not from the
    // authentication-attempt counter: an attempt that merely started and then
    // failed bumps the counter without recording a replacement session, and
    // the deleted session's data must still be cleared in that case.
    //
    // A successful login/signup after the deletion request records a new
    // session marker (and may change the owner). Only then is the deleted
    // session gone and the replacement must be preserved.
    final replacedByNewSession =
        _sessionMarker != null && marker != _sessionMarker;
    final differentUserSignedIn =
        userId != null && _sessionOwnerId != null && userId != _sessionOwnerId;
    if (replacedByNewSession || differentUserSignedIn) {
      return false;
    }
    await _endSession(clearLocalData: true, discard: true);
    return true;
  }

  Future<void> _invalidateAuthentication() =>
      _endSession(clearLocalData: false);

  void _clearActiveCredentials() {
    _tokens = null;
    _user = null;
    _apiKey = null;
    _isApiKeyAuth = false;
    _pendingTokenRefresh = null;
    ApiConfig.clearApiKeyAuth();
  }

  Future<void> _endSession({
    required bool clearLocalData,
    bool discard = false,
  }) {
    final generation = ++_signInGeneration;
    _invalidateSessionWork?.call();
    _clearActiveCredentials();
    _errorMessage = null;
    _cleanupFailure = null;
    _mfaRequired = false;
    _showMfaInput = false;
    _isLoading = false;
    _clearSsoOnboardingState();
    if (clearLocalData) {
      _sessionMarker = null;
      _sessionOwnerId = null;
    }
    _clearTelemetryUser();

    final cleanup = _serializeSessionChange(() async {
      _localDataClearPending |= clearLocalData;
      _discardPendingWork |= discard;
      _credentialClearPending = true;
      _memoryClearPending = true;
      try {
        await _finishPendingCleanup();
      } catch (error, stackTrace) {
        _logAuthException('Local session cleanup', error);
        _captureTelemetryException(
          error,
          stackTrace,
          operation: 'auth.local_session_cleanup',
        );
        if (_isCurrentSignIn(generation)) {
          _cleanupFailure = AuthCleanupFailure.pendingCleanup;
          notifyListeners();
        }
        rethrow;
      }
    });
    notifyListeners();
    return cleanup;
  }

  Future<void> _loadCleanupState() async {
    if (_cleanupStateLoaded) return;
    _cacheOwnerId = await _authService.getStoredSessionOwner();
    final discard = await _authService.pendingLocalCleanupDiscardsWork();
    _localDataClearPending |= discard != null;
    _discardPendingWork |= discard == true;
    _credentialClearPending |= _localDataClearPending ||
        await _authService.hasPendingCredentialWrite();
    _cleanupStateLoaded = true;
  }

  Future<void> _finishPendingCleanup() async {
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    if (_localDataClearPending) {
      await attempt(() => _authService.markLocalCleanupPending(
            discard: _discardPendingWork,
          ));
    }
    if (_credentialClearPending) {
      await attempt(() async {
        await _authService.logout();
        await _authService.clearPendingCredentialWrite();
        _credentialClearPending = false;
      });
    }

    if (_localDataClearPending) {
      // Local cleanup can succeed even when secure storage is unavailable.
      // Keep the owner and the durable marker until every step finishes.
      await attempt(() async {
        await _clearSessionData?.call(_cacheOwnerId, _discardPendingWork);
        _memoryClearPending = false;
      });
      if (firstError == null) {
        await attempt(() async {
          await _authService.clearSessionOwner();
          await _authService.clearLocalCleanupPending();
          _cacheOwnerId = null;
          _cacheIsEmpty = true;
          _localDataClearPending = false;
          _discardPendingWork = false;
        });
      }
    } else if (_memoryClearPending) {
      await attempt(() async {
        await _clearSessionMemory?.call();
        _memoryClearPending = false;
      });
    }

    final failed = firstError;
    if (failed != null) Error.throwWithStackTrace(failed, firstStackTrace!);
  }

  Future<bool> _refreshToken() {
    final tokens = _tokens;
    if (tokens == null) return Future.value(false);
    final pending = _pendingTokenRefresh;
    if (pending != null) return pending;
    final refresh = _refreshSession(tokens);
    _pendingTokenRefresh = refresh;
    return refresh.whenComplete(() {
      if (identical(_pendingTokenRefresh, refresh)) _pendingTokenRefresh = null;
    });
  }

  Future<bool> _refreshSession(AuthTokens original) async {
    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      if (!identical(_tokens, original)) return false;
      final result = await _authService.refreshToken(
        refreshToken: original.refreshToken,
        deviceInfo: deviceInfo,
      );
      final replacement =
          result['success'] == true ? result['tokens'] as AuthTokens? : null;
      if (replacement != null) {
        return await _serializeSessionChange(() async {
          if (!identical(_tokens, original)) return false;
          await _authService.saveRefreshedTokens(replacement);
          if (!identical(_tokens, original)) return false;
          _tokens = replacement;
          return true;
        });
      }
    } catch (error) {
      _logAuthException('Token refresh', error);
    }

    if (identical(_tokens, original)) {
      try {
        await _invalidateAuthentication();
      } catch (_) {
        // Teardown already reported the failure and retained cleanup for retry.
      }
    }
    return false;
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
      final marker = _sessionMarker;
      final refreshed = await _refreshToken();
      if (!refreshed || marker != _sessionMarker) return null;
    }

    return _tokens?.accessToken;
  }

  Future<bool> enableAi() async {
    final marker = _sessionMarker;
    final accessToken = await getValidAccessToken();
    if (accessToken == null) {
      _errorMessage = 'Session expired. Please login again.';
      notifyListeners();
      return false;
    }
    if (marker != _sessionMarker) return false;

    final result = await _authService.enableAi(accessToken: accessToken);
    try {
      return await _serializeSessionChange(() async {
        if (!isAuthenticated || marker != _sessionMarker) return false;
        final user = result['user'] as User?;
        if (result['success'] == true && user != null && user.id == _user?.id) {
          await _authService.saveUser(user);
          if (!isAuthenticated || marker != _sessionMarker) return false;
          _user = user;
          _errorMessage = null;
          _cleanupFailure = null;
          notifyListeners();
          return true;
        }

        _errorMessage = result['error'] as String?;
        notifyListeners();
        return false;
      });
    } catch (error, stackTrace) {
      _logAuthException('Save AI preference', error);
      _captureTelemetryException(error, stackTrace, operation: 'auth.enable_ai');
      return false;
    }
  }

  void clearError() {
    _errorMessage = null;
    _cleanupFailure = null;
    notifyListeners();
  }
}
