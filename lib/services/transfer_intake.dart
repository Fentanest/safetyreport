import 'dart:convert';

// optlink-4.9.1 CREATION-SCOPE §6 F6 (D245/D247/D248): runtime decision for shared files that a
// device transfer copied in. T2 judges ONLY from positive evidence; a read failure is never Absent.
//
// This file holds the typed evidence, its strict wire parser and the pure T2 decision. The reads
// themselves are native (app_file_storage `transferEvidence`, with the Kotlin native and OWNER readers
// plugged in at plugin composition) plus the Dart read of the shared catalog prefs keys (D248).

import 'dart:convert' show base64Decode;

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

/// Raw SQLite values read from the same copy as [TransferIncarnation].
class TransferCreationReceipt {
  const TransferCreationReceipt(this.state, this.rows);

  final TransferRead state;
  final List<Object?>? rows;
}

/// D274 B′ (design v4.5 I0-5): raw community rows the native strict copy read hands over, unwrapped to the
/// Dart types sqflite returns (int/String/null/double/Uint8List). Never interpreted here — the Dart readers
/// (`AuthCommitFence.authorityFromRows`, `deletionPendingFromMeta`) are the only interpreters. Never logged
/// (account identifiers inside).
class TransferCommunityRows {
  const TransferCommunityRows._(
    this.state,
    this.authorityTable,
    this.authority,
    this.deletionPending,
    this.creationReceipt,
  );
  const TransferCommunityRows.absent()
    : this._(TransferRead.absent, null, null, null, null);
  const TransferCommunityRows.unreadable()
    : this._(TransferRead.unreadable, null, null, null, null);
  const TransferCommunityRows.present({
    required bool authorityTable,
    required List<Map<String, Object?>> authority,
    required List<Map<String, Object?>> deletionPending,
    List<Object?> creationReceipt = const [],
  }) : this._(
         TransferRead.present,
         authorityTable,
         authority,
         deletionPending,
         creationReceipt,
       );

  final TransferRead state;
  final bool? authorityTable;

  /// Every `auth_authority` row with `id=1` (row count judged by the reader).
  final List<Map<String, Object?>>? authority;

  /// Every meta row whose key starts with `deletion_pending:` (`key`, `value`).
  final List<Map<String, Object?>>? deletionPending;

  /// D274 O3: every `meta.creation_receipt` value (0 rows = no receipt; the row count is judged by Dart).
  final List<Object?>? creationReceipt;

  @override
  String toString() => 'TransferCommunityRows(${state.name})';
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
    this.quarantinePhase,
    this.creationReceipt = const TransferCreationReceipt(
      TransferRead.unreadable,
      null,
    ),
    this.sharedDbIncarnation = const TransferIncarnation(
      TransferRead.absent,
      null,
      'noSharedDb',
    ),
    this.userRestart = TransferQuarantineState.none,
    this.userRestartId,
    this.communityRows = const TransferCommunityRows.absent(),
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
  final TransferRead personalAccountChange;
  final TransferQuarantineState quarantine;
  final String? quarantineId;

  /// For an in-progress quarantine: `moving` (files may still move) or `keysRecorded` (only key reset left).
  final String? quarantinePhase;
  final TransferIncarnation sharedDbIncarnation;

  /// D274 (design v4.5 I0-5): the user-confirmed restart quarantine on disk. `complete` = this installation's
  /// own history (§2.6): T2(a) is false.
  final TransferQuarantineState userRestart;
  final String? userRestartId;

  /// D274 B′: raw community rows from the same native copy as [sharedDbIncarnation].
  final TransferCommunityRows communityRows;

  final TransferCreationReceipt creationReceipt;

  static const wireVersion = 3;

  /// Strict parse of the native `transferEvidence` reply (version 3). Any missing/extra key, unknown
  /// value or a shared file list different from [expectedSharedFiles] returns null: the caller treats
  /// null as unreadable (never Absent, never T). D274 O3: [cRowMismatch] is
  /// computed by Dart (the native reply no longer carries it). The T4 rows are not part of the evidence at all
  /// (contract E9-2): Dart reads them with its own personal readers where they are judged (the restart step); see [communityRowsOf].
  static TransferEvidence? fromWire(
    Object? wire, {
    required List<String> expectedSharedFiles,
    required TransferRead sharedPrefsKeys,
  }) {
    try {
      return _parse(wire, expectedSharedFiles, sharedPrefsKeys);
    } on FormatException {
      return null;
    }
  }

