import 'authorized_sql.dart' as auth;
import 'auth_commit_fence.dart' as core;
import '../campaign/control/control_channel.dart' show ControlError;
import '../campaign/control/control_executor.dart' show UnitCleanupPending;
import '../v3/client.dart' show V3Failure;

/// Permission/lifetime failures belong to the unit owner. They are never SQL
/// storage statistics or permission to compensate with another queue write.
void rethrowSqlAuthorityFailure(Object error, StackTrace stack) {
  if (error is auth.AuthStale ||
      error is auth.AuthUnavailable ||
      error is auth.AuthBusinessWriteDeclined ||
      error is ControlError ||
      error is UnitCleanupPending ||
      (error is core.AuthFenceWait && error is! core.AuthStorageWait) ||
      (error is V3Failure && error.code == 'context_mismatch')) {
    Error.throwWithStackTrace(error, stack);
  }
}
