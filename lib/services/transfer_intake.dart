// optlink-4.9.1 CREATION-SCOPE §6 F6 (D245/D247/D248): runtime decision for shared files that a
// device transfer copied in. T2 judges ONLY from positive evidence; a read failure is never Absent.
//
// This file holds the typed evidence, its strict wire parser and the pure T2 decision. The reads
// themselves are native (app_file_storage `transferEvidence`, with the Kotlin native and OWNER readers
// plugged in at plugin composition) plus the Dart read of the shared catalog prefs keys (D248).

/// One strict read. `unreadable` covers read failure, partial/unsupported content and missing readers.
enum TransferRead { absent, present, unreadable }

/// Native control ledger as T2(b) needs it. A successfully-read absent ledger is `neverBound`.
enum TransferLedger { neverBound, bound, pending, unreadable }

enum TransferQuarantineState { none, inProgress, complete }

/// The copied community.db `meta.db_incarnation`, read strictly by native from a temporary copy
/// (never from the original or quarantined bytes). Carried into the quarantine manifest for the
/// D246 lineage check (§5.2(3)). `absent` with reason `noSharedDb` = no copied community.db.
class TransferIncarnation {
  const TransferIncarnation(this.state, this.value, this.reason);
  final TransferRead state;
  final String? value;
  final String reason; // 'read' | 'noSharedDb'
}

/// T2(a) = the decisive set (non-transferable stores only, D247) was all read Absent;
/// T2(b) = C row (installation/target/op mismatch) with a never-bound ledger and no pending op.
enum TransferRoute { decisiveAbsent, cRowNeverBound }

/// What the transferred shared content was: shared files, or (D248) only the shared catalog prefs keys.
enum TransferContent { sharedFiles, sharedPrefsKeysOnly }

class TransferEvidence {
  const TransferEvidence({
    required this.sharedFiles,
    required this.sharedPrefsKeys,
    required this.nativeControlFamily,
    required this.ownerCreationRecord,
    required this.attestationSequence,
    required this.nativeWorkState,
    required this.ledger,
    required this.cRowMismatch,
    required this.personalAccountChange,
    required this.quarantine,
    this.quarantineId,
    this.sharedDbIncarnation = const TransferIncarnation(
      TransferRead.absent,
      null,
      'noSharedDb',
    ),
  });

  /// T1 shared family (generated list), each file read by native.
  final Map<String, TransferRead> sharedFiles;

  /// D248: the shared catalog prefs keys in the transferred FlutterSharedPreferences (Dart read).
  final TransferRead sharedPrefsKeys;
  final TransferRead nativeControlFamily;
  final TransferRead ownerCreationRecord;
  final TransferRead attestationSequence;
  final TransferRead nativeWorkState;
  final TransferLedger ledger;

  /// present = installation/managed target/op mismatch positively proven (OWNER).
  final TransferRead cRowMismatch;

  /// T4: personal account-change rows at T2; handed to OWNER, never reset here.
  final TransferRead personalAccountChange;
  final TransferQuarantineState quarantine;
  final String? quarantineId;
  final TransferIncarnation sharedDbIncarnation;

  static const wireVersion = 1;

  /// Strict parse of the native `transferEvidence` reply (version 1). Any missing/extra key, unknown
  /// value or a shared file list different from [expectedSharedFiles] returns null: the caller treats
  /// null as unreadable (never Absent, never T).
  static TransferEvidence? fromWire(
    Object? wire, {
    required List<String> expectedSharedFiles,
    required TransferRead sharedPrefsKeys,
  }) {
    throw UnimplementedError();
  }
}

sealed class TransferDecision {
  const TransferDecision();
}

/// A quarantine manifest exists and is not complete: continue that same quarantine (no second genesis).
class TransferResume extends TransferDecision {
  const TransferResume(this.quarantineId);
  final String quarantineId;
}

class TransferredIn extends TransferDecision {
  const TransferredIn(this.route, this.content, this.personalAccountChange);
  final TransferRoute route;
  final TransferContent content;
  final TransferRead personalAccountChange;
}

/// Not transferred-in: continue to D228/F3/D244/D246 and the ordinary rows.
class NotTransferred extends TransferDecision {
  const NotTransferred(this.reason);
  final String reason;
}

/// A required read failed: never T, never Absent; the existing Fault/recovery rows apply.
class TransferUnresolved extends TransferDecision {
  const TransferUnresolved(this.reason);
  final String reason;
}

TransferDecision decideTransfer(TransferEvidence e) {
  throw UnimplementedError();
}
