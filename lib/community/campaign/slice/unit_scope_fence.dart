// Consumer-side adapters only. Canonical auth validation stays in the issuing
// ProductAuthFence through the original UnitAuthSession, never copied SQL.
library;

import 'package:sqflite/sqflite.dart';
import '../../auth/auth_commit_fence.dart' as core;
import '../../auth/authorized_sql.dart' as auth;
import '../../v3/run_identity.dart' show UploadRunSnapshot;
import '../control/control_executor.dart' show UnitFence;
import '../reconcile_model.dart';
import '../reconcile_scope_fence.dart';
import '../run_key.dart';

class UnitDomainGuard implements ReconcileUnitGuard {
  UnitDomainGuard(this.session, this.fence);
  final auth.UnitAuthSession session;
  final UnitFence fence;

  /// Observation only. This does not issue SQL authority on a naked Database.
  bool get isExecutionActive =>
      identical(auth.UnitAuthSession.current, session) &&
      identical(core.AuthExecutionContext.current, session.execution) &&
      session.execution.identity.handle == fence.handle &&
      session.ticket.dbUuid == fence.dbUuid;
  @override
  Future<bool> valid(DatabaseExecutor tx) async {
    if (!isExecutionActive) return false;
    if (tx is Transaction) {
      final wc = core.AuthWriteContext.current;
      if (wc == null) {
        auth.AuthSqlInvocation.deny(
          const auth.AuthStale('write_context_required'),
        );
      }
      await session.requireInTx(tx, wc);
    }
    return true;
  }
}

final class UnitReconcileTicket implements AuthTicketView {
  UnitReconcileTicket(this.session, this.scopeSnapshot) {
    final s = session.ticket.scope;
    if (scopeSnapshot.owner != session.ticket.ownerId ||
        scopeSnapshot.datasetKey != s['dataset'] ||
        scopeSnapshot.localDatasetId != s['local'] ||
        scopeSnapshot.connectionId != s['connection'] ||
        scopeSnapshot.consentGrantId != s['grant'] ||
        scopeSnapshot.writerEpoch != s['epoch'] ||
        scopeSnapshot.contributorFingerprint != s['fingerprint']) {
      auth.AuthSqlInvocation.deny(
        const auth.AuthStale('scope_snapshot_mismatch'),
      );
    }
  }
  final auth.UnitAuthSession session;
  @override
  final UploadRunSnapshot scopeSnapshot;
  @override
  String get dbUuid => session.ticket.dbUuid;
  @override
  int get authGeneration => session.ticket.authGeneration;
  @override
  String get ownerId => session.ticket.ownerId;
  @override
  String get loginInstance => session.ticket.loginInstance;
}

class UnitReconcileVerifier implements AuthTxVerifier {
  UnitReconcileVerifier(this.ticket);
  final UnitReconcileTicket ticket;
  @override
  Future<void> requireAuthInTx(
    DatabaseExecutor tx,
    AuthTicketView view,
    core.AuthWriteContext wc,
  ) async {
    if (!identical(view, ticket)) {
      auth.AuthSqlInvocation.deny(
        const auth.AuthStale('foreign_reconcile_ticket'),
      );
    }
    await ticket.session.requireInTx(tx, wc);
  }
}

ReconcileScopeCheck unitReconcileScope({
  required auth.UnitAuthSession session,
  required UploadRunSnapshot snapshot,
  required CampaignRunKey key,
  required String leaseToken,
  DateTime Function()? clock,
}) {
  final view = UnitReconcileTicket(session, snapshot);
  return campaignProductScopeFence(
    key: key,
    ticket: view,
    auth: UnitReconcileVerifier(view),
    leaseToken: leaseToken,
    clock: clock,
  );
}
