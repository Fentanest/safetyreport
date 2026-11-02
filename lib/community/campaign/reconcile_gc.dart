// M1d D32 격리 총량 경보와 GC (설계 v1 §5, v2 §E·§F, addendum v2 V2-4).
//
// 원칙
// - 삭제 근거는 전용 해결 기록 `gcres:<K>`뿐이다. settlement·qack·repair는 근거가 아니다.
// - 삭제 단위는 격리 event K 하나 = tx 하나. `qevidence:<K>`를 **먼저** insert하고
//   `qack:<K>`·`qbatch:<K>`를 지운다. marker·qguard·qintent·repair·gcres·qevidence는
//   지우지 않는다(I1/I3).
// - 자동 나이·용량 기반 삭제 0. 해결 증거 + 14일 + reopen 1회 이상이 모두 필요하다.
// - due는 `gc_state{req_gen, eval_gen, next_ms}`; 미래 due 저장은 `req_gen==g0` CAS
//   (신호가 앞당긴 값을 옛 관측이 덮지 못한다).
// - M1e `chdisp` 요구(I-E11)는 [ChdispGate] 주입점. 기본은 비활성(M1e가 켠다).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../v3/persistence.dart'
    show SqlV3State, V3State, v3QuarantineAdmission, v3StateScope;
import '../v3/wire.dart' show v3Hash, v3SourceKey;
import 'campaign_store.dart';
import 'manifest.dart';
import 'reconcile_cert.dart';
import 'reconcile_constants.dart';
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';

const _state = 'v3_client_state';

/// 정확한 content 튜플 (owner/scope 밖의 4개 필드 + 키).
class GcTuple {
  const GcTuple(this.sourceReportKey, this.contentRevision, this.raw, this.supp);
  final String sourceReportKey;
  final int contentRevision;
  final String? raw;
  final String? supp;
  String get digest => sha256
      .convert(utf8.encode(jsonEncode([sourceReportKey, contentRevision, raw, supp])))
      .toString();
  @override
  bool operator ==(Object other) => other is GcTuple && other.digest == digest;
  @override
  int get hashCode => digest.hashCode;
}

/// 저장된 qbatch 본문에서 K의 정확한 튜플을 재계산한다(요약을 믿지 않음).
GcTuple? defaultTupleOf(Map<String, Object?> qbatch) {
  final events = qbatch['events'];
  if (events is! List || events.length != 1 || events.single is! Map) return null;
  final e = (events.single as Map).cast<String, Object?>();
  final id = e['source_report_id'];
  final rev = e['source_revision'];
  final raw = (e['raw'] as Map?)?['sha256'];
  if (id is! String || rev is! int) return null;
  return GcTuple(v3SourceKey(id), rev, raw as String?, e['supplement_sha256'] as String?);
}

/// 해결 증거 (GR-C | GR-N). 재검증 가능한 압축 참조만 담는다.
class GcEvidence {
  const GcEvidence(this.type, this.ref);
  final String type; // 'GR-C' | 'GR-N'
  final Map<String, Object?> ref;
}

/// GR-N 같은 외부 증거(M1c receipt 등)를 주입한다. tx 안에서 다시 호출된다.
abstract interface class GcNormalEvidence {
  Future<GcEvidence?> verify(
      DatabaseExecutor tx, String scope, String eventId, GcTuple tuple);
}

/// M1e `chdisp:qack:<K>` 추가 필요 조건 (I-E11). 기본 비활성.
typedef ChdispGate = Future<bool> Function(
    DatabaseExecutor tx, String scope, String eventId);

class _GcFenceClosed implements Exception {
  const _GcFenceClosed();
}

class GcResult {
  const GcResult({
    required this.deleted,
    required this.bytes,
    required this.remaining,
    required this.next,
    this.recorded = 0,
  });
  final int deleted;
  final int bytes;
  final bool remaining;
  final Due next;
  final int recorded;
}