  /// The community rows of a reply alone (for the Dart C-row computation before the full parse). A malformed
  /// reply gives unreadable rows (the full parse then rejects the reply as a whole).
  static TransferCommunityRows communityRowsOf(Object? wire) {
    try {
      if (wire is! Map) throw const FormatException('wire');
      return _communityRows(wire['communityRows']);
    } on FormatException {
      return const TransferCommunityRows.unreadable();
    }
  }

  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
  );

  static Map<String, Object?> _object(Object? value, Set<String> keys) {
    if (value is! Map) throw const FormatException('not an object');
    if (value.length != keys.length || !keys.every(value.containsKey)) {
      throw const FormatException('key set');
    }
    return Map<String, Object?>.from(value);
  }

  static T _enum<T extends Enum>(List<T> values, Object? wire) {
    for (final v in values) {
      if (v.name == wire) return v;
    }
    throw const FormatException('unknown value');
  }

  static TransferEvidence _parse(
    Object? wire,
    List<String> expectedFiles,
    TransferRead keys,
  ) {
    final top = _object(wire, const {
      'version',
      'sharedFiles',
      'decisive',
      'ledger',
      'creationReceipt',
      'quarantine',
      'sharedDbIncarnation',
      'userRestart',
      'communityRows',
    });
    if (top['version'] is! int || top['version'] != wireVersion) {
      throw const FormatException('version');
    }
    final files = _object(top['sharedFiles'], expectedFiles.toSet());
    final shared = <String, TransferRead>{};
    for (final name in expectedFiles) {
      final file = _object(files[name], const {'state', 'bytes'});
      final state = _enum(TransferRead.values, file['state']);
      final bytes = file['bytes'];
      final ok = switch (state) {
        TransferRead.present => bytes is int && bytes >= 0,
        TransferRead.absent || TransferRead.unreadable => bytes == null,
      };
      if (!ok) throw const FormatException('bytes');
      shared[name] = state;
    }
    final decisive = _object(top['decisive'], const {
      'nativeControlFamily',
      'ownerCreationRecord',
      'attestationSequence',
      'nativeWorkState',
    });
    final quarantine = _object(top['quarantine'], const {
      'state',
      'id',
      'phase',
    });
    final qState = _enum(TransferQuarantineState.values, quarantine['state']);
    final qId = quarantine['id'];
    final qPhase = quarantine['phase'];
    final qOk = switch (qState) {
      TransferQuarantineState.none => qId == null && qPhase == null,
      TransferQuarantineState.complete =>
        qId is String && _uuidLike(qId) && qPhase == null,
      TransferQuarantineState.inProgress =>
        qId is String &&
            _uuidLike(qId) &&
            (qPhase == 'moving' || qPhase == 'keysRecorded'),
    };
    if (!qOk) throw const FormatException('quarantine id');
    final inc = _object(top['sharedDbIncarnation'], const {
      'state',
      'value',
      'reason',
    });
    final incState = _enum(TransferRead.values, inc['state']);
    final incValue = inc['value'];
    final incReason = inc['reason'];
    final incOk = switch ((incState, incReason)) {
      (TransferRead.present, 'read') =>
        incValue is String && _uuid.hasMatch(incValue),
      (TransferRead.absent, 'read' || 'noSharedDb') => incValue == null,
      (TransferRead.unreadable, 'read') => incValue == null,
      _ => false,
    };
    if (!incOk) throw const FormatException('incarnation');
    final restart = _object(top['userRestart'], const {'state', 'id'});
    final rState = _enum(TransferQuarantineState.values, restart['state']);
    final rId = restart['id'];
    if (!(rState == TransferQuarantineState.none
        ? rId == null
        : rId is String && _uuidLike(rId))) {
      throw const FormatException('userRestart');
    }
    final rows = _communityRows(top['communityRows']);
    // design v4.5a: communityRows has its own read state. Only "no community.db" is shared: rows `absent`
    // exactly when the incarnation reply says `noSharedDb` (a DB without a db_incarnation row is incarnation
    // `absent`/`read` but rows `present`).
    if ((rows.state == TransferRead.absent) != (incReason == 'noSharedDb')) {
      throw const FormatException('communityRows');
    }
    return TransferEvidence(
      sharedFiles: shared,
      sharedPrefsKeys: keys,
      nativeControlFamily: _enum(
        TransferRead.values,
        decisive['nativeControlFamily'],
      ),
      ownerCreationRecord: _enum(
        TransferRead.values,
        decisive['ownerCreationRecord'],
      ),
      attestationSequence: _enum(
        TransferRead.values,
        decisive['attestationSequence'],
      ),
      nativeWorkState: _enum(TransferRead.values, decisive['nativeWorkState']),
      ledger: _enum(TransferLedger.values, top['ledger']),
      cRowMismatch: TransferRead.unreadable,
      personalAccountChange: TransferRead.unreadable,
      creationReceipt: _receipt(top['creationReceipt']),
      quarantine: qState,
      quarantineId: qId as String?,
      quarantinePhase: qPhase as String?,
      sharedDbIncarnation: TransferIncarnation(
        incState,
        incValue as String?,
        incReason as String,
      ),
      userRestart: rState,
      userRestartId: rId as String?,
      communityRows: rows,
    );
  }

  static TransferCreationReceipt _receipt(Object? raw) {
    final value = _object(raw, const {'state', 'rows'});
    final state = _enum(TransferRead.values, value['state']);
    final rows = value['rows'];
    if (state == TransferRead.present && rows is List) {
      return TransferCreationReceipt(
        state,
        List<Object?>.unmodifiable(rows.map(_unwrap)),
      );
    }
    if (state != TransferRead.present && rows == null) {
      return TransferCreationReceipt(state, null);
    }
    throw const FormatException('creationReceipt');
  }

  static TransferCommunityRows _communityRows(Object? wire) {
    final m = _object(wire, const {
      'state',
      'authorityTable',
      'authority',
      'deletionPending',
      'creationReceipt',
    });
    final state = _enum(TransferRead.values, m['state']);
    if (state != TransferRead.present) {
      if (m['authorityTable'] != null ||
          m['authority'] != null ||
          m['deletionPending'] != null ||
          m['creationReceipt'] != null) {
        throw const FormatException('communityRows');
      }
      return state == TransferRead.absent
          ? const TransferCommunityRows.absent()
          : const TransferCommunityRows.unreadable();
    }
    final table = m['authorityTable'];
    final authority = m['authority'];
    final deletion = m['deletionPending'];
    final receipt = m['creationReceipt'];
    if (table is! bool ||
        authority is! List ||
        deletion is! List ||
        receipt is! List) {
      throw const FormatException('communityRows');
    }
    Map<String, Object?> row(Object? raw) {
      if (raw is! Map || raw.isEmpty) throw const FormatException('row');
      final out = <String, Object?>{};
      for (final e in raw.entries) {
        final k = e.key;
        if (k is! String || k.isEmpty) throw const FormatException('column');
        out[k] = _unwrap(e.value);
      }
      return out;
    }

    Map<String, Object?> metaRow(Object? raw) {
      if (raw is! Map ||
          raw.length != 2 ||
          raw['key'] is! String ||
          !raw.containsKey('value')) {
        throw const FormatException('meta row');
      }
      return {'key': raw['key'], 'value': _unwrap(raw['value'])};
    }

    return TransferCommunityRows.present(
      authorityTable: table,
      authority: [for (final r in authority) row(r)],
      deletionPending: [for (final r in deletion) metaRow(r)],
      creationReceipt: [for (final r in receipt) _unwrap(r)],
    );
  }

  /// The typed value envelope `{"t","v"}` → the Dart type sqflite returns for that SQLite storage class.
  static Object? _unwrap(Object? envelope) {
    final e = _object(envelope, const {'t', 'v'});
    final v = e['v'];
    switch (e['t']) {
      case 'int' when v is int:
        return v;
      case 'text' when v is String:
        return v;
      case 'null' when v == null:
        return null;
      case 'real' when v is num:
        return v.toDouble();
      case 'blob' when v is String:
        try {
          return base64Decode(v);
        } on FormatException {
          throw const FormatException('blob');
        }
    }
    throw const FormatException('envelope');
  }

  TransferEvidence withOwnerFacts({
    required TransferRead cRowMismatch,
    required TransferRead personalAccountChange,
  }) => TransferEvidence(
    sharedFiles: sharedFiles,
    sharedPrefsKeys: sharedPrefsKeys,
    nativeControlFamily: nativeControlFamily,
    ownerCreationRecord: ownerCreationRecord,
    attestationSequence: attestationSequence,
    nativeWorkState: nativeWorkState,
    ledger: ledger,
    cRowMismatch: cRowMismatch,
    personalAccountChange: personalAccountChange,
    quarantine: quarantine,
    quarantineId: quarantineId,
    quarantinePhase: quarantinePhase,
    sharedDbIncarnation: sharedDbIncarnation,
    creationReceipt: creationReceipt,
    userRestart: userRestart,
    userRestartId: userRestartId,
    communityRows: communityRows,
  );

  /// Quarantine ids are native-minted UUIDs; tests use short fixed ids, so only shape is checked here.
  static bool _uuidLike(String id) =>
      id.isNotEmpty && !id.contains('/') && !id.contains('..');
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
  // CS29: an unfinished quarantine is continued as the same quarantine (manifest first, no second genesis).
  if (e.quarantine == TransferQuarantineState.inProgress) {
    return TransferResume(e.quarantineId!);
  }
  final files = e.sharedFiles.values;
  if (files.contains(TransferRead.unreadable)) {
    return const TransferUnresolved('shared file read failed');
  }
  final fileContent = files.contains(TransferRead.present);
  final decisive = [
    e.nativeControlFamily,
    e.ownerCreationRecord,
    e.attestationSequence,
    e.nativeWorkState,
  ];
  // T2(a): true only when every decisive store was positively read Absent; null = undecidable.
  // D274 §2.6: a complete user-confirmed restart quarantine is this installation's own history, never a
  // transferred-in one (the shared prefs keys that reappear before the new genesis are not copied content).
  final bool? a =
      decisive.contains(TransferRead.present) ||
          e.userRestart == TransferQuarantineState.complete
      ? false
      : decisive.contains(TransferRead.unreadable)
      ? null
      : true;
  if (a == true) {
    if (e.sharedPrefsKeys == TransferRead.unreadable) {
      return const TransferUnresolved('shared prefs keys read failed');
    }
    if (fileContent) {
      return TransferredIn(
        TransferRoute.decisiveAbsent,
        TransferContent.sharedFiles,
        e.personalAccountChange,
      );
    }
    if (e.sharedPrefsKeys == TransferRead.present) {
      // D248: the transferred FlutterSharedPreferences carries the shared catalog keys only.
      return TransferredIn(
        TransferRoute.decisiveAbsent,
        TransferContent.sharedPrefsKeysOnly,
        e.personalAccountChange,
      );
    }
    return const NotTransferred('no shared content');
  }
  // Without a positive T2(a), prefs keys alone are never content (same-phone stores exist or are unknown).
  if (!fileContent) {
    // Keys would count only under a positive T2(a); with T2(a) undecidable they cannot be called absent.
    if (a == null && e.sharedPrefsKeys != TransferRead.absent) {
      return const TransferUnresolved(
        'decisive read failed with shared prefs keys present',
      );
    }
    return const NotTransferred('no shared files');
  }
  // T2(b): C row proven + never-bound ledger with no pending/in-flight op.
  final bool? b = switch ((e.cRowMismatch, e.ledger)) {
    (TransferRead.present, TransferLedger.neverBound) => true,
    (TransferRead.absent, _) => false,
    (_, TransferLedger.bound || TransferLedger.pending) => false,
    _ => null,
  };
  if (b == true) {
    return TransferredIn(
      TransferRoute.cRowNeverBound,
      TransferContent.sharedFiles,
        e.personalAccountChange,
    );
  }
  if (a == null || b == null) {
    return const TransferUnresolved('decisive or C-row read failed');
  }
  return const NotTransferred('positive original evidence present');
}
