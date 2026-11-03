/// Typed handling of challenge lifecycle errors (plan §7 W2 stage 2).
///
/// Codes come from `contracts/community-ingest-v3/errors.json` (map 56f026e,
/// "챌린지 생명주기 오류"). Nothing here can produce a verdict: the client
/// never decides pass/mismatch, so 404s, withdrawn reports, login errors and
/// network failures end up as retry or neutral close only. Only the exact
/// `error.code` matters; a bare HTTP status (a gateway 404, a 401) is a retry.
library;

import 'package:sqflite/sqflite.dart' show Database, DatabaseExecutor;
import '../auth/product_auth_fence.dart' show authorizedV3StateRoot;
import '../v3/persistence.dart' show v3StateScope;
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart' as core;
import '../campaign/control/control_channel.dart' show ControlError;
import '../campaign/control/control_executor.dart' show UnitCleanupPending;
import '../v3/client.dart' show V3Failure;

/// A product body is already in its prepared unit zone. Algorithm fixtures
/// enter their explicit SQL runner later and do not represent product bodies.
/// This check performs no SQL or external session read.
void requireChallengeUnitBody(DatabaseExecutor database, String scope) {
  final unit = auth.UnitAuthSession.current;
  if (unit == null) {
    return; // no authority issued; the supplied runner must admit SQL
  }
  if (database is! Database) {
    auth.AuthSqlInvocation.deny(
      const auth.AuthStale('foreign_challenge_database'),
    );
  }
  authorizedV3StateRoot(
    database: database,
    ticket: unit.ticket,
    write: unit.write,
    scope: scope,
  ); // metadata/issuer check, no SQL
  final snapshot = unit.ticket.scope;
  if (snapshot['dataset'] is! String ||
      snapshot['local'] is! String ||
      scope !=
          v3StateScope(
            owner: unit.ticket.ownerId,
            dataset: snapshot['dataset'],
            local: snapshot['local'] as String,
          )) {
    auth.AuthSqlInvocation.deny(
      const auth.AuthStale('foreign_challenge_scope'),
    );
  }
}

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

enum ChallengeErrorKind {
  finalized('challenge_finalized'),
  notOpen('challenge_not_open'),
  notReceived('challenge_not_received'),
  scopeMismatch('challenge_scope_mismatch'),
  unknown('challenge_unknown'),
  contextReceiptExpired('context_receipt_expired'),
  contextReceiptInvalid('context_receipt_invalid'),
  responseNotAccepted('response_not_accepted'),
  retryTooEarly('retry_too_early'),

  /// Not a lifecycle code but both received and response can return it: the
  /// same request id carried different content. Resending that id repeats the
  /// conflict, so it restarts with a new request id.
  requestConflict('request_conflict'),

  /// Not a challenge lifecycle code: network, login, 5xx, unknown body.
  other('');

  const ChallengeErrorKind(this.code);
  final String code;
}

class ChallengeError {
  const ChallengeError(this.kind, {this.status, this.retryAfter, this.code});
  final ChallengeErrorKind kind;
  final int? status;
  final String? code;

  /// `error.retry_after_seconds` (1..86400) when the server gave a usable one.
  final Duration? retryAfter;
}

/// [body] is the decoded JSON (`{"error":{...}}`) or null when not JSON.
ChallengeError parseChallengeError(int? status, Object? body) {
  final e = body is Map && body['error'] is Map ? body['error'] as Map : null;
  final code = e?['code'] is String ? e!['code'] as String : null;
  final secs = e?['retry_after_seconds'];
  final retryAfter = secs is int && secs >= 1 && secs <= 86400
      ? Duration(seconds: secs)
      : null;
  final kind = ChallengeErrorKind.values.firstWhere(
    (k) => k != ChallengeErrorKind.other && k.code == code,
    orElse: () => ChallengeErrorKind.other,
  );
  return ChallengeError(
    kind,
    status: status,
    code: code,
    retryAfter: retryAfter,
  );
}

enum ChallengeActionKind {
  /// Try again later with the same request id (it is idempotent).
  retrySameRequest,

  /// Try again later with a fresh request id / fresh context.
  retryNewRequest,

  /// The server has no record that we confirmed receipt: do `received` again.
  redoReceived,

  /// Server says it is already finalized. Stop; the outcome is read elsewhere.
  closeFinalized,

  /// Nothing more can be done for this challenge. Carries no score meaning.
  closeNeutral,
}

class ChallengeAction {
  const ChallengeAction(
    this.kind,
    this.reason, {
    this.retryAfter,
    this.exactRetryAfter = false,
  });
  final ChallengeActionKind kind;
  final String reason;
  final Duration? retryAfter;

  /// True for `retry_too_early`: the server sends the seconds until the window
  /// opens, so wait exactly that (no 15 minute floor). The 15 minute spacing
  /// of signed attempts comes from the attempt number, not from this wait.
  final bool exactRetryAfter;
}

ChallengeAction challengeActionFor(ChallengeError e) {
  final reason = e.code ?? (e.status == null ? 'network' : 'http_${e.status}');
  switch (e.kind) {
    case ChallengeErrorKind.finalized:
      return ChallengeAction(ChallengeActionKind.closeFinalized, reason);
    case ChallengeErrorKind.notOpen:
    case ChallengeErrorKind.unknown:
      return ChallengeAction(ChallengeActionKind.closeNeutral, reason);
    case ChallengeErrorKind.notReceived:
      return ChallengeAction(ChallengeActionKind.redoReceived, reason);
    case ChallengeErrorKind.scopeMismatch:
    case ChallengeErrorKind.contextReceiptExpired:
    case ChallengeErrorKind.contextReceiptInvalid:
    case ChallengeErrorKind.requestConflict:
      return ChallengeAction(ChallengeActionKind.retryNewRequest, reason);
    case ChallengeErrorKind.responseNotAccepted:
      return ChallengeAction(ChallengeActionKind.retrySameRequest, reason);
    case ChallengeErrorKind.retryTooEarly:
      return ChallengeAction(
        ChallengeActionKind.retrySameRequest,
        reason,
        retryAfter: e.retryAfter,
        exactRetryAfter: e.retryAfter != null,
      );
    case ChallengeErrorKind.other:
      return ChallengeAction(
        ChallengeActionKind.retrySameRequest,
        reason,
        retryAfter: e.retryAfter,
      );
  }
}
