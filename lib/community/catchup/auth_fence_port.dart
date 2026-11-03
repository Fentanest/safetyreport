// Consumer import compatibility; the actual authprod contract lives in auth/.
library;

export '../auth/authorized_sql.dart';
export '../auth/auth_commit_fence.dart'
    show AuthExecutionContext, AuthWriteContext, AuthFenceWait, AuthStorageWait;

/// Diagnostic/fixture phase strings, never a separate SQL authority validator.
class AuthPhase {
  static const stable = 'stable';
  static const transitioning = 'transitioning';
  static const loggedOut = 'logged_out';
  static const reauthRequired = 'reauth_required';
}