class QuarantineQuota {
  const QuarantineQuota({
    required this.bytes,
    required this.events,
    required this.softExceeded,
    required this.hardExceeded,
    required this.worstScope,
  });
  final int bytes;
  final int events;
  final bool softExceeded;
  final bool hardExceeded;
  final String? worstScope;
}

class ReconcileGc {
  ReconcileGc({
    required this.store,
    this.normalEvidence,
    GcTuple? Function(Map<String, Object?> qbatch)? tupleOf,
    this.chdispGate,
    DateTime Function()? clock,
    this.minAge = gcMinAge,
    this.testBeforeCommit,
  })  : tupleOf = tupleOf ?? defaultTupleOf,
        _clock = clock ?? DateTime.now;

  final CampaignStore store;
  final GcNormalEvidence? normalEvidence;
  final GcTuple? Function(Map<String, Object?>) tupleOf;
  final ChdispGate? chdispGate;
  final DateTime Function() _clock;
  final Duration minAge;

  /// 시험 전용 seam: 사건 tx의 쓰기를 마친 직후 commit 직전에 호출(프로세스 kill probe).
  final void Function()? testBeforeCommit;

  // ---- 총량 측정 (raw 복사 0: SQLite length() 합) ---------------------------------

  Future<Map<String, ({int bytes, int events})>> measure(DatabaseExecutor ex) async {
    final rows = await ex.rawQuery(
      "SELECT scope, "
      "SUM(CASE WHEN substr(key,1,7)='qbatch:' OR substr(key,1,5)='qack:' THEN length(CAST(value AS BLOB)) ELSE 0 END) b, "
      "SUM(CASE WHEN substr(key,1,7)='qbatch:' THEN 1 ELSE 0 END) n "
      "FROM $_state GROUP BY scope",
    );
    return {
      for (final r in rows)
        r['scope'] as String: (
          bytes: (r['b'] as num?)?.toInt() ?? 0,
          events: (r['n'] as num?)?.toInt() ?? 0
        ),
    };
  }

  /// 경보 평가. 소프트 on/off에 히스테리시스 20%를 둔다. on 전환은 GC 신호.
  Future<QuarantineQuota> evaluateQuota(DatabaseExecutor ex, {bool signal = true}) async {
    final m = await measure(ex);
    var total = 0, events = 0;
    String? worst;
    var worstBytes = -1;
    var soft = false, hard = false;
    for (final e in m.entries) {
      total += e.value.bytes;
      events += e.value.events;
      if (e.value.bytes > worstBytes) {
        worstBytes = e.value.bytes;
        worst = e.key;
      }
      if (e.value.bytes >= quarantineSoftBytes || e.value.events >= quarantineSoftCount) soft = true;
      if (e.value.bytes >= quarantineHardBytes || e.value.events >= quarantineHardCount) hard = true;
    }
    if (total >= quarantineAppHardBytes) hard = true;
    final rec = RecStore(ex);
    final prev = await rec.get(recGlobalRun, 0, 'quota');
    final wasOn = prev?['warn'] == true;
    var warn = wasOn;
    if (soft) {
      warn = true;
    } else if (wasOn) {
      // 히스테리시스: 소프트 값의 80% 아래로 내려가야 해제
      final okBytes = m.values.every((v) => v.bytes < quarantineSoftBytes * (1 - quarantineHysteresis));
      final okEvents = m.values.every((v) => v.events < quarantineSoftCount * (1 - quarantineHysteresis));
      if (okBytes && okEvents) warn = false;
    }
    if (warn != wasOn) {
      final now = _clock().toUtc();
      await rec.put(recGlobalRun, 0, 'quota', {'warn': warn, 'at_ms': now.millisecondsSinceEpoch}, now);
      if (warn && signal) await rec.signalGc(now);
    }
    return QuarantineQuota(
        bytes: total, events: events, softExceeded: warn, hardExceeded: hard, worstScope: worst);
  }

