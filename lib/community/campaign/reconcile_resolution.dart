// M1d → M3a resolution 생산자 (설계 v2 §G + v3 §D').
//
// M1d는 `m1dres:<origin>:<seq>` 기록을 **만들 뿐**이다. H 변경·처분 교체·소비 기록·
// 소비 high-water는 M3b의 tx다. M1d는 qguard·U를 resolution으로 바꾸지 않고, 생산
// 사실을 저장·coverage 완료로 해석하지 않는다. M3 저장소는 [ReadsM3Disposition]
// 인터페이스로만 읽는다(M3b 미구현이라 시험은 fixture 어댑터를 쓴다).
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../community_store.dart' show newUuidV4;
import 'campaign_codec.dart' show campaignCanonicalDigest;
import 'campaign_store.dart';
import 'reconcile_model.dart';

const _state = 'v3_client_state';
const resolutionSchemaVersion = 1;
const resolutionMaxBytes = 16 * 1024;

/// M3가 읽어 주는 base snapshot. 세 버전 필드는 서로를 결정하지 않는다(D'.1).
class M3Snapshot {
  const M3Snapshot({
    required this.origin,
    required this.dispositionVersion,
    required this.hVersion,
    required this.targetGeneration,
    required this.hStage,
    required this.boundEventId,
    required this.consumedSeqHighWater,
  });
  final String origin;
  final int dispositionVersion;
  final int hVersion;
  final int targetGeneration;
  final String hStage;
  final String boundEventId; // E1
  final int consumedSeqHighWater;

  Map<String, Object?> toJson() => {
        'origin': origin,
        'disposition_version': dispositionVersion,
        'h_version': hVersion,
        'target_generation': targetGeneration,
        'h_stage': hStage,
        'old_target_event_id': boundEventId,
        'consumed_seq_high_water': consumedSeqHighWater,
      };

  bool sameAs(M3Snapshot o) => campaignCanonicalDigest(toJson()) == campaignCanonicalDigest(o.toJson());
}

abstract interface class ReadsM3Disposition {
  /// 읽을 수 없으면 null(생산 0, not_ready).
  Future<M3Snapshot?> read(DatabaseExecutor tx, String scope, String origin);
}

/// E1/E2에 대한 M1c 쪽 사실 확인(주입).
abstract interface class ResolutionEvidence {
  /// `repair:<E1>`이 requested이고 E1은 계속 inactive.
  Future<bool> repairRequested(DatabaseExecutor tx, String scope, String e1);

  /// E2가 존재하고 원 관측과 정확히 대응하며 M1c guard가 허용(I2)하고 미해결 marker 없음.
  Future<bool> e2Legitimate(DatabaseExecutor tx, String scope, String e1, String e2);

  /// 정규화된 검증 참조(B 또는 journal+manifest 근거, E1 marker 보존, E2 guard 허용).
  Future<Map<String, Object?>> validationRef(
      DatabaseExecutor tx, String scope, String e1, String e2);
}

class ResolutionRequest {
  const ResolutionRequest({
    required this.scope,
    required this.base,
    required this.newEventId,
    required this.policyVersion,
    required this.originFingerprint,
    required this.requestedBy,
  });
  final String scope;
  final M3Snapshot base;
  final String newEventId;
  final int policyVersion;
  final Map<String, Object?> originFingerprint;
  final String requestedBy;
}

sealed class ResolutionOutcome {
  const ResolutionOutcome();
}

class ResolutionProduced extends ResolutionOutcome {
  const ResolutionProduced(this.record);
  final Map<String, Object?> record;
}

class ResolutionExisting extends ResolutionOutcome {
  const ResolutionExisting(this.record);
  final Map<String, Object?> record;
}

class ResolutionRefused extends ResolutionOutcome {
  const ResolutionRefused(this.reason);

  /// base_stale | not_ready | repair_not_requested | e1_marker_missing |
  /// e2_not_legit | too_large
  final String reason;
}

class _ResolutionFenceClosed implements Exception {
  const _ResolutionFenceClosed();
}

