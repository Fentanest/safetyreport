// M1d GR-N 어댑터: M1c의 정상 event E2가 K와 **정확히 같은 content 튜플**을 담고,
// 그 ACK가 결합 검증을 통과해 accepted이며, receipt가 `published`+attested+ID·content
// 상관 검증을 통과했을 때만 해결 증거로 인정한다 (설계 v2 §E.2 GR-N).
//
// 일반 settlement·`quarantinedDurable`·`finalNonDelivery`·결합 실패 qack는 어느 것도
// 근거가 아니다. K 자신, 비활성(quarantined/superseded) event는 E2가 될 수 없다.
// tx executor 위에서만 읽는다.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart';

import '../v3/wire.dart' show v3Hash, v3SourceKey;
import 'reconcile_gc_rules.dart' show isHex64, isUuid, isUuid4;
import 'reconcile_gc.dart';

const _state = 'v3_client_state';

/// ACK 결과 status 중 "서버가 content를 받아 둔" 값만 인정한다. rejected·quarantined·
/// stale_ignored·superseded는 다른 내용/중복 coverage라 단독 근거가 아니다.
const _acceptedStatuses = {'stored', 'duplicate', 'attestation_promoted'};

class V3ReceiptGcEvidence implements GcNormalEvidence {
  const V3ReceiptGcEvidence();

  Future<Map<String, Object?>?> _row(DatabaseExecutor tx, String scope, String key) async {
    final rows = await tx.query(_state,
        columns: ['value'], where: 'scope=? AND key=?', whereArgs: [scope, key]);
    if (rows.isEmpty) return null;
    final v = jsonDecode(rows.single['value'] as String);
    return v is Map ? v.cast<String, Object?>() : null;
  }

  @override
  Future<GcEvidence?> verify(
    DatabaseExecutor tx,
    String scope,
    String eventId,
    GcTuple tuple,
  ) async {
    final qb = await _row(tx, scope, 'qbatch:$eventId');
    if (qb == null) return null;
    final events = qb['events'];
    if (events is! List || events.length != 1) return null;
    final kBinding = {
      for (final f in ['connection_id', 'consent_grant_id', 'writer_epoch'])
        f: qb[f],
    };
    final tracks = await tx.query(_state,
        columns: ['key', 'value'],
        where: "scope=? AND substr(key,1,9)='tracking:'",
        whereArgs: [scope]);
    for (final t in tracks) {
      final id = (t['key'] as String).substring(9);
      if (id == eventId || !isUuid4(id)) continue; // E2 != K, UUID4
      final Object? tracking;
      try {
        tracking = jsonDecode(t['value'] as String);
      } on FormatException {
        continue;
      }
      if (tracking is! Map) continue;
      final e = tracking['event'];
      if (e is! Map || e['event_id'] != id) continue;
      // 요청 결합 필드가 유효 타입이어야 한다(양쪽 null 일치로 승인하지 않는다).
      if (!isUuid(tracking['request_id']) || !isHex64(tracking['request_digest'])) continue;
      if (tracking['account_id'] != qb['account_id'] ||
          tracking['dataset_key'] != qb['dataset_key']) {
        continue;
      }
      final srcId = e['source_report_id'];
      final rev = e['source_revision'];
      final raw = (e['raw'] as Map?)?['sha256'];
      if (srcId is! String || rev is! int) continue;
      final t2 = GcTuple(v3SourceKey(srcId), rev, raw as String?, e['supplement_sha256'] as String?);
      if (t2 != tuple) continue;
      // 같은 binding 에서 나온 event 여야 한다.
      final b = tracking['binding'];
      if (b is! Map || v3Hash(b) != v3Hash(kBinding)) continue;
      // E2는 활성 정상 event.
      if (await _row(tx, scope, 'quarantined:$id') != null) continue;
      if (await _row(tx, scope, 'superseded:$id') != null) continue;
      // ACK 결합 검증 결과: 단일 row, event_id 일치, accepted.
      final ack = tracking['ack'];
      final results = ack is Map ? ack['results'] : null;
      if (results is! List || results.length != 1 || results.single is! Map) continue;
      final ackRow = (results.single as Map).cast<String, Object?>();
      if (ackRow['event_id'] != id || !_acceptedStatuses.contains(ackRow['status'])) continue;
      // receipt: published + attested + 상관.
      final receipt = await _row(tx, scope, 'receipt:$id');
      if (receipt == null) continue;
      if (receipt['_validated'] != true ||
          receipt['_ack_bound'] != true ||
          receipt['attested'] != true ||
          receipt['state'] != 'published') {
        continue;
      }
      if (receipt['event_id'] != id ||
          !isUuid(receipt['receipt_id']) ||
          receipt['receipt_id'] != ackRow['receipt_id']) {
        continue;
      }
      final content = receipt['content'];
      if (content is! Map ||
          v3Hash(content) != v3Hash(ackRow['content']) ||
          content['source_report_key'] != tuple.sourceReportKey ||
          content['raw_sha256'] != tuple.raw ||
          content['supplement_sha256'] != tuple.supp) {
        continue;
      }
      return GcEvidence('GR-N', {
        'e2_event_id': id,
        'ack_digest': v3Hash(ackRow),
        'receipt_id': receipt['receipt_id'],
        'request_id': tracking['request_id'],
        'request_digest': tracking['request_digest'],
      });
    }
    return null;
  }
}