  /// 하드 상한 판정(읽기 전용): 그 scope가 128MiB/800건 이상이거나 앱 전체가 256MiB 이상.
  Future<bool> hardLimitReached(DatabaseExecutor ex, {String? scope}) async {
    final m = await measure(ex);
    var total = 0;
    for (final v in m.values) {
      total += v.bytes;
    }
    if (total >= quarantineAppHardBytes) return true;
    final mine = scope == null ? null : m[scope];
    if (mine != null &&
        (mine.bytes >= quarantineHardBytes || mine.events >= quarantineHardCount)) {
      return true;
    }
    if (scope == null) {
      return m.values.any((v) =>
          v.bytes >= quarantineHardBytes || v.events >= quarantineHardCount);
    }
    return false;
  }

  // ---- reopen 카운터 (GC 14일 조건의 "한 번 이상의 reopen") ------------------------

  Future<void> recordReopen({ReconcileUnitGuard guard = const AlwaysValidGuard()}) =>
      store.transaction((tx) async {
        if (!await guard.valid(tx)) return;
        final rec = RecStore(tx);
        final c = (await rec.get(recGlobalRun, 0, 'reopen'))?['n'] as int? ?? 0;
        await rec.put(recGlobalRun, 0, 'reopen', {'n': c + 1}, _clock().toUtc());
        if (!await guard.valid(tx)) throw const _GcFenceClosed();
      }).onError<_GcFenceClosed>((_, _) {});

  // ---- 해결 증거 판정 ----------------------------------------------------------------

  /// GR-C: device certificate가 완료(status complete, 제외 0)이고 target_sha256을 동결
  /// manifest 항목으로 재계산해 일치하며, 그 항목 집합에 정확한 튜플이 포함된다.
  ///
  /// **소유 확인(P2-A):** T(K)에는 content 4필드뿐 아니라 owner/dataset/local scope와 원본
  /// binding이 들어간다. 후보 run은 ① `v3StateScope(account, dataset, local)`이 K의 scope와
  /// 같고 ② K 본문의 account_id·dataset_key가 run과 같고 ③ 그 attempt의 binding
  /// (connection·grant·writer_epoch)이 K 본문의 값과 **정확히 같을 때만** 인정한다.
  /// 다른 계정·dataset·binding의 증명서는 근거가 아니다.
  Future<GcEvidence?> _grC(
    DatabaseExecutor tx,
    String scope,
    Map<String, Object?> qb,
    GcTuple t,
  ) async {
    final runs = await tx.query('campaign_runs',
        columns: ['run_key', 'account_id', 'dataset_key', 'local_dataset_id']);
    for (final r in runs) {
      final runKey = r['run_key'] as String;
      final account = r['account_id'] as String;
      final dataset = r['dataset_key'] as String;
      final local = r['local_dataset_id'] as String;
      if (v3StateScope(owner: account, dataset: dataset, local: local) != scope) continue;
      if (qb['account_id'] != account || qb['dataset_key'] != dataset) continue;
      final attempts = await tx.rawQuery(
          'SELECT DISTINCT attempt_seq FROM campaign_attempt_items WHERE run_key=?', [runKey]);
      for (final a in attempts) {
        final seq = (a['attempt_seq'] as num).toInt();
        // attempt binding == K binding (exact)
        final ar = await tx.query('campaign_attempts',
            columns: ['binding_json'],
            where: 'run_key=? AND attempt_seq=?',
            whereArgs: [runKey, seq]);
        if (ar.isEmpty) continue;
        final binding = jsonDecode(ar.single['binding_json'] as String);
        if (binding is! Map) continue;
        var same = true;
        for (final f in ['connection_id', 'consent_grant_id', 'writer_epoch']) {
          if (binding[f] == null || binding[f] != qb[f]) same = false;
        }
        if (!same) continue;
        final rec = RecStore(tx);
        final cert = await rec.get(runKey, seq, 'cert:device');
        if (cert == null || cert['status'] != 'complete') continue;
        final pages = await tx.query('campaign_attempt_items',
            where: 'run_key=? AND attempt_seq=?', whereArgs: [runKey, seq], orderBy: 'page_idx');
        final items = <CampaignItem>[
          for (final p in pages)
            for (final e in jsonDecode(p['items_json'] as String) as List)
              CampaignItem.fromJson((e as Map).cast<String, Object?>())
        ];
        if (deviceTargetSha256(items) != cert['target_sha256']) continue;
        final contains = items.any((i) =>
            GcTuple(i.sourceReportKey, i.contentRevision, i.rawSha256, i.supplementSha256) == t);
        if (!contains) continue;
        return GcEvidence('GR-C', {
          'certificate_id': cert['certificate_id'],
          'target_sha256': cert['target_sha256'],
          'manifest_version': cert['manifest_version'],
          'run_key': runKey,
          'attempt_seq': seq,
        });
      }
    }
    return null;
  }

