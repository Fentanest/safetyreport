import 'dart:typed_data';
import '../attestation/session_contract.dart';
import '../community_store.dart' show newUuidV4;
import 'client.dart';
import 'persistence.dart';
import 'wire.dart';

/// 복구 batch의 소유 lane·generation namespace (P2-A handoff).
///
/// namespace는 현재 전송 worker가 아니라 검증된 원본 batch에서 복원한다.
/// signed canonical 바이트의 일부인 purpose·campaign_generation을 보므로,
/// 변조되면 digest·서명 검증에서 걸린다. campaign batch는 생성 때
/// [campaignHeadNamespace] 아래 head를 만들므로 같은 함수로 복원하면
/// 정확히 일치한다. normal batch는 ''이다.
String _batchHeadNamespace(Map<String, Object?> body) {
  if (body['purpose'] == 'campaign') {
    final generation = body['campaign_generation'];
    if (generation != null) return campaignHeadNamespace(generation);
  }
  return '';
}

/// Durable v3 event/body/ACK/receipt lane; legacy outbox records are untouched.
/// A caller must hold the upload lease and recheck its owner/dataset/connection.
class V3Upload {
  V3Upload({
    required this.api,
    required this.state,
    required this.session,
    required this.sequence,
    required this.sign,
    required this.current,
    required this.runId,
    this.headNamespace = '',
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  final V3Api api;
  final V3State state;
  final Future<IssuedUploadSession> Function() session;
  final Future<int> Function(String sessionId) sequence;
  final Future<Uint8List> Function(Uint8List) sign;
  final Future<bool> Function() current;
  /// head 행 namespace. normal lane은 '' 그대로, campaign lane은
  /// `'campaign:'` 등 목적별 접두로 분리한다. 같은 report라도 lane이
  /// 다르면 head/event_id를 공유하지 않으므로, normal head를 campaign이
  /// 재사용해 purpose가 섞이는 일이 없고, 기존 signed event를 변조하지도
  /// 않는다 (P2-A).
  final String headNamespace;
  /// Durable v3 lane run id for this (account, dataset, local, generation).
  /// Callers resolve it through [CampaignRunIdResolver] so envelopes,
  /// receipts and diagnostics join on the same id.
  final Future<String> Function() runId;
  final DateTime Function() now;
  Future<void> fence() async {
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
  }

  Future<Map<String, Object?>> event(
    Map<String, Object?> rawEvent, {
    Map<String, Object?>? binding,
    // Campaign lane은 journal에서 검증한 revision을 그대로 싣는다.
    // head가 있으면 revision·content가 같은 때만 재사용하고,
    // 다르면 덮어쓰지 않고 실패한다 (호출자는 unresolved로 둔다).
    int? revisionOverride,
  }) async {
    final content = v3Hash({
      'source_report_id': rawEvent['source_report_id'],
      'raw_sha256': (rawEvent['raw'] as Map)['sha256'],
      'supplement_sha256': rawEvent['supplement_sha256'],
    });
    final headKey = 'head:$headNamespace${rawEvent['source_report_id']}';
    final head = await state.read(headKey);
    // 서버 identity 공간((owner,dataset,source_report_key,writer_epoch))
    // 단조성 floor (P2-A): 목적/세대별 immutable event 저장(head)과
    // source 전체의 단조 revision 관리(rev 행)를 분리한다. 다른 lane이 이미
    // 보낸 revision보다 뒤로 가는 event는 만들지 않는다. 서버는 낮은
    // revision을 stale_ignored로 버리므로, 뒤로 가면 후속 변경이 무시된다.
    final revRow = await state.read('rev:${rawEvent['source_report_id']}');
    final sharedMax = (revRow?['max'] as int?) ?? 0;
    // normal head는 namespace가 ''이므로 campaign lane에서는 별도로 읽는다.
    final normalHead =
        headNamespace.isEmpty ? head : await state.read('head:${rawEvent['source_report_id']}');
    final normalRev = (normalHead?['revision'] as int?) ?? 0;
    final floor = sharedMax > normalRev ? sharedMax : normalRev;
    final headRev = (head?['revision'] as int?) ?? 0;
    final bindingHash = binding == null ? null : v3Hash(binding);
    // Only the current observation can be reused: A -> B -> A is revision 3.
    // Ownership is immutable too; a rebind gets a new event, never a rewritten one.
    // 같은 바이트의 멱등 재전송은 floor와 무관하게 같은 event를 돌려준다:
    // 이미 서버가 아는 revision을 다시 만드는 것이 아니라 재사용이므로
    // 뒤로 가지 않는다.
    final h = head;
    if (h != null &&
        h['content'] == content &&
        h['binding'] == bindingHash &&
        h['event'] is Map) {
      if (revisionOverride != null &&
          h['revision'] != revisionOverride) {
        throw StateError('campaign_head_revision_mismatch');
      }
      // head 재사용 때 floor 복구 (P2-A): head durable 저장 뒤 floor write가
      // 중간에 실패한 상태(DB reopen 등)에서도 단조성을 복구한다.
      // 같은 바이트 멱등 재전송은 복구 후 같은 event를 돌려준다.
      final headRevReuse = (h['revision'] as int?) ?? 0;
      if (headRevReuse > sharedMax) {
        await state.write('rev:${rawEvent['source_report_id']}', {
          'max': headRevReuse,
        });
      }
      return (h['event'] as Map).cast<String, Object?>();
    }
    if (head != null && revisionOverride != null) {
      // 기존 head와 다른 revision·content: 덮어쓰지 않는다.
      throw StateError('campaign_head_conflict');
    }
    int revision;
    if (revisionOverride != null) {
      if (revisionOverride < floor) {
        // manifest target이 다른 lane이 이미 보낸 revision보다 낮다:
        // 보내면 서버 stale_ignored 대상이 되므로 만들지 않는다.
        throw StateError('campaign_revision_stale');
      }
      revision = revisionOverride;
    } else {
      revision = (floor > headRev ? floor : headRev) + 1;
    }
    final row = {
      ...rawEvent,
      'event_id': newUuidV4(),
      'source_revision': revision,
    };
    await state.write(headKey, {
      'revision': revision,
      'content': content,
      'binding': bindingHash,
      'event': row,
    });
    final nextMax = revision > sharedMax ? revision : sharedMax;
    if (nextMax != sharedMax) {
      await state.write('rev:${rawEvent['source_report_id']}', {
        'max': nextMax,
      });
    }
    return row;
  }

  Future<Map<String, int>> run({
    required List<Map<String, Object?>> inputs,
    required String version,
    required String trigger,
    required String datasetKey,
    Map<String, Object?>? binding,
    // M1c: campaign 실행은 같은 lane에서 purpose=campaign + generation +
    // manifest_version을 싣는다. 일반 업로드는 기본값 그대로다.
    String purpose = 'upload',
    Object? campaignGeneration,
    String? manifestVersion,
    // manifest revision 확정값 (source_report_id -> revision).
    // campaign은 journal 검증 revision을 그대로 싣는다 (head+1이 아님).
    Map<String, int>? revisionOverrides,
    // 이미 조회된 receipt의 재조회를 건너뛴다 (P2-D campaign slice 모드).
    // false면 각 receipt를 최초 1회만 조회하고, due 따라잡기(_pollDueReceipts)
    // 도 생략한다. 재조회는 일반 lane 실행·due 스케줄에 맡기고 slice 예산을
    // 독점하지 않는다. 미확인 ACK(ack만 있고 receipt 없음)은 계속 조회한다.
    // 파싱 결과를 완료로 바꾸거나 canonical 요청을 버리지 않는다.
    // 일반 lane 기본값은 true(기존 동작 유지)다.
    bool pollStoredReceipts = true,
  }) async {
    try {
      return await _run(
        inputs: inputs,
        version: version,
        trigger: trigger,
        datasetKey: datasetKey,
        binding: binding,
        purpose: purpose,
        campaignGeneration: campaignGeneration,
        manifestVersion: manifestVersion,
        revisionOverrides: revisionOverrides,
        pollStoredReceipts: pollStoredReceipts,
      );
    } on V3Failure catch (error) {
      if (error.retryable && error.code != 'cooldown') {
        await state.write('retry', {
          'after_ms': now().add(error.retryAfter).millisecondsSinceEpoch,
        });
      }
      rethrow;
    }
  }

  Future<Map<String, int>> _run({
    required List<Map<String, Object?>> inputs,
    required String version,
    required String trigger,
    required String datasetKey,
    Map<String, Object?>? binding,
    String purpose = 'upload',
    Object? campaignGeneration,
    String? manifestVersion,
    Map<String, int>? revisionOverrides,
    bool pollStoredReceipts = true,
  }) async {
    await fence();
    await _backfillDueKeys();
    final result = {
      'sent': 0,
      'acked': 0,
      'waiting': 0,
      'published': 0,
      'not_public': 0,
      'blocked': 0,
    };
    final clock = await state.read('retry');
    if ((clock?['after_ms'] as int? ?? 0) > now().millisecondsSinceEpoch) {
      throw const V3Failure('cooldown', retryable: true);
    }
    final run = await runId();
    IssuedUploadSession? issued;
    final events = <String, Map<String, Object?>>{};
    // event_id별 소유 lane·generation namespace (P2-A handoff).
    // 재개 batch는 원본 batch에서 복원하고, 새로 만든 event는 이 worker의
    // namespace를 쓴다. receipt 저장·due 조회까지 전달된다.
    final eventNamespaces = <String, String>{};
    final fresh = <_ReceiptQuery>[];
    // Resume uncertain outcomes before observing new content. Superseded scopes
    // retain their exact signed bytes for audit but are never sent under a new binding.
    for (final entry in (await state.entries('batch:')).entries) {
      final body = entry.value;
      final e = (body['events'] as List).single as Map;
      final id = e['event_id'] as String;
      if (binding != null && binding.keys.any((k) => body[k] != binding[k])) {
        await state.write('superseded:$id', body);
        await state.remove(entry.key);
      } else {
        // 캐시 ACK와 pending batch의 결합 검증 (P2-A): ACK이 이미 있으면
        // 이 batch가 그 ACK의 원본인지 request_id·canonical digest·
        // event identity로 확인한다. digest가 다르면 이 body의
        // purpose/generation으로 namespace를 계산하지 않고, receipt 쓰기
        // 없이 명시적으로 중단·격리한다 (원본 재서명·덮어쓰기 금지).
        final cachedAck = await state.read('ack:$id');
        if (cachedAck != null) {
          try {
            validateV3Ack(cachedAck, body, v3HashForRequest(body));
          } on FormatException {
            await state.write('quarantined:$id', {
              'reason': 'ack_batch_mismatch',
              'request_id': body['request_id'],
              'ack_request_id': cachedAck['request_id'],
            });
            rethrow;
          }
        }
        events[id] = e.cast<String, Object?>();
        eventNamespaces[id] = _batchHeadNamespace(body);
      }
    }
    for (final input in inputs.take(20)) {
      await fence();
      final e = await event(
        input,
        binding: binding,
        revisionOverride:
            revisionOverrides?[input['source_report_id'] as String],
      );
      events[e['event_id'] as String] = e;
      eventNamespaces[e['event_id'] as String] = headNamespace;
    }
    for (final e in events.values) {
      await fence();
      final id = e['event_id'] as String;
      var ack = await state.read('ack:$id');
      if (ack == null) {
        var body = await state.read('batch:$id');
        try {
          if (body == null) {
            issued ??= await session();
            if (binding != null &&
                binding.keys.any(
                  (k) => issued!.scope.fields[k] != binding[k],
                )) {
              throw const V3Failure('context_mismatch', retryable: false);
            }
            body = v3Envelope(
              session: issued,
              events: [e],
              sequence: await sequence(issued.sessionId),
              runId: run,
              version: version,
              trigger: trigger,
              purpose: purpose,
              campaignGeneration: campaignGeneration,
              manifestVersion: manifestVersion,
            );
            final signed = await signV3Batch(body, sign);
            body = signed.body;
            await fence();
            await state.write('batch:$id', body);
          }
          final digest = v3HashForRequest(body);
          await fence();
          ack = await api.post('community-ingest-v3', body, compressed: true);
          validateV3Ack(ack, body, digest);
          await fence();
          await state.write('ack:$id', {
            ...ack,
            if (binding != null) '_binding': v3Hash(binding),
          });
          await state.remove('batch:$id');
          result['sent'] = result['sent']! + 1;
        } on FormatException catch (error) {
          if (['raw_too_large', 'envelope_too_large'].contains(error.message)) {
            await state.write('blocked:$id', {'code': error.message});
            result['blocked'] = result['blocked']! + 1;
            continue;
          }
          rethrow;
        } on V3Failure catch (error) {
          if ([
                'upload_session_expired',
                'session_expired',
                'session_invalid',
                'attestation_required',
              ].contains(error.code) ||
              error.mode == AttestationRetryMode.reattest) {
            // Only a definitive expired/rejected session allows replacing the envelope.
            await state.remove('batch:$id');
          }
          rethrow;
        }
      }
      final ackRow = (ack['results'] as List).single as Map;
      if (ackRow['status'] == 'rejected') {
        result['blocked'] = result['blocked']! + 1;
        continue;
      }
      result['acked'] = result['acked']! + 1;
      // 이미 종결된 receipt는 재조회하지 않는다 (P2-D): 완료 chunk 반복이
      // slice 예산을 독점해 manifest로 전진하지 못하는 정체를 막는다.
      // ACK만 있고 receipt가 없는 미확인은 계속 조회한다.
      final receiptRow = await state.read('receipt:$id');
      final receiptState = receiptRow?['state'];
      if (receiptState == 'published' || receiptState == 'not_public') {
        continue;
      }
      if (!pollStoredReceipts && receiptRow != null) {
        // campaign slice 모드: 이미 한 번 조회한 receipt는 다시 묻지 않는다.
        // 최초 조회는 위를 통과했으므로 계속 조회된다.
        continue;
      }
      fresh.add(_ReceiptQuery(
        id: id,
        event: e,
        receiptId: ackRow['receipt_id'] as String,
        headNamespace: eventNamespaces[id] ?? headNamespace,
      ));
    }
    // Receipts go out batched (contract event_ids maxItems 20): one batch per
    // 20 ids, so a run stays within the uid 60/min server budget.
    await _pollReceipts(result, datasetKey, fresh, repolled: false);
    // Waiting receipts whose poll time is due are re-polled here (bounded),
    // so an unchanged source does not stall them while the queue stays quiet.
    // campaign slice 모드에서는 생략한다: due 따라잡기가 slice 예산을
    // 독점하지 않게 하고, 재조회는 일반 lane 실행에 맡긴다.
    if (pollStoredReceipts) {
      await _pollDueReceipts(result, datasetKey);
    }
    return result;
  }

  /// One-time migration (P3-3): receipt rows written before the due index
  /// existed get a `receipt_due` key once, so the first pass polls them and
  /// later passes use the index. `v3NextDue` readings of their old
  /// `_next_poll_ms` stop after the first pass covers them.
  Future<void> _backfillDueKeys() async {
    if (await state.read('receipt_due_backfilled') != null) return;
    final have =
        (await state.entries('receipt_due:')).keys.toSet();
    final nowMs = now().millisecondsSinceEpoch;
    for (final entry in (await state.entries('receipt:')).entries) {
      final id = entry.key.substring('receipt:'.length);
      if (entry.value['state'] == 'published') continue;
      if (have.contains('receipt_due:$id')) continue;
      final due = entry.value['_next_poll_ms'] as int?;
      await state.write('receipt_due:$id',
          {'ms': due == null || due < nowMs ? nowMs : due});
    }
    await state.write('receipt_due_backfilled', {'v': 1});
  }

  /// One receipts query batch (≤20 ids). Returns per-id buckets.
  /// Re-polled rows land in `repolled_<bucket>` keys so fresh-run counts
  /// (`acked`/`waiting`/`published`) are never inflated by catch-up polls.
  Future<void> _pollReceipts(
    Map<String, int> result,
    String datasetKey,
    List<_ReceiptQuery> queries, {
    required bool repolled,
  }) async {
    for (var i = 0; i < queries.length; i += 20) {
      final chunk = queries.sublist(
          i, (i + 20).clamp(0, queries.length));
      final response = await api.post('community-ingest-v3/receipts', {
        'protocol': 3,
        'request_id': newUuidV4(),
        'dataset_key': datasetKey,
        'event_ids': [for (final q in chunk) q.id],
      });
      if (response['protocol'] != 3 ||
          response['results'] is! List ||
          (response['results'] as List).length != chunk.length) {
        throw const FormatException('receipt_invalid');
      }
      final byId = {
        for (final row in (response['results'] as List))
          if (row is Map) row['event_id']: row,
      };
      for (final q in chunk) {
        final row = byId[q.id];
        if (row is! Map ||
            row['event_id'] != q.id ||
            row['attested'] is! bool) {
          throw const FormatException('receipt_invalid');
        }
        if (row['state'] != 'unknown' && row['receipt_id'] != q.receiptId) {
          throw const FormatException('receipt_conflict');
        }
        final content = row['content'];
        final status = row['state'];
        if (status != 'unknown' &&
            (content is! Map ||
                content['source_report_key'] !=
                    v3SourceKey(q.event['source_report_id'] as String) ||
                content['raw_sha256'] !=
                    (q.event['raw'] as Map)['sha256'] ||
                content['supplement_sha256'] != q.event['supplement_sha256'])) {
          throw const FormatException('receipt_content_mismatch');
        }
        await fence();
        final published =
            status == 'published' && row['attested'] == true;
        final notPublic =
            status == 'not_public' && row['attested'] == true;
        final nextMs = now()
            .add(Duration(
                hours: notPublic
                    ? 24
                    : 0,
                minutes: notPublic ? 0 : 15))
            .millisecondsSinceEpoch;
        await state.write('receipt:${q.id}', {
          ...row.cast<String, Object?>(),
          '_source_report_id': q.event['source_report_id'],
          '_next_poll_ms': nextMs,
          // 인계 정보 (P2-A handoff): 소유 lane·generation namespace를
          // _ReceiptQuery가 들고 오므로 처리 worker와 무관하게 정확하다.
          // 복구 batch는 원본 batch에서, 신규 event는 생성 worker에서,
          // due 재조회는 저장된 값에서 가져온다.
          '_head_namespace': q.headNamespace,
        });
        if (published) {
          await state.remove('receipt_due:${q.id}');
        } else {
          await state.write('receipt_due:${q.id}', {'ms': nextMs});
        }
        final bucket = published
            ? 'published'
            : (notPublic ? 'not_public' : 'waiting');
        final key = repolled ? 'repolled_$bucket' : bucket;
        result[key] = (result[key] ?? 0) + 1;
      }
    }
  }

  Future<void> _pollDueReceipts(
    Map<String, int> result,
    String datasetKey,
  ) async {
    final nowMs = now().millisecondsSinceEpoch;
    final due = (await state.entries('receipt_due:')).entries.toList()
      ..sort((a, b) => ((a.value['ms'] as int? ?? 0))
          .compareTo(b.value['ms'] as int? ?? 0));
    final queries = <_ReceiptQuery>[];
    for (final entry in due) {
      if (queries.length >= 20) break;
      if ((entry.value['ms'] as int? ?? 0) > nowMs) break;
      final id = entry.key.substring('receipt_due:'.length);
      final row = await state.read('receipt:$id');
      if (row == null || row['state'] == 'published') {
        if (row != null) await state.remove(entry.key);
        continue;
      }
      final sourceId = row['_source_report_id'] as String?;
      if (sourceId == null) continue;
      // 인계된 namespace로 정확한 lane·세대 head를 찾는다 (P2-A handoff).
      // campaign receipt_due도 일반 due worker가 소비할 수 있다.
      // owner/dataset/local은 공유 scope로, event identity는 event_id로,
      // generation 경계는 namespace로 유지된다. 기록이 없는 옛 행은
      // normal lane 것으로 본다.
      final storedNs = row['_head_namespace'];
      final ns = storedNs is String ? storedNs : headNamespace;
      final head = await state.read('head:$ns$sourceId');
      final event = (head?['event'] as Map?)?.cast<String, Object?>();
      if (event == null || event['event_id'] != id) continue;
      await fence();
      final ack = await state.read('ack:$id');
      final ackRow = ack == null
          ? null
          : ((ack['results'] as List).single as Map);
      if (ackRow == null || ackRow['status'] == 'rejected') continue;
      queries.add(_ReceiptQuery(
        id: id,
        event: event,
        receiptId: ackRow['receipt_id'] as String,
        headNamespace: ns,
      ));
    }
    await _pollReceipts(result, datasetKey, queries, repolled: true);
  }
}

class _ReceiptQuery {
  const _ReceiptQuery(
      {required this.id,
      required this.event,
      required this.receiptId,
      required this.headNamespace});
  final String id;
  final Map<String, Object?> event;
  final String receiptId;

  /// 이 receipt가 속한 lane·generation head namespace (P2-A handoff).
  /// fresh 조회는 소유 batch·worker에서, due 조회는 저장된 인계 정보에서
  /// 가져온다.
  final String headNamespace;
}
