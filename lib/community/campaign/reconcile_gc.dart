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
// - M1e 정책은 명시적 Disabled/RequireDisposition/Unknown. 공급 부재는 Unknown이다.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../v3/persistence.dart'
    show SqlV3State, V3State, v3QuarantineAdmission, v3StateScope;
import '../v3/wire.dart' show v3SourceKey;
import 'campaign_store.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/auth_commit_fence.dart' as core;
import '../auth/product_auth_fence.dart'
    show authorizedV3State, authorizedV3StateRoot;
import 'reconcile_gc_proof.dart';
import 'reconcile_gc_rules.dart';
import 'reconcile_gc_receipts.dart';
import 'campaign_codec.dart' show campaignCanonicalDigest;
import 'reconcile_constants.dart';
import 'reconcile_model.dart';
import 'reconcile_rec_store.dart';

const _state = 'v3_client_state';

/// 정확한 content 튜플 (owner/scope 밖의 4개 필드 + 키).
class GcTuple {
  const GcTuple(
    this.sourceReportKey,
    this.contentRevision,
    this.raw,
    this.supp,
  );
  final String sourceReportKey;
  final int contentRevision;
  final String? raw;
  final String? supp;
  String get digest => sha256
      .convert(
        utf8.encode(jsonEncode([sourceReportKey, contentRevision, raw, supp])),
      )
      .toString();
  @override
  bool operator ==(Object other) => other is GcTuple && other.digest == digest;
  @override
  int get hashCode => digest.hashCode;
}

/// 저장된 qbatch 본문에서 K의 정확한 튜플을 재계산한다(요약을 믿지 않음).
GcTuple? defaultTupleOf(Map<String, Object?> qbatch) {
  final events = qbatch['events'];
  if (events is! List || events.length != 1) return null;
  final e = gcObject(events.single),
      raw = gcObject(gcObject(events.single)?['raw']);
  if (e == null ||
      raw == null ||
      !isSourceId(e['source_report_id']) ||
      !isPosInt(e['source_revision']) ||
      !isHex64(raw['sha256']) ||
      !isHex64(e['supplement_sha256'])) {
    return null;
  }
  return GcTuple(
    v3SourceKey(e['source_report_id'] as String),
    e['source_revision'] as int,
    raw['sha256'] as String,
    e['supplement_sha256'] as String,
  );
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
    DatabaseExecutor tx,
    String scope,
    String eventId,
    GcTuple tuple,
  );
}

/// M1e `chdisp:qack:<K>` 추가 필요 조건 (I-E11). 기본 비활성.
typedef ChdispGate =
    Future<bool> Function(DatabaseExecutor tx, String scope, String eventId);

enum GcChallengePolicy { unknown, disabled, requireDisposition }

class GcDecision {
  const GcDecision(this.rule, this.reason, {this.scope, this.eventId});
  final String rule, reason;
  final String? scope, eventId;
}

class _GcFenceClosed implements Exception {
  const _GcFenceClosed({this.rule = 'D10'});
  final String rule;
}