class ReconcileResolutionProducer {
  ReconcileResolutionProducer({
    required this.store,
    required this.m3,
    required this.evidence,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final CampaignStore store;
  final ReadsM3Disposition m3;
  final ResolutionEvidence evidence;
  final DateTime Function() _clock;

  Future<Map<String, Object?>?> _row(DatabaseExecutor tx, String scope, String key) async {
    final rows = await tx.query(_state,
        columns: ['value'], where: 'scope=? AND key=?', whereArgs: [scope, key]);
    if (rows.isEmpty) return null;
    final v = jsonDecode(rows.single['value'] as String);
    return v is Map ? v.cast<String, Object?>() : null;
  }

  Future<void> _put(DatabaseExecutor tx, String scope, String key, Map<String, Object?> v) =>
      tx.insert(_state, {'scope': scope, 'key': key, 'value': jsonEncode(v)},
          conflictAlgorithm: ConflictAlgorithm.replace);

  /// 한 tx. 하나라도 불성립이면 생산 0(쓰기 0).
  Future<ResolutionOutcome> produce(
    ResolutionRequest req, {
    ReconcileUnitGuard guard = const AlwaysValidGuard(),
  }) =>
      store.transaction((tx) async {
        final scope = req.scope;
        final origin = req.base.origin;
        final e1 = req.base.boundEventId;
        if (!await guard.valid(tx)) return const ResolutionRefused('fenced');
        final current = await m3.read(tx, scope, origin);
        if (current == null) return const ResolutionRefused('not_ready');
        // 요청 base가 현재 snapshot 전체와 같아야 한다(옛 base는 생산 0).
        if (!req.base.sameAs(current)) return const ResolutionRefused('base_stale');
        if (current.hStage != 'sealed_history' && current.hStage != 'sealed_pending') {
          return const ResolutionRefused('base_stale');
        }
        if (!await evidence.repairRequested(tx, scope, e1)) {
          return const ResolutionRefused('repair_not_requested');
        }
        if (await _row(tx, scope, 'quarantined:$e1') == null) {
          return const ResolutionRefused('e1_marker_missing');
        }
        if (!await evidence.e2Legitimate(tx, scope, e1, req.newEventId)) {
          return const ResolutionRefused('e2_not_legit');
        }
        final vref = await evidence.validationRef(tx, scope, e1, req.newEventId);
        final evDigest = campaignCanonicalDigest(vref);
        final key = campaignCanonicalDigest({
          'base_snapshot': current.toJson(),
          'new_event_id': req.newEventId,
          'policy_version': req.policyVersion,
          'validation_evidence_digest': evDigest,
        });
        final idx = await _row(tx, scope, 'm1dres_idx:$origin:$key');
        if (idx != null) {
          final seq = (idx['seq'] as num).toInt();
          final existing = await _row(tx, scope, 'm1dres:$origin:$seq');
          if (existing != null) return ResolutionExisting(existing);
        }
        final counter = (await _row(tx, scope, 'm1dres_seq:$origin'))?['n'] as int? ?? 0;
        final seq = counter + 1;
        final body = <String, Object?>{
          'resolution_id': newUuidV4(),
          'seq': seq,
          'schema_version': resolutionSchemaVersion,
          'policy_version': req.policyVersion,
          'repair_ref': {'event_id': e1, 'requested_by': req.requestedBy},
          'origin_fingerprint': req.originFingerprint,
          'base_snapshot': current.toJson(),
          'replacement': {
            'event_id': req.newEventId,
            // 참고 필드: 소비 판정에 쓰지 않는다(M3b가 소비 때 정한다).
            'proposed_target_generation': current.targetGeneration + 1,
          },
          'validation_ref': vref,
          'resolution_key': key,
          'created_ms': _clock().toUtc().millisecondsSinceEpoch,
        };
        final digest = campaignCanonicalDigest(body);
        final record = {...body, 'digest': digest};
        if (utf8.encode(jsonEncode(record)).length > resolutionMaxBytes) {
          return const ResolutionRefused('too_large');
        }
        await _put(tx, scope, 'm1dres_seq:$origin', {'n': seq});
        await _put(tx, scope, 'm1dres:$origin:$seq', record);
        await _put(tx, scope, 'm1dres_idx:$origin:$key', {'seq': seq});
        // 더 낮은 미소비 seq에 sup 행을 별도로 append (옛 본문 불변).
        for (var s = current.consumedSeqHighWater + 1; s < seq; s++) {
          if (await _row(tx, scope, 'm1dres:$origin:$s') == null) continue;
          if (await _row(tx, scope, 'm1dres_sup:$origin:$s') != null) continue;
          await _put(tx, scope, 'm1dres_sup:$origin:$s',
              {'superseded_by_seq': seq, 'reason': 'base_changed'});
        }
        if (!await guard.valid(tx)) throw const _ResolutionFenceClosed();
        return ResolutionProduced(record);
      }).onError<_ResolutionFenceClosed>((_, _) => const ResolutionRefused('fenced'));
}
