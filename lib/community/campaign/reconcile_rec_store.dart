// M1d reconcile 영속 행 (설계 v4 §3.1 + addendum v2).
//
// 신규 표 1개(`campaign_reconcile_rec`)만 쓰고 M1c/M1c-A 표는 건드리지 않는다.
// 모든 메서드는 호출자가 준 [DatabaseExecutor] 위에서만 동작한다(바깥
// Database를 다시 부르면 sqflite가 교착). 상태 변경은 호출자의 tx 안에서 한다.
//
// 키 범위: run 단위·전역 행은 attempt_seq=0, run_key는 run 또는 `*gc`.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import 'reconcile_constants.dart';
import 'reconcile_model.dart';

const _table = 'campaign_reconcile_rec';
const recGlobalRun = '*gc';

const _recSchema = '''
CREATE TABLE IF NOT EXISTS $_table(
  run_key TEXT NOT NULL,
  attempt_seq INTEGER NOT NULL,
  rec_key TEXT NOT NULL,
  value_json TEXT NOT NULL,
  updated_ms INTEGER NOT NULL,
  PRIMARY KEY(run_key, attempt_seq, rec_key)
)''';

/// K 행의 불변 필드(write-ahead 때 확정). 투영 해시는 이 필드와 비-K 행만 본다.
const kTransitionalFields = {'phase', 'phase_ms', 'phase_digest'};

class RecStore {
  RecStore(this.ex);
  final DatabaseExecutor ex;

  static Future<void> init(DatabaseExecutor ex) => ex.execute(_recSchema);

  static String reqKey(String rid) => 'req:$rid';
  static String lateKey(String rid) => 'late:$rid';

  Future<Map<String, Object?>?> get(String run, int attempt, String key) async {
    final rows = await ex.query(
      _table,
      columns: ['value_json'],
      where: 'run_key=? AND attempt_seq=? AND rec_key=?',
      whereArgs: [run, attempt, key],
    );
    if (rows.isEmpty) return null;
    return (jsonDecode(rows.single['value_json'] as String) as Map)
        .cast<String, Object?>();
  }

