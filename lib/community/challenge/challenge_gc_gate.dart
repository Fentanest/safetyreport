/// Connection of M1e's `chdisp:qack:<K>` record to M1d's GC (design I-E11/I-E19).
///
/// M1d's `ReconcileGc` accepts an optional gate with the shape
/// `Future<bool> Function(DatabaseExecutor tx, String scope, String eventId)`
/// and calls it **inside** the deletion transaction as an *additional*
/// necessary condition (M1d's own evidence conditions still apply). This
/// function has exactly that shape and reads the disposition through the same
/// transaction executor. Pass it as `ReconcileGc(chdispGate: m1eChdispGateForGc)`.
///
/// It deliberately imports nothing from the reconcile package, so the two
/// branches stay independent: only the call shape is shared.
library;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../v3/persistence.dart';
import 'challenge_disposition.dart';

Future<bool> m1eChdispGateForGc(
  DatabaseExecutor tx,
  String scope,
  String eventId,
) => const StoredChdispGate().qackDisposed(SqlV3State(tx, scope), eventId);