  Future<GcEvidence?> _evidence(DatabaseExecutor tx, String scope, String k,
      GcTuple t, Map<String, Object?> qb) async {
    final c = await _grC(tx, scope, qb, t);
    if (c != null) return c;
    return normalEvidence?.verify(tx, scope, k, t);
  }

  Future<Map<String, Object?>?> _row(DatabaseExecutor tx, String scope, String key) async {
    final rows = await tx.query(_state,
        columns: ['value'], where: 'scope=? AND key=?', whereArgs: [scope, key]);
    if (rows.isEmpty) return null;
    final decoded = jsonDecode(rows.single['value'] as String);
    return decoded is Map ? decoded.cast<String, Object?>() : null;
  }

  Future<int> _rowBytes(DatabaseExecutor tx, String scope, String key) async {
    final rows = await tx.rawQuery(
        'SELECT length(CAST(value AS BLOB)) n FROM $_state WHERE scope=? AND key=?',
        [scope, key]);
    return rows.isEmpty ? 0 : (rows.single['n'] as num).toInt();
  }

  Future<void> _putRow(DatabaseExecutor tx, String scope, String key,
          Map<String, Object?> v, {bool replace = false}) =>
      tx.insert(
        _state,
        {'scope': scope, 'key': key, 'value': jsonEncode(v)},
        conflictAlgorithm:
            replace ? ConflictAlgorithm.replace : ConflictAlgorithm.ignore,
      );

  /// K를 event로 가리키는 `intent_item:<scopehash>:<item>` 링크마다, **그 링크와 완전히
  /// 상관된 내구 settlement**가 있어야만 해제된 것으로 본다(M1c I6·source queue 수락 경계와
  /// 같은 조건). settlement의 *존재*는 해결 증거가 아니다:
  ///  - settlement.event_id == K (다른 event의 옛 settlement로는 해제 안 됨)
  ///  - identity·source_id가 링크와 같고, `v3Hash(settlement.scope):item_id`가 키 접미사와 같음
  ///  - kind가 내구 종류(delivered|quarantinedDurable|finalNonDelivery)
  /// 하나라도 어긋나면 미해결 참조(true)다. repair/재선택으로 링크가 새 event로 바뀌고 옛
  /// settlement가 남아 있어도 새 finalize 전까지는 K를 지우지 않는다.
  Future<bool> _unresolvedItemRefs(DatabaseExecutor tx, String scope, String k) async {
    const durableKinds = {'delivered', 'quarantinedDurable', 'finalNonDelivery'};
    final rows = await tx.query(_state,
        columns: ['key', 'value'],
        where: "scope=? AND substr(key,1,12)='intent_item:' AND instr(value, ?)>0",
        whereArgs: [scope, k]);
    for (final r in rows) {
      final link = jsonDecode(r['value'] as String);
      if (link is! Map || link['event_id'] != k) continue;
      final suffix = (r['key'] as String).substring('intent_item:'.length);
      final st = await _row(tx, scope, 'settlement:$suffix');
      if (st == null) return true;
      final stScope = st['scope'];
      final stItem = st['item_id'];
      final correlated = st['event_id'] == k &&
          st['identity'] == link['identity'] &&
          st['source_id'] == link['source_id'] &&
          stScope is String &&
          stItem is String &&
          '${v3Hash(stScope)}:$stItem' == suffix &&
          durableKinds.contains(st['kind']);
      if (!correlated) return true;
    }
    return false;
  }