  Future<void> put(
    String run,
    int attempt,
    String key,
    Map<String, Object?> value,
    DateTime now,
  ) async {
    await ex.insert(
      _table,
      {
        'run_key': run,
        'attempt_seq': attempt,
        'rec_key': key,
        'value_json': jsonEncode(value),
        'updated_ms': now.toUtc().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// 없을 때만 쓴다(first-wins). 썼으면 true.
  Future<bool> putIfAbsent(
    String run,
    int attempt,
    String key,
    Map<String, Object?> value,
    DateTime now,
  ) async {
    final id = await ex.insert(
      _table,
      {
        'run_key': run,
        'attempt_seq': attempt,
        'rec_key': key,
        'value_json': jsonEncode(value),
        'updated_ms': now.toUtc().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
    return id > 0;
  }

  Future<List<String>> keys(String run, int attempt, [String prefix = '']) async {
    final rows = await ex.query(
      _table,
      columns: ['rec_key'],
      where: 'run_key=? AND attempt_seq=? AND substr(rec_key,1,?)=?',
      whereArgs: [run, attempt, prefix.length, prefix],
      orderBy: 'rec_key',
    );
    return [for (final r in rows) r['rec_key'] as String];
  }

  // ---- K (요청 행): append-only + 단조 phase ---------------------------------

  Future<KRecord?> readRequest(String run, int attempt, String rid) async {
    final v = await get(run, attempt, reqKey(rid));
    return v == null ? null : KRecord.fromJson(v);
  }

  /// 새 K를 삽입한다(append-only). 같은 rid가 이미 있으면 false.
  Future<bool> insertRequest(KRecord k, DateTime now) =>
      putIfAbsent(k.runKey, k.attemptSeq, reqKey(k.requestId), k.toJson(), now);

  Future<String?> currentRequestId(String run, int attempt) async =>
      (await get(run, attempt, 'req_cur'))?['rid'] as String?;

  Future<void> setCurrentRequest(
          String run, int attempt, String? rid, DateTime now) =>
      put(run, attempt, 'req_cur', {'rid': rid}, now);

  /// 단조 전이. 허용되지 않은 전이/없는 행은 false (쓰기 0).
  Future<bool> transition(
    String run,
    int attempt,
    String rid,
    KPhase to,
    DateTime now, {
    String? digest,
    Set<KPhase>? onlyFrom,
  }) async {
    final k = await readRequest(run, attempt, rid);
    if (k == null) return false;
    if (onlyFrom != null && !onlyFrom.contains(k.phase)) return false;
    if (!kPhaseTransitionAllowed(k.phase, to)) return false;
    final next = k.copyPhase(
      to,
      now,
      digest: k.phaseDigest ?? digest,
    );
    await put(run, attempt, reqKey(rid), next.toJson(), now);
    return true;
  }

  /// 같은 attempt와 이전 attempt들의 열린 K를 `abandoned`로 닫는다 (V2-1.4).
  Future<int> abandonOpenRequests(
    String run,
    int upToAttempt,
    DateTime now,
  ) async {
    var n = 0;
    for (var a = 1; a <= upToAttempt; a++) {
      for (final key in await keys(run, a, 'req:')) {
        final rid = key.substring(4);
        if (await transition(run, a, rid, KPhase.abandoned, now,
            onlyFrom: {KPhase.prepared, KPhase.sent})) {
          n++;
        }
      }
    }
    return n;
  }

  /// late 요약은 first-wins (같은 rid의 두 번째는 no-op).
  Future<bool> addLate(String run, int attempt, String rid,
      Map<String, Object?> summary, DateTime now) {
    // 상한(2KiB)을 넘는 요약은 저장하지 않고 bounded 진단으로 대체한다.
    var value = summary;
    if (utf8.encode(jsonEncode(summary)).length > reconcileLateMaxBytes) {
      value = {'oversize': true, 'digest': summary['digest']};
    }
    return putIfAbsent(run, attempt, lateKey(rid), value, now);
  }

  // ---- 불변 투영 witness ------------------------------------------------------

  /// attempt 이름공간의 행 해시 투영. K의 단조 전이 필드와 `req_cur`는 제외한다.
  /// 이 해시는 "허용 전이 외 변화 없음"을 검사하는 witness의 입력이다.
  Future<Map<String, String>> projection(String run, int attempt) async {
    final rows = await ex.query(
      _table,
      where: 'run_key=? AND attempt_seq=?',
      whereArgs: [run, attempt],
      orderBy: 'rec_key',
    );
    final out = <String, String>{};
    for (final r in rows) {
      final key = r['rec_key'] as String;
      if (key == 'req_cur') continue;
      var v = (jsonDecode(r['value_json'] as String) as Map)
          .cast<String, Object?>();
      if (key.startsWith('req:')) {
        v = {
          for (final e in v.entries)
            if (!kTransitionalFields.contains(e.key)) e.key: e.value,
        };
      }
      out[key] = sha256.convert(utf8.encode(jsonEncode(_sorted(v)))).toString();
    }
    return out;
  }

  static Object? _sorted(Object? v) {
    if (v is Map) {
      final keys = v.keys.map((e) => '$e').toList()..sort();
      return {for (final k in keys) k: _sorted(v[k])};
    }
    if (v is List) return [for (final e in v) _sorted(e)];
    return v;
  }

  // ---- gc_state (전역) --------------------------------------------------------

  Future<GcState> readGc() async {
    final v = await get(recGlobalRun, 0, 'gc_state');
    return v == null ? GcState.initial() : GcState.fromJson(v);
  }

  Future<void> writeGc(GcState s, DateTime now) =>
      put(recGlobalRun, 0, 'gc_state', s.toJson(), now);

  /// 신호: `req_gen+1`, `next_ms<=now` (terminal/경보/외부 반입의 같은 tx).
  Future<void> signalGc(DateTime now) async {
    final s = await readGc();
    await writeGc(
        GcState(
          reqGen: s.reqGen + 1,
          evalGen: s.evalGen,
          nextMs: s.nextMs == null
              ? now.toUtc().millisecondsSinceEpoch
              : (s.nextMs! < now.toUtc().millisecondsSinceEpoch
                  ? s.nextMs!
                  : now.toUtc().millisecondsSinceEpoch),
        ),
        now);
  }

  /// 미래 due 저장 CAS: `req_gen == g0`일 때만 쓴다. 성공 true.
  Future<bool> casGcDue(int g0, int nextMs, DateTime now) async {
    final s = await readGc();
    if (s.reqGen != g0) return false;
    await writeGc(GcState(reqGen: s.reqGen, evalGen: g0, nextMs: nextMs), now);
    return true;
  }
}

class GcState {
  GcState({required this.reqGen, required this.evalGen, required this.nextMs});
  factory GcState.initial() => GcState(reqGen: 0, evalGen: 0, nextMs: null);
  factory GcState.fromJson(Map<String, Object?> j) => GcState(
        reqGen: (j['req_gen'] as num).toInt(),
        evalGen: (j['eval_gen'] as num).toInt(),
        nextMs: (j['next_ms'] as num?)?.toInt(),
      );
  final int reqGen;
  final int evalGen;
  final int? nextMs;
  Map<String, Object?> toJson() =>
      {'req_gen': reqGen, 'eval_gen': evalGen, 'next_ms': nextMs};
}

/// 요청 행 K. 불변 필드 + 단조 전이 필드 (addendum v2 V2-1.1).
class KRecord {
  KRecord({
    required this.runKey,
    required this.attemptSeq,
    required this.requestId,
    required this.sequence,
    required this.sessionId,
    required this.cursor,
    required this.manifestVersion,
    required this.fixDigest,
    required this.runId,
    required this.canonicalBody,
    required this.bodyDigest,
    required this.createdMs,
    required this.phase,
    required this.phaseMs,
    this.phaseDigest,
    this.travId,
    this.deviceOnly = false,
  });

  factory KRecord.fromJson(Map<String, Object?> j) => KRecord(
        runKey: j['run_key'] as String,
        attemptSeq: (j['attempt_seq'] as num).toInt(),
        requestId: j['request_id'] as String,
        sequence: (j['sequence'] as num).toInt(),
        sessionId: j['session_id'] as String?,
        cursor: j['cursor'] as String?,
        manifestVersion: j['manifest_version'] as String,
        fixDigest: j['fix_digest'] as String,
        runId: j['run_id'] as String,
        canonicalBody:
            (j['canonical_body'] as Map).cast<String, Object?>(),
        bodyDigest: j['body_digest'] as String,
        createdMs: (j['created_ms'] as num).toInt(),
        phase: KPhase.parse(j['phase'] as String),
        phaseMs: (j['phase_ms'] as num).toInt(),
        phaseDigest: j['phase_digest'] as String?,
        travId: j['trav_id'] as String?,
        deviceOnly: j['device_only'] == true,
      );

  final String runKey;
  final int attemptSeq;
  final String requestId;
  final int sequence;
  final String? sessionId;
  final String? cursor;
  final String manifestVersion;
  final String fixDigest;
  final String runId;
  final Map<String, Object?> canonicalBody;
  final String bodyDigest;
  final int createdMs;
  final String? travId;
  final bool deviceOnly;
  final KPhase phase;
  final int phaseMs;
  final String? phaseDigest;

  KRecord copyPhase(KPhase to, DateTime now, {String? digest}) => KRecord(
        runKey: runKey,
        attemptSeq: attemptSeq,
        requestId: requestId,
        sequence: sequence,
        sessionId: sessionId,
        cursor: cursor,
        manifestVersion: manifestVersion,
        fixDigest: fixDigest,
        runId: runId,
        canonicalBody: canonicalBody,
        bodyDigest: bodyDigest,
        createdMs: createdMs,
        phase: to,
        phaseMs: now.toUtc().millisecondsSinceEpoch,
        phaseDigest: digest,
        travId: travId,
        deviceOnly: deviceOnly,
      );

  Map<String, Object?> toJson() => {
        'run_key': runKey,
        'attempt_seq': attemptSeq,
        'request_id': requestId,
        'sequence': sequence,
        'session_id': sessionId,
        'cursor': cursor,
        'manifest_version': manifestVersion,
        'fix_digest': fixDigest,
        'run_id': runId,
        'canonical_body': canonicalBody,
        'body_digest': bodyDigest,
        'created_ms': createdMs,
        'trav_id': travId,
        'device_only': deviceOnly,
        'phase': phase.wire,
        'phase_ms': phaseMs,
        'phase_digest': phaseDigest,
      };
}