class GcResult {
  const GcResult({
    required this.deleted,
    required this.bytes,
    required this.remaining,
    required this.next,
    this.recorded = 0,
    this.decisions = const [],
  });
  final int deleted;
  final int bytes;
  final bool remaining;
  final Due next;
  final int recorded;
  final List<GcDecision> decisions;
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
    required this.writeRunner,
    this.normalEvidence,
    this.executionGuard,
    GcTuple? Function(Map<String, Object?> qbatch)? tupleOf,
    this.chdispGate,
    GcChallengePolicy? challengePolicy,
    DateTime Function()? clock,
    Duration minAge = gcMinAge,
    this.testBeforeCommit,
  }) : minAge = minAge < gcMinAge ? gcMinAge : minAge,
       challengePolicy =
           challengePolicy ??
           (chdispGate == null
               ? GcChallengePolicy.unknown
               : GcChallengePolicy.requireDisposition),
       tupleOf = tupleOf ?? defaultTupleOf,
       _clock = clock ?? DateTime.now;

  /// Read-only quota/due service. Mutable calls cannot infer a writer.
  ReconcileGc.readOnly({required CampaignStore store})
    : this(store: store, writeRunner: _noWriter);
  static Future<T> _noWriter<T>(auth.AuthSqlAction<T> action) async =>
      throw const auth.AuthUnavailable('gc_writer_required');

  final CampaignStore store;
  final auth.UnitSqlRunner writeRunner;

  void _checkRoot() {
    final unit = auth.UnitAuthSession.current;
    if (unit != null) {
      authorizedV3StateRoot(
        database: store.db,
        ticket: unit.ticket,
        write: unit.write,
        scope: '__gc_binding',
      ); // no SQL/grant
    }
  }

  Future<T> _transaction<T>(Future<T> Function(Transaction) action) async {
    _checkRoot();
    try {
      return await writeRunner<T>((tx, wc) async {
        final unit = auth.UnitAuthSession.current;
        if (unit == null) {
          auth.AuthSqlInvocation.deny(
            const auth.AuthStale('unit_execution_required'),
          );
        }
        await unit.requireInTx(tx, wc);
        return action(tx);
      });
    } on auth.AuthBusinessWriteDeclined {
      if (T == bool && core.AuthWriteContext.current == null) return false as T;
      rethrow;
    }
  }

  /// Explicit body writer stage, never called by a constructor or due.
  Future<void> initialize() {
    _checkRoot();
    return writeRunner<void>((tx, wc) async {
      final unit = auth.UnitAuthSession.current;
      if (unit == null) {
        auth.AuthSqlInvocation.deny(
          const auth.AuthStale('unit_execution_required'),
        );
      }
      await unit.requireInTx(tx, wc);
      await store.init(tx);
      await RecStore.init(tx);
      final state = await authorizedV3State(
        tx: tx,
        writeContext: wc,
        ticket: unit.ticket,
        scope: '__gc_schema',
      );
      await state.initialize();
    });
  }

  final GcNormalEvidence? normalEvidence;
  final ReconcileUnitGuard? executionGuard;
  final GcTuple? Function(Map<String, Object?>) tupleOf;
  final ChdispGate? chdispGate;
  final GcChallengePolicy challengePolicy;
  final DateTime Function() _clock;
  final Duration minAge;

  /// 시험 전용 seam: 사건 tx의 쓰기를 마친 직후 commit 직전에 호출(프로세스 kill probe).
  final void Function()? testBeforeCommit;

  // ---- 총량 측정 (raw 복사 0: SQLite length() 합) ---------------------------------

  Future<Map<String, ({int bytes, int events})>> measure(
    DatabaseExecutor ex,
  ) async {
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
          events: (r['n'] as num?)?.toInt() ?? 0,
        ),
    };
  }

  /// 경보 평가. 소프트 on/off에 히스테리시스 20%를 둔다. on 전환은 GC 신호.
  Future<QuarantineQuota> evaluateQuota(
    DatabaseExecutor ex, {
    bool signal = true,
    ReconcileUnitGuard? guard,
  }) async {
    final authority = guard ?? executionGuard;
    if (ex is Database && authority != null && authority is! AlwaysValidGuard) {
      return _transaction(
        (tx) => evaluateQuota(tx, signal: signal, guard: authority),
      );
    }
    final mayWrite =
        authority != null &&
        authority is! AlwaysValidGuard &&
        await authority.valid(ex);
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
      if (e.value.bytes >= quarantineSoftBytes ||
          e.value.events >= quarantineSoftCount) {
        soft = true;
      }
      if (e.value.bytes >= quarantineHardBytes ||
          e.value.events >= quarantineHardCount) {
        hard = true;
      }
    }
    if (total >= quarantineAppHardBytes) hard = true;
    final rec = RecStore(ex);
    final decodedQuota = await readGcRecord(ex, recGlobalRun, 0, 'quota');
    final prev = decodedQuota.value;
    final knownQuota =
        decodedQuota.kind == GcDecodeKind.missing ||
        (prev != null && prev['warn'] is bool && isGcMs(prev['at_ms']));
    final wasOn = prev?['warn'] == true;
    var warn = wasOn;
    if (soft) {
      warn = true;
    } else if (wasOn) {
      // 히스테리시스: 소프트 값의 80% 아래로 내려가야 해제
      final okBytes = m.values.every(
        (v) => v.bytes < quarantineSoftBytes * (1 - quarantineHysteresis),
      );
      final okEvents = m.values.every(
        (v) => v.events < quarantineSoftCount * (1 - quarantineHysteresis),
      );
      if (okBytes && okEvents) warn = false;
    }
    if (warn != wasOn && mayWrite && knownQuota) {
      final now = _clock().toUtc();
      await rec.put(recGlobalRun, 0, 'quota', {
        'warn': warn,
        'at_ms': now.millisecondsSinceEpoch,
      }, now);
      if (warn && signal) await rec.signalGc(now);
      if (!await authority.valid(ex)) throw const _GcFenceClosed();
    }
    return QuarantineQuota(
      bytes: total,
      events: events,
      softExceeded: warn,
      hardExceeded: hard,
      worstScope: worst,
    );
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
        (mine.bytes >= quarantineHardBytes ||
            mine.events >= quarantineHardCount)) {
      return true;
    }
    if (scope == null) {
      return m.values.any(
        (v) =>
            v.bytes >= quarantineHardBytes || v.events >= quarantineHardCount,
      );
    }
    return false;
  }

  // ---- reopen 카운터 (GC 14일 조건의 "한 번 이상의 reopen") ------------------------

  Future<void> recordReopen({ReconcileUnitGuard? guard}) async {
    final unitGuard = guard ?? executionGuard;
    if (unitGuard == null || unitGuard is AlwaysValidGuard) return;
    await _transaction((tx) async {
      if (!await unitGuard.valid(tx)) return;
      final rec = RecStore(tx);
      final value = await readGcRecord(tx, recGlobalRun, 0, 'reopen');
      if (value.kind != GcDecodeKind.missing &&
          (value.value == null || !isNatInt(value.value!['n']))) {
        return;
      }
      final c = value.kind == GcDecodeKind.missing
          ? 0
          : value.value!['n'] as int;
      if (c == 9007199254740991) return;
      await rec.put(recGlobalRun, 0, 'reopen', {'n': c + 1}, _clock().toUtc());
      if (!await unitGuard.valid(tx)) throw const _GcFenceClosed();
    }).onError<_GcFenceClosed>((_, _) {});
  }

  // ---- 해결 증거 판정 (Astra §6~§9) ---------------------------------------------------

  /// 소유 local: S에 해당하는 run들의 local이 정확히 하나일 때만(§2.1). 아니면 null.
  Future<String?> _resolveLocal(DatabaseExecutor tx, QuarantineTarget t) async {
    final runs = await tx.query(
      'campaign_runs',
      columns: ['account_id', 'dataset_key', 'local_dataset_id'],
    );
    final locals = <String>{};
    for (final r in runs) {
      final a = r['account_id'],
          d = r['dataset_key'],
          l = r['local_dataset_id'];
      if (!isUuid(a) || !isHex64(d) || !isUuid(l)) continue;
      if (a != t.account || d != t.dataset) continue;
      if (v3StateScope(
            owner: a as String,
            dataset: d as String,
            local: l as String,
          ) !=
          t.stateScope) {
        continue;
      }
      locals.add(l);
    }
    return locals.length == 1 ? locals.single : null;
  }

  GcTuple _contentTuple(QuarantineTarget t) =>
      GcTuple(t.sourceKey, t.sourceRevision, t.rawSha256, t.supplementSha256);

  Future<GcEvidence?> _evidence(
    DatabaseExecutor tx,
    QuarantineTarget t, {
    Map<String, Object?>? pinned,
    String? pinnedType,
  }) async {
    if (pinned == null || pinnedType == 'GR-C') {
      final c = await verifyGrC(tx, t, _clock().toUtc(), pinned: pinned);
      if (c != null) return GcEvidence('GR-C', c);
      if (pinned != null) return null;
    }
    final n = normalEvidence;
    if (n == null) return null;
    final GcEvidence? ev;
    if (n is V3ReceiptGcEvidence) {
      ev = await n.verifyPinned(
        tx,
        t.stateScope,
        t.eventId,
        _contentTuple(t),
        pinned: pinned,
      );
    } else {
      ev = await n.verify(tx, t.stateScope, t.eventId, _contentTuple(t));
    }
    if (ev is! VerifiedNormalProof ||
        (pinned != null && pinnedType != 'GR-N')) {
      return null;
    }
    return ev;
  }

  Future<String?> _rawValue(
    DatabaseExecutor tx,
    String scope,
    String key,
  ) async {
    final rows = await tx.query(
      _state,
      columns: ['value'],
      where: 'scope=? AND key=?',
      whereArgs: [scope, key],
    );
    return rows.isEmpty ? null : rows.single['value'] as String;
  }

  Future<Map<String, Object?>?> _row(
    DatabaseExecutor tx,
    String scope,
    String key,
  ) async {
    final raw = await _rawValue(tx, scope, key);
    if (raw == null) return null;
    return decodeGcObject(raw).value;
  }

  Future<void> _putRow(
    DatabaseExecutor tx,
    String scope,
    String key,
    Map<String, Object?> v, {
    bool replace = false,
  }) => tx.insert(
    _state,
    {'scope': scope, 'key': key, 'value': jsonEncode(v)},
    conflictAlgorithm: replace
        ? ConflictAlgorithm.replace
        : ConflictAlgorithm.ignore,
  );

  /// 격리 원본 K를 완전 검증해 읽는다. 어긋나면 null(보존).
  Future<QuarantineTarget?> _target(
    DatabaseExecutor tx,
    String scope,
    String k,
  ) async {
    final qb = await _rawValue(tx, scope, 'qbatch:$k');
    if (qb == null) return null;
    return decodeQuarantineTarget(
      stateScope: scope,
      eventId: k,
      qbatchRaw: qb,
      markerRaw: await _rawValue(tx, scope, 'quarantined:$k'),
    );
  }

  /// reopen 카운터: 행이 없으면 0, 있으면 NatInt여야 한다. 불량이면 null(보존).
  Future<int?> _reopenCount(DatabaseExecutor tx) async {
    final row = (await readGcRecord(tx, recGlobalRun, 0, 'reopen')).value;
    if (row == null) return null;
    final n = row['n'];
    return isNatInt(n) ? n as int : null;
  }

  /// 해결 증거가 확인되면 `gcres:<K>`(v2)를 쓴다(no-replace, 영구). 기록 여부 반환.
  Future<bool> _recordResolution(
    DatabaseExecutor tx,
    String scope,
    String k,
    ReconcileUnitGuard guard,
    List<GcDecision> decisions,
  ) async {
    bool keep(String row, String why) {
      decisions.add(GcDecision(row, why, scope: scope, eventId: k));
      return false;
    }

    if (!await guard.valid(tx)) throw const _GcFenceClosed(rule: 'C0');
    if (await _rawValue(tx, scope, 'gcres:$k') != null) {
      return keep('C3', 'existing_no_replace');
    }
    final t = await _target(tx, scope, k);
    if (t == null) return keep('C2', 'invalid_or_legacy_target');
    final local = await _resolveLocal(tx, t);
    if (local == null || !validGcOwner(t, local)) {
      return keep('C2', 'owner_scope_unknown');
    }
    final ev = await _evidence(tx, t);
    if (ev == null) return keep('C4', 'no_verified_resolution');
    final reopen = await _reopenCount(tx);
    if (reopen == null || !isGcMs(_clock().toUtc().millisecondsSinceEpoch)) {
      return keep('C6', 'retention_clock_unknown');
    }
    await _putRow(tx, scope, 'gcres:$k', {
      'schema_version': 2,
      'verifier_version': 2,
      'state_scope': scope,
      'event_id': k,
      'tuple': t.tupleJson(local),
      'tuple_digest_v2': t.tupleDigestV2(local),
      'qbatch_payload_digest': t.payloadDigest,
      'type': ev.type,
      'proof_ref': ev.ref,
      'created_ms': _clock().toUtc().millisecondsSinceEpoch,
      'reopen_at_create': reopen,
    });
    decisions.add(GcDecision('C5', 'recorded_only', scope: scope, eventId: k));
    return true;
  }

  bool _resolutionValid(Map<String, Object?> r, String scope, String k) {
    if (r['schema_version'] is! int ||
        r['schema_version'] != 2 ||
        r['verifier_version'] is! int ||
        r['verifier_version'] != 2 ||
        !isHex64(r['state_scope']) ||
        r['state_scope'] != scope ||
        !isUuid4(r['event_id']) ||
        r['event_id'] != k ||
        !validGcTuple(r['tuple']) ||
        !isHex64(r['tuple_digest_v2']) ||
        !isHex64(r['qbatch_payload_digest']) ||
        !isGcMs(r['created_ms']) ||
        !isNatInt(r['reopen_at_create']) ||
        !{'GR-C', 'GR-N'}.contains(r['type']) ||
        !validGcProofRef(r['proof_ref'], r['type'] as String)) {
      return false;
    }
    if (utf8.encode(jsonEncode(r)).length > 16384) return false;
    final tuple = r['tuple'] as Map;
    return tuple['state_scope'] == scope &&
        v3StateScope(
              owner: tuple['owner'] as String,
              dataset: tuple['dataset'] as String,
              local: tuple['local'] as String,
            ) ==
            scope &&
        r['tuple_digest_v2'] ==
            campaignCanonicalDigest({'version': 2, ...tuple});
  }

  Future<bool> _collectedAuditValid(
    DatabaseExecutor tx,
    String scope,
    String k,
  ) async {
    final res = await _row(tx, scope, 'gcres:$k'),
        audit = await _row(tx, scope, 'qevidence:$k');
    final raw = await _rawValue(tx, scope, 'gcres:$k');
    if (res == null ||
        audit == null ||
        raw == null ||
        !_resolutionValid(res, scope, k)) {
      return false;
    }
    final tuple = res['tuple'] as Map;
    return audit['schema_version'] is int &&
        audit['schema_version'] == 2 &&
        audit['state_scope'] == scope &&
        audit['k'] == k &&
        audit['tuple_digest_v2'] == res['tuple_digest_v2'] &&
        audit['gcres_digest'] == sha256.convert(utf8.encode(raw)).toString() &&
        audit['qbatch_digest'] == res['qbatch_payload_digest'] &&
        isPosInt(audit['qbatch_bytes']) &&
        isNatInt(audit['qack_bytes']) &&
        (audit['qack_bytes'] == 0
            ? audit['qack_digest'] == null
            : isHex64(audit['qack_digest'])) &&
        isGcMs(audit['deleted_ms']) &&
        audit['raw_sha256'] == tuple['raw_sha256'] &&
        audit['source_report_key'] == tuple['source_report_key'] &&
        audit['content_revision'] == tuple['content_revision'];
  }

  /// 삭제 tx 하나 (Astra §9.2 D0..D11). 삭제한 바이트 수(0 = 삭제 없음).
  /// 검증 실패는 **삭제 전** 정상 보존(0)이고, 쓰기 직후 실패는 throw로 전체 rollback이다.
  Future<int> _deleteOne(
    DatabaseExecutor tx,
    String scope,
    String k,
    ReconcileUnitGuard guard,
    List<GcDecision> decisions,
  ) async {
    int keep(String row, String why) {
      decisions.add(GcDecision(row, why, scope: scope, eventId: k));
      return 0;
    }

    if (!await guard.valid(tx)) throw const _GcFenceClosed(rule: 'D0'); // D0
    final qbRaw = await _rawValue(tx, scope, 'qbatch:$k');
    final ackRaw = await _rawValue(tx, scope, 'qack:$k');
    if (qbRaw == null) {
      if (ackRaw == null && await _collectedAuditValid(tx, scope, k)) {
        return keep('D1', 'already_collected');
      }
      return keep('D2', 'source_missing');
    }
    final resRaw = await _rawValue(tx, scope, 'gcres:$k');
    if (resRaw == null) return keep('C4', 'resolution_missing');
    final t = await _target(tx, scope, k);
    final res = await _row(tx, scope, 'gcres:$k');
    if (t == null || res == null) {
      return keep('D3', 'invalid_target_or_resolution');
    }
    final local = await _resolveLocal(tx, t);
    final type = res['type'];
    final proof = res['proof_ref'];
    final created = res['created_ms'], rac = res['reopen_at_create'];
    if (local == null ||
        !validGcOwner(t, local) ||
        !_resolutionValid(res, scope, k) ||
        campaignCanonicalDigest(res['tuple']) !=
            campaignCanonicalDigest(t.tupleJson(local)) ||
        res['schema_version'] != 2 ||
        res['verifier_version'] != 2 ||
        res['state_scope'] != scope ||
        res['event_id'] != k ||
        res['tuple_digest_v2'] != t.tupleDigestV2(local) ||
        res['qbatch_payload_digest'] != t.payloadDigest ||
        (type != 'GR-C' && type != 'GR-N') ||
        proof is! Map ||
        !isNatInt(created) ||
        !isNatInt(rac)) {
      return keep('D3', 'resolution_conflict');
    }
    // D4: 고정된 정확한 증거를 다시 검증(다른 증거로 교체 금지)
    final ev = await _evidence(
      tx,
      t,
      pinned: proof.cast<String, Object?>(),
      pinnedType: type as String,
    );
    if (ev == null || ev.type != type) {
      return keep('D4', 'pinned_proof_lost_or_invalid');
    }
    // D5: 모든 K 참조의 완전 감사
    final audit = await auditReferences(tx, t, local);
    if (!audit.clear) return keep('D5', audit.reason);
    // D6: 14일 + 실제 reopen
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;
    if (!isGcMs(nowMs) ||
        nowMs < (created as int) ||
        nowMs - created < minAge.inMilliseconds) {
      return keep('D6', 'age_unknown_or_too_young');
    }
    final reopen = await _reopenCount(tx);
    if (reopen == null || reopen <= (rac as int)) {
      return keep('D6', 'reopen_unknown_or_missing');
    }
    // D7: M1e chdisp
    if (challengePolicy == GcChallengePolicy.unknown ||
        (challengePolicy == GcChallengePolicy.requireDisposition &&
            ackRaw != null &&
            (chdispGate == null || !await chdispGate!(tx, scope, k)))) {
      return keep('D7', 'ack_disposition_unknown');
    }
    // D8: 기존 qevidence의 불변 내용과 충돌하면 보존
    final audRow = {
      'schema_version': 2,
      'k': k,
      'state_scope': scope,
      'tuple_digest_v2': t.tupleDigestV2(local),
      'gcres_digest': sha256.convert(utf8.encode(resRaw)).toString(),
      'qbatch_digest': t.payloadDigest,
      'qbatch_bytes': t.qbatchBytes,
      'qack_digest': ackRaw == null
          ? null
          : sha256.convert(utf8.encode(ackRaw)).toString(),
      'qack_bytes': ackRaw == null ? 0 : utf8.encode(ackRaw).length,
      'raw_sha256': t.rawSha256,
      'source_report_key': t.sourceKey,
      'content_revision': t.sourceRevision,
    };
    final existing = await _row(tx, scope, 'qevidence:$k');
    if (existing != null) {
      if (!isGcMs(existing['deleted_ms'])) {
        return keep('D8', 'audit_clock_unknown');
      }
      for (final e in audRow.entries) {
        if (jsonEncode(existing[e.key]) != jsonEncode(e.value)) {
          return keep('D8', 'audit_conflict');
        }
      }
    } else if (await _rawValue(tx, scope, 'qevidence:$k') != null) {
      return keep('D8', 'audit_malformed');
    }
    decisions.add(GcDecision('D9', 'eligible', scope: scope, eventId: k));
    // D9: qevidence 선삽입 → qack·qbatch 삭제
    if (existing == null) {
      await _putRow(tx, scope, 'qevidence:$k', {
        ...audRow,
        'deleted_ms': nowMs,
      });
    }
    await tx.delete(
      _state,
      where: 'scope=? AND key=?',
      whereArgs: [scope, 'qack:$k'],
    );
    final n = await tx.delete(
      _state,
      where: 'scope=? AND key=?',
      whereArgs: [scope, 'qbatch:$k'],
    );
    if (n != 1) throw const _GcFenceClosed(); // D10: 전체 rollback

    return t.qbatchBytes + (ackRaw == null ? 0 : utf8.encode(ackRaw).length);
  }

  /// 한 번의 GC 실행. 후보는 `quarantined:` marker를 가진 K 중 qbatch/qack가 남은 것.
  /// 사건마다 독립 tx. 남으면 `remaining=true`.
  Future<GcResult> gcStep({
    ReconcileUnitGuard? guard,
    int budgetEvents = gcBudgetEvents,
    Duration budgetTime = gcBudgetTime,
  }) async {
    final decisions = <GcDecision>[];
    GcResult wait() => GcResult(
      deleted: 0,
      bytes: 0,
      remaining: true,
      next: const WaitExternalDue('gc_authorization'),
      decisions: const [GcDecision('C0', 'authority_not_supplied')],
    );
    final unitGuard = guard ?? executionGuard;
    if (unitGuard == null || unitGuard is AlwaysValidGuard) return wait();
    final allowed = await _transaction((tx) => unitGuard.valid(tx));
    if (!allowed) return wait();
    // Unknown control metadata is not a default generation or permission.
    final state = await _transaction((tx) async {
      final decoded = await readGcRecord(tx, recGlobalRun, 0, 'gc_state');
      if (decoded.kind == GcDecodeKind.missing) return GcState.initial();
      final m = decoded.value;
      if (m == null ||
          !isNatInt(m['req_gen']) ||
          !isNatInt(m['eval_gen']) ||
          (m['eval_gen'] as int) > (m['req_gen'] as int) ||
          !m.containsKey('next_ms') ||
          (m['next_ms'] != null && !isGcMs(m['next_ms']))) {
        return null;
      }
      return GcState(
        reqGen: m['req_gen'] as int,
        evalGen: m['eval_gen'] as int,
        nextMs: m['next_ms'] as int?,
      );
    });
    if (state == null) {
      return const GcResult(
        deleted: 0,
        bytes: 0,
        remaining: true,
        next: WaitExternalDue('gc_state_unknown'),
        decisions: [GcDecision('C6', 'control_metadata_unknown')],
      );
    }
    final g0 = state.reqGen;
    await _transaction((tx) async {
      // UnitFence: 철회된 참가자는 경보 상태·GC 신호도 쓰지 않는다.
      if (await unitGuard.valid(tx)) {
        await evaluateQuota(tx, guard: unitGuard);
        if (!await unitGuard.valid(tx)) throw const _GcFenceClosed();
      }
    }).onError<_GcFenceClosed>((_, _) {});

    // 영속 순회 위치(P2-C): 해결 근거 없는 영구 보존 후보가 앞에 20건 이상 있어도
    // 뒤 후보에 도달하도록, 방문한 마지막 (scope,key) 뒤에서 이어 간다. 신호 세대가
    // 바뀌면(새 격리·terminal 등) 처음부터 새 순회를 시작한다. 순회를 끝까지 마치면
    // 위치를 비우고 다음 순회는 다음 due(24h)에 시작한다.
    final cur = await _transaction(
      (tx) async => (await readGcRecord(tx, recGlobalRun, 0, 'cursor')).value,
    );
    final resume =
        cur != null &&
        cur['gen'] == g0 &&
        cur['scope'] is String &&
        cur['key'] is String;
    final cands = await store.db.rawQuery(
      "SELECT scope, substr(key,13) k FROM $_state WHERE substr(key,1,12)='quarantined:' "
      "${resume ? "AND (scope > ? OR (scope = ? AND substr(key,13) > ?)) " : ""}"
      "ORDER BY scope, key",
      resume ? [cur['scope'], cur['scope'], cur['key']] : const [],
    );
    // The bounded event pass starts after authorized control-metadata setup.
    // Native writer admission/Close latency in that preflight cannot consume
    // the entire pass and permanently starve the first candidate. Each event
    // remains one actual transaction; the 100ms/20-event limits are unchanged.
    final started = DateTime.now();
    var deleted = 0, bytes = 0, recorded = 0, visited = 0;
    var budgetHit = false;
    String? lastScope, lastKey;
    for (final c in cands) {
      if (visited >= budgetEvents ||
          DateTime.now().difference(started) > budgetTime) {
        budgetHit = true;
        break;
      }
      visited++;
      final scope = c['scope'] as String;
      final k = c['k'] as String;
      lastScope = scope;
      lastKey = k;
      final (bool, int) r;
      final attemptedDecisions = <GcDecision>[];
      try {
        r = await _transaction((tx) async {
          final eventDecisions = attemptedDecisions;
          final bool rec;
          final int b;
          if (await _rawValue(tx, scope, 'qbatch:$k') == null) {
            rec = false;
            b = await _deleteOne(tx, scope, k, unitGuard, eventDecisions);
          } else {
            rec = await _recordResolution(
              tx,
              scope,
              k,
              unitGuard,
              eventDecisions,
            );
            b = !rec && eventDecisions.last.rule == 'C3'
                ? await _deleteOne(tx, scope, k, unitGuard, eventDecisions)
                : 0;
          }
          if (!await unitGuard.valid(tx)) throw const _GcFenceClosed();

          // UnitFence 사후 재검사: 철회됐으면 이 사건의 쓰기 전부 롤백.
          if ((rec || b > 0) && !await unitGuard.valid(tx)) {
            throw const _GcFenceClosed();
          }
          testBeforeCommit?.call();
          return (rec, b);
        });
      } on _GcFenceClosed catch (e) {
        decisions.add(
          GcDecision(e.rule, 'fence_rollback', scope: scope, eventId: k),
        );
        continue; // 철회: 롤백됨. 다음 호출이 UnitFence 사전 검사로 처리한다.
      } catch (error) {
        if (error is! DatabaseException && error is! core.AuthStorageWait) {
          rethrow;
        }
        decisions.add(
          GcDecision(
            attemptedDecisions.any((d) => d.rule == 'D9') ? 'D10' : 'C1',
            'storage_rollback',
            scope: scope,
            eventId: k,
          ),
        );
        // 저장소 실패: 그 사건은 전부 롤백됐다. 이번 실행을 접고 due는 미루지 않는다.
        final at = _clock().toUtc().add(const Duration(minutes: 1));
        return GcResult(
          deleted: deleted,
          bytes: bytes,
          remaining: true,
          next: RunnableAt(at),
          recorded: recorded,
          decisions: List.unmodifiable(decisions),
        );
      }
      decisions.addAll(attemptedDecisions);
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
    final saved = await _transaction((tx) async {
      if (!await unitGuard.valid(tx)) return false;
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
      if (!await unitGuard.valid(tx)) throw const _GcFenceClosed();
      return ok;
    }).onError<_GcFenceClosed>((_, _) => false);
    final due = await nextGcDue(store, now: now);
    return GcResult(
      deleted: deleted,
      bytes: bytes,
      remaining: remainingCands || !saved,
      next: due,
      recorded: recorded,
      decisions: List.unmodifiable(decisions),
    );
  }
}

/// 읽기 전용: GC의 다음 실행 시각 (과거 값은 now로 정규화, V2-4.3).
Future<Due> nextGcDue(
  CampaignStore store, {
  required DateTime now,
  DatabaseExecutor? executor,
}) async {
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
Future<bool> quarantineWriteAllowed(
  ReconcileGc gc,
  DatabaseExecutor ex,
) async => !(await gc.evaluateQuota(ex, signal: false)).hardExceeded;