  // ---- 한 event: gcres 기록 단계와 삭제 단계 ------------------------------------------

  /// 해결 증거가 확인되면 `gcres:<K>`를 쓴다(no-replace, 영구). 기록 여부 반환.
  Future<bool> _recordResolution(
    DatabaseExecutor tx,
    String scope,
    String k,
    ReconcileUnitGuard guard,
  ) async {
    if (!await guard.valid(tx)) return false;
    if (await _row(tx, scope, 'gcres:$k') != null) return false;
    final qb = await _row(tx, scope, 'qbatch:$k');
    if (qb == null) return false;
    final t = tupleOf(qb);
    if (t == null) return false;
    final ev = await _evidence(tx, scope, k, t, qb);
    if (ev == null) return false;
    final reopen = (await RecStore(tx).get(recGlobalRun, 0, 'reopen'))?['n'] as int? ?? 0;
    await _putRow(tx, scope, 'gcres:$k', {
      'k': k,
      'tuple_digest': t.digest,
      'type': ev.type,
      'ref': ev.ref,
      'created_ms': _clock().toUtc().millisecondsSinceEpoch,
      'reopen_at_create': reopen,
      'verifier': 1,
    });
    return true;
  }

  /// 삭제 tx 하나 (설계 v2 §F). 재검증 후 `qevidence` 선삽입 → qack/qbatch 삭제.
  /// 삭제한 바이트 수를 돌려준다(0 = 삭제 없음).
  Future<int> _deleteOne(
    DatabaseExecutor tx,
    String scope,
    String k,
    ReconcileUnitGuard guard,
  ) async {
    if (!await guard.valid(tx)) return 0;
    final res = await _row(tx, scope, 'gcres:$k');
    if (res == null) return 0;
    final qb = await _row(tx, scope, 'qbatch:$k');
    final hasAck = await _row(tx, scope, 'qack:$k') != null;
    if (qb == null && !hasAck) return 0; // 이미 삭제됨(멱등)
    final t = qb == null ? null : tupleOf(qb);
    if (qb != null && (t == null || t.digest != res['tuple_digest'])) return 0;
    // (a)(b) 증거 재검증
    if (t != null) {
      final ev = await _evidence(tx, scope, k, t, qb!);
      if (ev == null || ev.type != res['type']) return 0;
    }
    // (c) K를 가리키는 미해결 참조 없음: 미해결 qintent(repair tombstone이 있으면 해제)와
    // **settlement가 아직 없는 intent_item**. repair 요청은 intent_item의 해결이 아니다.
    final intents = await tx.query(_state,
        columns: ['key', 'value'],
        where: "scope=? AND substr(key,1,8)='qintent:'",
        whereArgs: [scope]);
    for (final row in intents) {
      final v = jsonDecode(row['value'] as String);
      if (v is Map && v['quarantined_event_id'] == k) {
        if (await _row(tx, scope, 'repair:$k') == null) return 0;
      }
    }
    if (await _unresolvedItemRefs(tx, scope, k)) return 0;
    // (d) 14일 + 그 사이 reopen 1회 이상
    final created = (res['created_ms'] as num).toInt();
    if (_clock().toUtc().millisecondsSinceEpoch - created < minAge.inMilliseconds) return 0;
    final reopen = (await RecStore(tx).get(recGlobalRun, 0, 'reopen'))?['n'] as int? ?? 0;
    if (reopen <= ((res['reopen_at_create'] as num?)?.toInt() ?? 0)) return 0;
    // M1e 추가 조건: chdisp 존재 (기본 비활성)
    if (chdispGate != null && !await chdispGate!(tx, scope, k)) return 0;

    final size = await _rowBytes(tx, scope, 'qbatch:$k');
    final ackSize = await _rowBytes(tx, scope, 'qack:$k');
    // qevidence를 먼저 insert (no-replace)
    await _putRow(tx, scope, 'qevidence:$k', {
      'k': k,
      'raw_sha256': t?.raw,
      'size': size,
      'source_report_key': t?.sourceReportKey,
      'content_revision': t?.contentRevision,
      'gcres_ref': res['type'],
      'deleted_ms': _clock().toUtc().millisecondsSinceEpoch,
    });
    await tx.delete(_state, where: 'scope=? AND key=?', whereArgs: [scope, 'qack:$k']);
    await tx.delete(_state, where: 'scope=? AND key=?', whereArgs: [scope, 'qbatch:$k']);
    return size + ackSize;
  }

