import '../providers/auth_provider.dart';
import 'app_localizations.dart';

String? authErrorMessage(AppLocalizations l, AuthProvider auth) =>
    switch (auth.cleanupFailure) {
      AuthCleanupFailure.pendingCleanup => l.authCleanupPending,
      AuthCleanupFailure.unsafeSession => l.authCleanupUnsafeSession,
      null => auth.errorMessage,
    };
