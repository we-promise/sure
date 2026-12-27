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

class AuthProvider with ChangeNotifier {
  final AuthService _authService;
  final DeviceService _deviceService = DeviceService();
  final Future<void> Function()? _clearSessionData;
  final Future<void> Function()? _clearSessionMemory;
  final Future<void> Function()? _clearCachedAccounts;
  final VoidCallback? _invalidateSessionWork;
  Future<void> _pendingLogoutCleanup = Future<void>.value();
  late final Future<void> _storedAuthLoad;
  int _nextSessionMarker = 0;
  int? _sessionMarker;
  String? _sessionOwnerId;
  // Bumped on every session teardown (logout/invalidate). Lets owner-change
  // cleanup detect that the session was ended while it was suspended, so a
  // sign-in cannot resurrect a session that was cleared mid-recording.
  int _sessionEndCount = 0;
  // Set by an explicit logout and cleared once local data is actually erased,
  // so a retry repeats exactly the cleanup that is still owed: a failed logout
  // is never downgraded, and a failed expiry never erases pending offline work.
  bool _localDataClearPending = false;

  User? _user;
  AuthTokens? _tokens;
  String? _apiKey;
  bool _isApiKeyAuth = false;
  bool _isLoading = true;
  bool _isInitializing = true; // Track initial auth check separately
  String? _errorMessage;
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
    Future<void> Function()? clearSessionData,
    Future<void> Function()? clearSessionMemory,
    Future<void> Function()? clearCachedAccounts,
    VoidCallback? invalidateSessionWork,
  })  : _authService = authService ?? AuthService(),
        _clearSessionData = clearSessionData,
        _clearSessionMemory = clearSessionMemory,
        _clearCachedAccounts = clearCachedAccounts,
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
      _sessionOwnerId = await _authService.getStoredSessionOwner();
      final authMode = await _authService.getStoredAuthMode();

      if (authMode == 'api_key') {
        _apiKey = await _authService.getStoredApiKey();
        if (_apiKey != null) {
          _isApiKeyAuth = true;
          ApiConfig.setApiKeyAuth(_apiKey!);
          await _recordAuthenticatedSession(restored: true);
        }
      } else {
        _tokens = await _authService.getStoredTokens();
        _user = await _authService.getStoredUser();
        if (_tokens != null) {
          await _recordAuthenticatedSession(restored: true);
        }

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

    if (!await _waitForLogoutCleanup()) return false;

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
        if (!await _recordAuthenticatedSession()) {
          _isLoading = false;
          notifyListeners();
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

    if (!await _waitForLogoutCleanup()) return false;

    try {
      final result = await _authService.loginWithApiKey(apiKey: apiKey);

      LogService.instance.debug(
        'AuthProvider',
        'API key login result received: success=${result['success'] == true}',
      );

      if (result['success'] == true) {
        _apiKey = apiKey;
        _isApiKeyAuth = true;
        if (!await _recordAuthenticatedSession()) {
          _isLoading = false;
          notifyListeners();
          return false;
        }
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

    if (!await _waitForLogoutCleanup()) return false;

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
        if (!await _recordAuthenticatedSession()) {
          _isLoading = false;
          notifyListeners();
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

    if (!await _waitForLogoutCleanup()) return;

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

    if (!await _waitForLogoutCleanup()) return false;

    try {
      final result = await _authService.handleSsoCallback(uri);

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        if (!await _recordAuthenticatedSession()) {
          _isLoading = false;
          notifyListeners();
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

    if (!await _waitForLogoutCleanup()) return false;

    try {
      final result = await _authService.ssoLink(
        linkingCode: _ssoLinkingCode!,
        email: email,
        password: password,
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        if (!await _recordAuthenticatedSession()) {
          _isLoading = false;
          notifyListeners();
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

    if (!await _waitForLogoutCleanup()) return false;

    try {
      final result = await _authService.ssoCreateAccount(
        linkingCode: _ssoLinkingCode!,
        firstName: firstName,
        lastName: lastName,
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        _user = result['user'] as User?;
        if (!await _recordAuthenticatedSession()) {
          _isLoading = false;
          notifyListeners();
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

  /// Records a newly authenticated session. Returns false when a concurrent
  /// logout or session invalidation cleared the session while owner-change
  /// cleanup was in flight; callers must then treat the sign-in as unsuccessful
  /// instead of resurrecting the cleared session.
  ///
  /// Set [restored] when the session was loaded from storage rather than
  /// signed in to: its cached data is its own even if no owner was recorded.
  Future<bool> _recordAuthenticatedSession({bool restored = false}) async {
    final endCountBefore = _sessionEndCount;
    final newOwnerId = _currentOwnerIdentity();
    final hadPreviousOwner = _sessionOwnerId != null;
    final ownerChanged = hadPreviousOwner &&
        newOwnerId != null &&
        _sessionOwnerId != newOwnerId;
    // App versions that did not record an owner also left cached rows behind on
    // logout, so data without an owner may belong to somebody else.
    final unknownPreviousOwner = !hadPreviousOwner && !restored;
    if (ownerChanged || unknownPreviousOwner) {
      // The local data is, or may be, another user's: erase the previous
      // user's locally cached data — including pending offline
      // transactions — before the new session becomes usable. Otherwise
      // connectivity-restored auto-sync or a manual sync could replay one
      // user's queued rows under another user's token.
      if (!await _runSessionCleanup(
        _clearSessionData,
        operation: 'auth.owner_change_cleanup',
        logLabel: 'Owner-change cleanup',
      )) {
        return _rejectUnsafeSession(endCountBefore);
      }
    } else if (hadPreviousOwner && newOwnerId == null) {
      // No authenticated identity is available. Do not expose server-derived
      // cached accounts to this unverified session.
      if (!await _runSessionCleanup(
        _clearCachedAccounts,
        operation: 'auth.unverified_owner_account_cache',
        logLabel: 'Unverified-owner account cache cleanup',
      )) {
        return _rejectUnsafeSession(endCountBefore);
      }
    }
    // A restored session, or the same user re-authenticating (e.g. after an
    // expired session), keeps its cached data and pending offline work.
    if (newOwnerId != null) {
      try {
        await _authService.saveSessionOwner(newOwnerId);
      } catch (e, stackTrace) {
        _logAuthException('Session owner persistence', e);
        _captureTelemetryException(
          e,
          stackTrace,
          operation: 'auth.session_owner_persistence',
        );
        return _rejectUnsafeSession(endCountBefore);
      }
      if (_sessionEndCount != endCountBefore) {
        return _rejectUnsafeSession(endCountBefore);
      }
    }
    _sessionMarker = ++_nextSessionMarker;
    _sessionOwnerId = newOwnerId;
    return true;
  }

  String? _currentOwnerIdentity() {
    final userId = _user?.id;
    if (userId != null) return 'user:$userId';

    final apiKey = _apiKey;
    if (_isApiKeyAuth && apiKey != null) {
      return 'api_key:${_fingerprintApiKey(apiKey)}';
    }

    return null;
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

  /// Runs an owner-reconciliation [cleanup] while recording a session. Returns
  /// false when a logout or session invalidation ran while the cleanup was
  /// suspended, so the caller does not resurrect the session that was cleared.
  Future<bool> _runSessionCleanup(
    Future<void> Function()? cleanup, {
    required String operation,
    required String logLabel,
  }) async {
    final endCountBefore = _sessionEndCount;
    // Owner reconciliation calls cleanup directly rather than through
    // [_endSession], so it owns the single synchronous invalidation here.
    _invalidateSessionWork?.call();
    try {
      await cleanup?.call();
    } catch (e, stackTrace) {
      _logAuthException(logLabel, e);
      _captureTelemetryException(e, stackTrace, operation: operation);
      return false;
    }
    return _sessionEndCount == endCountBefore;
  }

  /// Rejects the sign-in that began when [_sessionEndCount] was
  /// [endCountBefore]. If a teardown has happened since, it already cleared
  /// this sign-in's credentials, and any present now belong to a newer session
  /// that must be left alone.
  Future<bool> _rejectUnsafeSession(int endCountBefore) async {
    if (_sessionEndCount != endCountBefore) return false;
    try {
      await _endSession(
        clearLocalData: false,
        invalidateSession: false,
      );
    } catch (_) {
      // Cleanup failures are already logged and captured by
      // [_performLogoutCleanup]. Authentication still remains invalidated.
    }
    _errorMessage =
        'Unable to safely switch accounts. Please try signing in again.';
    return false;
  }

  Future<bool> _waitForLogoutCleanup() async {
    // An SSO callback can cold-start the app. Until the stored owner is loaded,
    // a returning user would look unknown and lose their pending offline work.
    await _storedAuthLoad;
    while (true) {
      final pending = _pendingLogoutCleanup;
      try {
        await pending;
      } catch (_) {
        // Retry once before blocking authentication. A database operation that
        // was already being drained can make the first clear fail transiently.
        final retry = pending.catchError((Object _) {}).then(
              (_) => _performLogoutCleanup(),
            );
        _pendingLogoutCleanup = retry;
        try {
          await retry;
        } catch (_) {
          _errorMessage =
              'Local data cleanup did not finish. Sign-in is blocked to protect your data.';
          _isLoading = false;
          notifyListeners();
          return false;
        }
      }
      if (identical(pending, _pendingLogoutCleanup)) return true;
    }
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
    await logout();
    return true;
  }

  Future<void> _invalidateAuthentication() =>
      _endSession(clearLocalData: false);

  Future<void> _endSession({
    required bool clearLocalData,
    bool invalidateSession = true,
  }) {
    _sessionEndCount++;
    if (invalidateSession) {
      _invalidateSessionWork?.call();
    }
    _tokens = null;
    _user = null;
    _apiKey = null;
    _isApiKeyAuth = false;
    _errorMessage = null;
    _mfaRequired = false;
    _showMfaInput = false;
    _clearSsoOnboardingState();
    if (clearLocalData) {
      _localDataClearPending = true;
      _sessionMarker = null;
      _sessionOwnerId = null;
    }
    ApiConfig.clearApiKeyAuth();

    final cleanup = _pendingLogoutCleanup
        .catchError((Object _) {})
        .then((_) => _performLogoutCleanup());
    _pendingLogoutCleanup = cleanup;
    notifyListeners();
    return cleanup;
  }

  Future<void> _performLogoutCleanup() async {
    Object? firstError;
    StackTrace? firstStackTrace;

    try {
      await _authService.logout();
    } catch (e, stackTrace) {
      _logAuthException('Secure auth cleanup', e);
      _captureTelemetryException(
        e,
        stackTrace,
        operation: 'auth.secure_storage_cleanup',
      );
      firstError = e;
      firstStackTrace = stackTrace;
    }

    if (_localDataClearPending) {
      try {
        await _clearSessionData?.call();
        await _authService.clearSessionOwner();
        _localDataClearPending = false;
      } catch (e, stackTrace) {
        _logAuthException('Local session cleanup', e);
        _captureTelemetryException(
          e,
          stackTrace,
          operation: 'auth.local_session_cleanup',
        );
        firstError ??= e;
        firstStackTrace ??= stackTrace;
      }
    } else {
      try {
        await _clearSessionMemory?.call();
      } catch (e, stackTrace) {
        _logAuthException('Local session invalidation', e);
        _captureTelemetryException(
          e,
          stackTrace,
          operation: 'auth.local_session_invalidation',
        );
        firstError ??= e;
        firstStackTrace ??= stackTrace;
      }
    }

    _safeTelemetry(() async {
      TelemetryService.instance.addBreadcrumb('auth', 'logout');
      await TelemetryService.instance.clearUser();
    });

    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }

  Future<bool> _refreshToken() async {
    if (_tokens == null) return false;

    try {
      final deviceInfo = await _deviceService.getDeviceInfo();
      final result = await _authService.refreshToken(
        refreshToken: _tokens!.refreshToken,
        deviceInfo: deviceInfo,
      );

      if (result['success'] == true) {
        _tokens = result['tokens'] as AuthTokens?;
        return true;
      } else {
        // Token refresh failed, clear auth state
        await _invalidateAuthentication();
        return false;
      }
    } catch (e) {
      await _invalidateAuthentication();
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

    final result = await _authService.enableAi(accessToken: accessToken);
    if (result['success'] == true) {
      _user = result['user'] as User?;
      _errorMessage = null;
      notifyListeners();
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
