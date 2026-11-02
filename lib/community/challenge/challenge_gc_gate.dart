/// M1e copy disposition is an additional M1d D7 condition. The GC supplies its
/// current deletion transaction; this adapter neither opens a connection nor
/// substitutes for C0~C4/D3~D6 or changes the immutable resolution proof.
library;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import '../campaign/reconcile_gc_rules.dart' show isHex64, isUuid4;
import '../v3/persistence.dart';
import 'challenge_disposition.dart';

Future<bool> m1eChdispGateForGc(
  DatabaseExecutor tx,
  String scope,
  String eventId,
) {
  if (!isHex64(scope) || !isUuid4(eventId)) return Future.value(false);
  return const StoredChdispGate().qackDisposed(SqlV3State(tx, scope), eventId);
}