  /// 한 번의 GC 실행. 후보는 `quarantined:` marker를 가진 K 중 qbatch/qack가 남은 것.
  /// 사건마다 독립 tx. 남으면 `remaining=true`.
  Future<GcResult> gcStep({
    ReconcileUnitGuard guard = const AlwaysValidGuard(),
    int budgetEvents = gcBudgetEvents,
    Duration budgetTime = gcBudgetTime,
  }) async {
    final started = DateTime.now();
    // g0는 평가 시작 전에 읽는다: 이후 신호는 CAS로 보존된다.
    final g0 = await store.transaction((tx) async => (await RecStore(tx).readGc()).reqGen);
    await store.transaction((tx) async {
      // UnitFence: 철회된 참가자는 경보 상태·GC 신호도 쓰지 않는다.
      if (await guard.valid(tx)) {
        await evaluateQuota(tx);
        if (!await guard.valid(tx)) throw const _GcFenceClosed();
      }
    }).onError<_GcFenceClosed>((_, _) {});

    // 영속 순회 위치(P2-C): 해결 근거 없는 영구 보존 후보가 앞에 20건 이상 있어도
    // 뒤 후보에 도달하도록, 방문한 마지막 (scope,key) 뒤에서 이어 간다. 신호 세대가
    // 바뀌면(새 격리·terminal 등) 처음부터 새 순회를 시작한다. 순회를 끝까지 마치면
    // 위치를 비우고 다음 순회는 다음 due(24h)에 시작한다.
    final cur = await store.transaction((tx) => RecStore(tx).get(recGlobalRun, 0, 'cursor'));
    final resume = cur != null && cur['gen'] == g0 && cur['scope'] is String && cur['key'] is String;
    final cands = await store.db.rawQuery(
      "SELECT scope, substr(key,13) k FROM $_state WHERE substr(key,1,12)='quarantined:' "
      "AND (EXISTS(SELECT 1 FROM $_state b WHERE b.scope=$_state.scope AND b.key='qbatch:'||substr($_state.key,13)) "
      "OR EXISTS(SELECT 1 FROM $_state a WHERE a.scope=$_state.scope AND a.key='qack:'||substr($_state.key,13))) "
      "${resume ? "AND (scope > ? OR (scope = ? AND substr(key,13) > ?)) " : ""}"
      "ORDER BY scope, key",
      resume ? [cur['scope'], cur['scope'], cur['key']] : const [],
    );
    var deleted = 0, bytes = 0, recorded = 0, visited = 0;
    var budgetHit = false;
    String? lastScope, lastKey;
    for (final c in cands) {
      if (visited >= budgetEvents || DateTime.now().difference(started) > budgetTime) {
        budgetHit = true;
        break;
      }
      visited++;
      final scope = c['scope'] as String;
      final k = c['k'] as String;
      lastScope = scope;
      lastKey = k;
      final (bool, int) r;
      try {
        r = await store.transaction((tx) async {
          final rec = await _recordResolution(tx, scope, k, guard);
          final b = await _deleteOne(tx, scope, k, guard);
          // UnitFence 사후 재검사: 철회됐으면 이 사건의 쓰기 전부 롤백.
          if ((rec || b > 0) && !await guard.valid(tx)) throw const _GcFenceClosed();
          testBeforeCommit?.call();
          return (rec, b);
        });
      } on _GcFenceClosed {
        continue; // 철회: 롤백됨. 다음 호출이 UnitFence 사전 검사로 처리한다.
      } on DatabaseException {
        // 저장소 실패: 그 사건은 전부 롤백됐다. 이번 실행을 접고 due는 미루지 않는다.
        final at = _clock().toUtc().add(const Duration(minutes: 1));
        return GcResult(
            deleted: deleted,
            bytes: bytes,
            remaining: true,
            next: RunnableAt(at),
            recorded: recorded);
      }
      if (r.$1) recorded++;
      if (r.$2 > 0) {
        deleted++;
        bytes += r.$2;
      }
    }
    // 아직 삭제 가능성이 있는 후보(증거 있음 + 14일 미경과 등)가 남았는지
    final remainingCands = budgetHit;
    final now = _clock().toUtc();
    final nextMs = remainingCands
        ? now.add(gcExhaustedRetry).millisecondsSinceEpoch
        : now.add(gcIdleInterval).millisecondsSinceEpoch;
    final saved = await store.transaction((tx) async {
      if (!await guard.valid(tx)) return false;
      final rec = RecStore(tx);
      // 순회 위치: 예산으로 멈췄으면 마지막 방문 뒤를, 끝까지 봤으면 비운다.
      await rec.put(
        recGlobalRun,
        0,
        'cursor',
        remainingCands && lastScope != null
            ? {'gen': g0, 'scope': lastScope, 'key': lastKey}
            : {'gen': g0, 'scope': null, 'key': null},
        now,
      );
      final ok = await rec.casGcDue(g0, nextMs, now);
      if (!await guard.valid(tx)) throw const _GcFenceClosed();
      return ok;
    }).onError<_GcFenceClosed>((_, _) => false);
    final due = await nextGcDue(store, now: now);
    return GcResult(
      deleted: deleted,
      bytes: bytes,
      remaining: remainingCands || !saved,
      next: due,
      recorded: recorded,
    );
  }
}

