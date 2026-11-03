/// M1e copy disposition is an additional M1d D7 condition. The GC supplies its
/// current deletion transaction; this adapter neither opens a connection nor
/// substitutes for C0~C4/D3~D6 or changes the immutable resolution proof.
library;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import '../campaign/reconcile_gc_rules.dart' show isHex64, isUuid4;
import '../v3/persistence.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart' as core;
import '../auth/product_auth_fence.dart' show authorizedV3State;
import 'package:sqflite/sqflite.dart' show Transaction;
import 'challenge_disposition.dart';

Future<bool> m1eChdispGateForGc(
  DatabaseExecutor tx,
  String scope,
  String eventId,
) async {
  if (!isHex64(scope) || !isUuid4(eventId)) return Future.value(false);
  final session = auth.UnitAuthSession.current;
  if (session != null) {
    final wc = core.AuthWriteContext.current;
    if (tx is! Transaction || wc == null) {
      auth.AuthSqlInvocation.deny(const auth.AuthStale('gc_write_required'));
    }
    final state = await authorizedV3State(
      tx: tx,
      writeContext: wc,
      ticket: session.ticket,
      scope: scope,
    );
    return const StoredChdispGate().qackDisposed(state, eventId);
  }
  return const StoredChdispGate().qackDisposed(SqlV3State(tx, scope), eventId);
}