/// 읽기 전용: GC의 다음 실행 시각 (과거 값은 now로 정규화, V2-4.3).
Future<Due> nextGcDue(CampaignStore store, {required DateTime now, DatabaseExecutor? executor}) async {
  final s = await RecStore(executor ?? store.db).readGc();
  if (s.evalGen < s.reqGen) return RunnableAt(now.toUtc());
  final ms = s.nextMs;
  if (ms == null) return RunnableAt(now.toUtc());
  final t = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
  return RunnableAt(t.isBefore(now.toUtc()) ? now.toUtc() : t);
}

/// M1c `quarantineEntry` 앞에 하드 상한 집행을 건다 (앱 시작 시 한 번, M1f 배선).
/// SQL 기반 상태(`SqlV3State`)의 같은 tx executor로 그 scope의 총량을 읽는다.
/// 해제는 [uninstallQuarantineQuotaAdmission] (시험·종료용).
void installQuarantineQuotaAdmission(ReconcileGc gc) {
  v3QuarantineAdmission = (V3State tx) async {
    if (tx is! SqlV3State) return true; // 메모리 상태 등은 총량 개념이 없다
    return !await gc.hardLimitReached(tx.db, scope: tx.scope);
  };
}

void uninstallQuarantineQuotaAdmission() => v3QuarantineAdmission = null;

/// 새 격리 저장 전 호출: 하드 상한이면 typed storage wait로 처리하고 자동 삭제로
/// 용량을 만들지 않는다 (D32). M1c/M1f가 `quarantineEntry` 앞에서 부른다.
Future<bool> quarantineWriteAllowed(ReconcileGc gc, DatabaseExecutor ex) async =>
    !(await gc.evaluateQuota(ex, signal: false)).hardExceeded;
