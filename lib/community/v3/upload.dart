import 'frozen_read_validation.dart';
import 'state_due_sql.dart';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor, Transaction;

import 'dart:convert';
import 'dart:async' show TimeoutException;
import 'dart:io' show SocketException;
import 'dart:typed_data';

import 'package:http/http.dart' show ClientException;
import '../auth/auth_commit_fence.dart' show AuthFreshSharingRequired;

import '../attestation/session_contract.dart';
import '../attestation/upload_session_cache.dart';
import '../community_store.dart' show newUuidV4;
import '../diagnostics/runtime_diagnostics.dart';
import 'client.dart';
import 'persistence.dart';
import 'wire.dart';
import 'settlement.dart';
import 'metadata.dart';
import 'retired_product_origins.dart';
import 'legacy_outbox.dart';
import 'product_authority.dart';
import 'source_queue.dart' show V3OutboxDrain, v3FinalSourceStates;
import 'binding_recovery.dart';
import 'ownership_pending.dart';
import '../ownership/upload_gate.dart';
export 'settlement.dart';

// contracts/community-ingest-v3/event.schema.json
const maxV3SourceRevision = 9007199254740991;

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
    this.currentWithPermit,
    this.renewUploadLease,
    required this.runId,
    this.headNamespace = '',
    this.renewRejectedSession = false,
    this.journalEvidence,
    this.legacyRevisionFloor,
    this.legacyCurrent,
    // Historical source compatibility only. No product object is retained or
    // consumed; CONTROL removes its callers with the retired product runners.
    Object? challenge,
    this.legacySelection,
    this.ownershipRules,
    this.freshnessCheckpoint,
    this.recoverSuperseded,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  /// D88 local rules (own exclusions, owed re-read revision floors). Null =
  /// read them from the current auth unit's applied snapshot, if any.
  final Future<OwnershipLocalRules?> Function()? ownershipRules;
  final Future<void> Function()? freshnessCheckpoint;
  final Future<V3OutboxDrain?> Function(DateTime)? recoverSuperseded;
  final Future<Map<String, Object?>?> Function(Map<String, Object?> input)?
  journalEvidence;
  final Future<int> Function(
    String sourceReportId,
    Map<String, Object?> binding, {
    DatabaseExecutor? executor,
  })?
  legacyRevisionFloor;
  final Future<bool> Function(DatabaseExecutor)? legacyCurrent;

  final LegacySelectionExecutor? legacySelection;
  final bool renewRejectedSession;
  final V3Api api;
  final V3State state;
  final Future<IssuedUploadSession> Function() session;
  final Future<int> Function(String sessionId) sequence;
  final Future<Uint8List> Function(Uint8List) sign;
  final Future<bool> Function() current;

  /// S2′: native-permitted renewal before signing (the old current()). Null
  /// keeps [current] (tests and callers without a separate permit check).
  final Future<bool> Function()? currentWithPermit;

  /// S2′: the upload lease renewal a write that follows [fence] runs inside
  /// its own write transaction (0 rows: `context_mismatch`, as [fence] threw).
  final Future<bool> Function(Transaction tx)? renewUploadLease;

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

  /// [fence] with the native write permit (before signing, S2′).
  Future<void> _fenceWithPermit() async {
    final check = currentWithPermit ?? current;
    if (!await check()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
  }

  /// A write that follows [fence]: it renews the upload lease in its own
  /// transaction (S2′ rule — every write right after a fence()).
  Future<T> _fenced<T>(Future<T> Function() write) {
    final renew = renewUploadLease;
    return renew == null
        ? write()
        : NormalProductAuthority.renewingUploadLease(renew, write);
  }

  /// D88 reupload floors for this run (source key -> minimum source revision).
  Map<String, OwnershipOwedReupload> _reuploadOwed = const {};
  RetiredProductOrigins? _retiredOrigins;

  Future<Map<String, Object?>> event(
    Map<String, Object?> rawEvent, {
    Map<String, Object?>? binding,
    // Campaign lane은 journal에서 검증한 revision을 그대로 싣는다.
    // head가 있으면 revision·content가 같은 때만 재사용하고,
    // 다르면 덮어쓰지 않고 실패한다 (호출자는 unresolved로 둔다).
    int? revisionOverride,
  }) async {
    if (headNamespace.isNotEmpty ||
        revisionOverride != null ||
        RetiredProductOrigins.productEvent(rawEvent)) {
      throw StateError('feature_retired');
    }
    final rawMap = rawEvent['raw'];
    final rawSha = rawMap is Map ? rawMap['sha256'] : null;
    final suppSha = rawEvent['supplement_sha256'];
    final sourceId = rawEvent['source_report_id'];
    if (sourceId is! String ||
        sourceId.isEmpty ||
        rawSha is! String ||
        suppSha is! String ||
        (binding != null && binding.values.any((v) => v == null))) {
      throw StateError('unresolved');
    }
    final candidate = await journalEvidence?.call(rawEvent);
    final evidence =
        candidate?['raw_sha256'] == rawSha &&
            candidate?['supplement_sha256'] == suppSha
        ? compactV3JournalEvidence(candidate!)
        : null;
    // guard 조회는 새 UUID/revision 할당 전에 수행한다 (v3 §3.1).
    // candidate revision을 올린 사실은 새 관측의 근거가 아니다.
    {
      final guardKey = quarantineGuardKey(
        sourceReportId: sourceId,
        rawSha256: rawSha,
        supplementSha256: suppSha,
        connectionId: binding?['connection_id'],
        consentGrantId: binding?['consent_grant_id'],
        writerEpoch: binding?['writer_epoch'],
      );
      if (binding == null) {
        for (final candidate in (await state.entries('qguard:')).values) {
          if (candidate['source_report_id'] == sourceId &&
              candidate['raw_sha256'] == rawSha &&
              candidate['supplement_sha256'] == suppSha &&
              await state.read(guardKey) == null) {
            throw StateError('unresolved');
          }
        }
      }
      final guard = await state.read(guardKey);
      if (guard != null) {
        // 검증된 새 관측 예외: 같은 source의 다른 content가 격리 이후
        // attested로 확인됐을 때만 신규 intent를 허용한다. 단순히 현재
        // input과 raw가 같거나 나중에 ACK를 읽었다는 사실을 증거로 삼지
        // 않는다. journal revision 증거는 선택 행과 content 결합까지 확인
        // 하는 쪽에서 다룬다 (v3 §3a).
        final unresolved = await v3UnresolvedIntents(state, guardKey);
        if (unresolved.isEmpty) {
          // I8: an inconsistent summary is not proof of release.
          throw StateError('quarantined');
        }
        final receipts = await state.entries('receipt:');
        final tracking = await state.entries('tracking:');
        // I2: EVERY unresolved intent must admit the proposed new intent.
        for (final barrier in unresolved.values) {
          final atMs = barrier['quarantined_at_ms'];
          var verified = false;
          if (atMs is int) {
            verified = hasVerifiedNewerObservation(
              receiptRows: receipts.values,
              sourceReportId: sourceId,
              rawSha256: rawSha,
              supplementSha256: suppSha,
              quarantinedAtMs: atMs,
              binding: binding,
              trackingRows: tracking,
            );
          }
          final oldJournal = barrier['journal_revision'];
          final newJournal = evidence?['journal_revision'];
          final oldGeneration = barrier['campaign_generation'];
          final generation = int.tryParse(
            headNamespace.split(':').elementAtOrNull(1) ?? '',
          );
          if (oldJournal is int &&
              newJournal is int &&
              newJournal > oldJournal &&
              revisionOverride == newJournal &&
              generation != null &&
              (oldGeneration is! int || generation > oldGeneration) &&
              evidence?['raw_sha256'] == rawSha &&
              evidence?['supplement_sha256'] == suppSha) {
            verified = true;
          }
          if (!verified) {
            throw StateError('quarantined');
          }
        }
      }
    }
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
    final normalHead = headNamespace.isEmpty
        ? head
        : await state.read('head:${rawEvent['source_report_id']}');
    final normalRev = (normalHead?['revision'] as int?) ?? 0;
    var floor = sharedMax > normalRev ? sharedMax : normalRev;
    final headRev = (head?['revision'] as int?) ?? 0;
    final bindingHash = binding == null ? null : v3Hash(binding);
    // Only the current observation can be reused: A -> B -> A is revision 3.
    // Ownership is immutable too; a rebind gets a new event, never a rewritten one.
    // 같은 바이트의 멱등 재전송은 floor와 무관하게 같은 event를 돌려준다:
    // 이미 서버가 아는 revision을 다시 만드는 것이 아니라 재사용이므로
    // 뒤로 가지 않는다.
    final h = head;
    final oldId = (h?['event'] as Map?)?['event_id'];
    final repaired =
        oldId is String && await state.read('repair:$oldId') != null;
    final foreignOrigin =
        oldId is String &&
        !(_retiredOrigins ??= await RetiredProductOrigins.read(
          state,
        )).allows(oldId);
    // An owed re-read (award_to_b) needs a FRESH event (new event_id) at a
    // revision >= the requirement, once per requirement revision. A prior
    // rejected event of equal content must not be replayed. After that, the
    // normal head reuse keeps resends idempotent.
    final owed = revisionOverride == null
        ? _reuploadOwed[v3SourceKey(sourceId)]
        : null;
    final owedMarker = owed == null ? null : 'reupload_event:${owed.token}';
    final needsFresh = owed != null && await state.read(owedMarker!) == null;
    var supersededForNewObservation = false;
    if (headNamespace.isEmpty &&
        oldId is String &&
        h?['content'] == content &&
        !needsFresh &&
        !foreignOrigin &&
        candidate?['_lineage_changed'] != true &&
        revisionOverride == null) {
      final held = await state.read('$v3OwnershipUnconfirmed$oldId');
      if (held != null &&
          (evidence == null ||
              (held['journal_event_id'] == evidence['journal_event_id'] &&
                  held['journal_revision'] == evidence['journal_revision']))) {
        return (h!['event'] as Map).cast<String, Object?>();
      }
    }
    if (headNamespace.isEmpty &&
        oldId is String &&
        h?['content'] == content &&
        !needsFresh &&
        !foreignOrigin &&
        candidate?['_lineage_changed'] != true &&
        revisionOverride == null) {
      final tracking = await state.read('tracking:$oldId');
      if (v3ServerSupersededTrackingCandidate(tracking)) {
        final original = tracking?['observation'];
        final sameObservation =
            evidence == null ||
            original is Map &&
                original['journal_event_id'] == evidence['journal_event_id'] &&
                original['journal_revision'] == evidence['journal_revision'];
        if (sameObservation) {
          if (await validatedV3ServerSuperseded(
                state,
                oldId,
                tracking: tracking,
              ) ==
              null) {
            throw StateError('unresolved');
          }
          return (h!['event'] as Map).cast<String, Object?>();
        }
        supersededForNewObservation = true;
      }
    }
    if (!supersededForNewObservation &&
        !repaired &&
        !foreignOrigin &&
        !needsFresh &&
        candidate?['_lineage_changed'] != true &&
        h != null &&
        h['content'] == content &&
        h['binding'] == bindingHash &&
        h['event'] is Map &&
        (rawEvent['client_observation_sha256'] == null ||
            (h['event'] as Map)['client_observation_sha256'] ==
                rawEvent['client_observation_sha256'])) {
      if (revisionOverride != null && h['revision'] != revisionOverride) {
        throw StateError('campaign_head_revision_mismatch');
      }
      // 격리 marker가 있는 head 적중 시 전송용 재사용을 거부한다.
      // 동일 content 신규 input은 head가 격리 head가 아닐 때만 정상 규칙으로
      // 새 id·floor+1을 받는다. 같은 event의 부활은 없고, 옛 event는 계속
      // inactive이며 marker 해제는 명시적 repair 또는 M1d 검증 resolution만으로
      // 한다 (v3 §3.5, §2 Skip).
      final headEvent = (h['event'] as Map);
      final headId = headEvent['event_id'];
      if (headId is String && await v3IsInactive(state, headId)) {
        throw StateError('quarantined');
      }
      // An old unlinked head (delivered before its journal witness existed)
      // must not be reused for a re-queued observation: reusing it would keep
      // `journal_event_id` null on the new delivery and loop forever. Fall
      // through to a fresh witnessed event at floor + 1 instead.
      var unlinkedHead = false;
      if (headNamespace.isEmpty && evidence != null && headId is String) {
        final witness = await state.read('observation:$headId');
        unlinkedHead =
            witness == null ||
            witness['journal_event_id'] == null ||
            witness['journal_revision'] == null;
      }
      if (!unlinkedHead) {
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
    }
    if (head != null && revisionOverride != null) {
      // 기존 head와 다른 revision·content: 덮어쓰지 않는다.
      throw StateError('campaign_head_conflict');
    }
    if (headNamespace.isEmpty && revisionOverride == null && binding != null) {
      final backing = state;
      final legacy = await legacyRevisionFloor?.call(
        sourceId,
        binding,
        executor: backing is SqlBacked ? (backing as SqlBacked).executor : null,
      ) ?? 0;
      if (legacy > floor) floor = legacy;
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
      if (owed != null && BigInt.from(revision) < owed.floor) {
        if (owed.floor > BigInt.from(maxV3SourceRevision)) {
          throw StateError('unresolved');
        }
        revision = owed.floor.toInt();
      }
      if (revision > maxV3SourceRevision) {
        throw StateError('unresolved');
      }
    }
    final row = {
      ...rawEvent,
      'event_id': newUuidV4(),
      'source_revision': revision,
    };
    await fence();
    await writeV3Metadata(state, 'observation:${row['event_id']}', {
      'created_at_ms': now().millisecondsSinceEpoch,
      'source_report_id': sourceId,
      'raw_sha256': rawSha,
      'supplement_sha256': suppSha,
      'source_revision': revision,
      if (binding != null) 'binding': compactV3Binding(binding),
      ...?evidence,
      'campaign_generation': int.tryParse(
        headNamespace.split(':').elementAtOrNull(1) ?? '',
      ),
      if (headNamespace.isNotEmpty) 'head_namespace': headNamespace,
      if (campaignAttemptOfNamespace(headNamespace) > 1)
        'attempt_seq': campaignAttemptOfNamespace(headNamespace),
    });
    await _fenced(
      () => state.write(headKey, {
        'revision': revision,
        'content': content,
        'binding': bindingHash,
        'event': row,
      }),
    );
    if (owedMarker != null) {
      await state.write(owedMarker, {'event_id': row['event_id']});
    }
    final nextMax = revision > sharedMax ? revision : sharedMax;
    if (nextMax != sharedMax) {
      await state.write('rev:${rawEvent['source_report_id']}', {
        'max': nextMax,
      });
    }
    return row;
  }

  /// I4/I6/I7: validate the old link while holding the local transaction,
  /// before event() can write H/O/F. Link I/O failure is a different outcome:
  /// keep the permitted write-ahead checkpoint, roll back all link writes.
  Future<Map<String, Object?>?> _selectAndLink(
    Map<String, Object?> input,
    List<V3QueueObservation> observations,
    Map<String, Object?>? binding,
    int? revisionOverride,
  ) async {
    final items = observations.where((item) => item.matches(input)).toList();
    if (items.isEmpty) {
      return event(input, binding: binding, revisionOverride: revisionOverride);
    }
    final evidence = await journalEvidence?.call(
      input,
    ); // no external DB calls inside tx
    await fence();
    Object? linkFailure;
    Map<String, Object?>? selected;
    try {
      selected = await _fenced(
        () => v3Atomic<Map<String, Object?>?>(state, (tx) async {
          final head = await tx.read(
            'head:$headNamespace${input['source_report_id']}',
          );
          final headEvent = head?['event'];
          final content = v3Hash({
            'source_report_id': input['source_report_id'],
            'raw_sha256': (input['raw'] as Map?)?['sha256'],
            'supplement_sha256': input['supplement_sha256'],
          });
          for (final item in items) {
            final previous = await tx.read(
              'intent_item:${v3Hash(item.scope)}:${item.itemId}',
            );
            if (previous == null) continue;
            if (previous['identity'] != item.identity ||
                previous['source_id'] != item.sourceId ||
                previous['event_id'] is! String) {
              return null;
            }
            final oldId = previous['event_id'];
            final replacement =
                await tx.read('superseded:$oldId') != null ||
                await tx.read('repair:$oldId') != null;
            if (!replacement &&
                (headEvent is! Map ||
                    headEvent['event_id'] != oldId ||
                    head?['content'] != content ||
                    head?['binding'] !=
                        (binding == null ? null : v3Hash(binding)) ||
                    (revisionOverride != null &&
                        head?['revision'] != revisionOverride))) {
              return null;
            }
          }
          final legacyReservations = await LegacyOutbox.reservationsFor(
            tx,
            items.map((item) => item.itemId),
            allowMigration: legacySelection == null && legacyCurrent != null,
          );
          final legacyReserved = legacyReservations.isNotEmpty;
          if (legacyReserved && legacySelection != null) {
            throw const _LegacySelectionRequired();
          }
          if (legacyReserved &&
              (tx is! SqlV3State ||
                  legacyCurrent == null ||
                  !await legacyCurrent!(tx.db))) {
            throw const V3Failure(
              'legacy_auth_fence_unavailable',
              retryable: true,
            );
          }
          final selector = V3Upload(
            api: api,
            state: tx,
            session: session,
            sequence: sequence,
            sign: sign,
            current: () async => true,
            runId: runId,
            headNamespace: headNamespace,
            now: now,
            journalEvidence: (_) async => evidence,
            legacyRevisionFloor: legacyRevisionFloor,
            legacyCurrent: legacyCurrent,
          ).._reuploadOwed = _reuploadOwed;
          selector._retiredOrigins = _retiredOrigins;
          Map<String, Object?> e;
          try {
            e = await selector.event(
              input,
              binding: binding,
              revisionOverride: revisionOverride,
            );
          } on StateError catch (error) {
            if ([
              'quarantined',
              'unresolved',
              'campaign_head_conflict',
              'campaign_head_revision_mismatch',
              'campaign_revision_stale',
            ].contains(error.message)) {
              throw _SelectionDeferred(error);
            }
            rethrow;
          }
          final id = e['event_id'] as String;
          if (await tx.read('$v3OwnershipUnconfirmed$id') != null) return e;
          if (v3ServerSupersededTrackingCandidate(
            await tx.read('tracking:$id'),
          )) {
            // Only pre-existing links can be handed off from a closed request.
            // A different queue UUID is not an observation or origin witness.
            return null;
          }
          if (tx is SqlV3State) {
            await tx.db.execute('SAVEPOINT v3_intent_links');
          }
          try {
            for (final item in items) {
              await writeV3Metadata(
                tx,
                'intent_item:${v3Hash(item.scope)}:${item.itemId}',
                {
                  ...item.toJson(),
                  'event_id': id,
                  'source_revision': e['source_revision'],
                },
              );
            }
            await LegacyOutbox.bindSelected(
              tx,
              e,
              items.map((item) => item.itemId),
              reservations: legacyReservations,
            );
            if (legacyReserved &&
                (tx is! SqlV3State || !await legacyCurrent!(tx.db))) {
              throw const V3Failure('context_mismatch', retryable: false);
            }
            if (tx is SqlV3State) {
              await tx.db.execute('RELEASE SAVEPOINT v3_intent_links');
            }
          } catch (error) {
            if (tx is! SqlV3State) rethrow;
            await tx.db.execute('ROLLBACK TO SAVEPOINT v3_intent_links');
            await tx.db.execute('RELEASE SAVEPOINT v3_intent_links');
            if (legacyReserved) {
              rethrow; // M3 reserved event/H/links roll back together.
            }
            linkFailure = error;
          }
          return e;
        }),
      );
    } on _LegacySelectionRequired {
      return legacySelection!.select((guarded, authority) {
        final selector = V3Upload(
          api: api,
          state: guarded,
          session: session,
          sequence: sequence,
          sign: sign,
          current: () async => true,
          runId: runId,
          headNamespace: headNamespace,
          now: now,
          journalEvidence: (_) async => evidence,
          legacyRevisionFloor: legacyRevisionFloor,
          legacyCurrent: authority.current,
        ).._reuploadOwed = _reuploadOwed;
        selector._retiredOrigins = _retiredOrigins;
        return selector._selectAndLink(
          input,
          observations,
          binding,
          revisionOverride,
        );
      });
    } on _SelectionDeferred catch (deferred) {
      throw deferred.original;
    }
    if (linkFailure != null) throw const V3StorageWait();
    return selected;
  }

  Future<V3UploadResult> run({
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
    List<V3QueueObservation> observations = const [],
    String? accountId,
  }) async {
    if (purpose != 'upload' ||
        headNamespace.isNotEmpty ||
        campaignGeneration != null ||
        manifestVersion != null ||
        revisionOverrides != null) {
      throw const V3Failure('feature_retired', retryable: false);
    }
    final wireTrigger = v3WireUploadTrigger(trigger);
    try {
      for (var renewal = 0; ; renewal++) {
        var envelopeRenewalExhausted = false;
        final result = V3UploadResult();
        try {
          return await _run(
            inputs: inputs,
            version: version,
            trigger: wireTrigger,
            datasetKey: datasetKey,
            binding: binding,
            purpose: purpose,
            campaignGeneration: campaignGeneration,
            manifestVersion: manifestVersion,
            revisionOverrides: revisionOverrides,
            pollStoredReceipts: pollStoredReceipts,
            observations: observations,
            accountId: accountId,
            onEnvelopeRenewalExhausted: () => envelopeRenewalExhausted = true,
            result: result,
          );
        } on AuthFreshSharingRequired {
          if (freshnessCheckpoint == null) rethrow;
          result['yielded_for_fresh_status'] = 1;
          return result;
        } on V3Failure catch (error) {
          if (envelopeRenewalExhausted ||
              !renewRejectedSession ||
              renewal != 0 ||
              !uploadSessionRejected(
                error.code,
                status: error.httpStatus,
                mode: error.mode,
              )) {
            rethrow;
          }
          // Session preparation can fail before an envelope is signed.
          // Retry preparation once; signed envelopes renew inside _run.
        }
      }
    } on V3Failure catch (error) {
      if ((error.retryable || error.queueHold) &&
          error.code != 'cooldown' &&
          !const {
            'ownership_blocked',
            'ownership_rebuild_required',
            'ownership_refresh_required',
          }.contains(error.code)) {
        try {
          await state.write('retry', {
            'after_ms': now().add(error.retryAfter).millisecondsSinceEpoch,
          });
        } on AuthFreshSharingRequired {
          rethrow;
        } catch (writeError) {
          // A failed retry write is the immediate blocker, but it must not
          // discard the original failure or its back-off. Both closed codes
          // and the original retryAfter travel with the typed wait.
          final wait = V3StorageWait(
            original: RuntimeDiagnostics.uploadErrorCode(error),
            cause: RuntimeDiagnostics.uploadErrorCode(writeError),
            retryAfter: error.retryAfter,
          );
          RuntimeDiagnostics.uploadStall(
            UploadStallPhase.v3Execution,
            code: wait.code,
            error: wait,
            originalCode: wait.original,
            causeCode: wait.cause,
          );
          throw wait;
        }
      }
      rethrow;
    }
  }

  /// D90: the revision signed into every NEW envelope. null = hold (no
  /// applied complete snapshot / refresh pending): nothing is signed. A
  /// transport that is not ownership-aware (tests/tools) has no gate to ask.
  Future<AppliedPin?> _signingPin() async {
    final a = api as Object;
    if (a is OwnershipRulesV3Api) return a.signingPin();
    return const AppliedPin('0', '');
  }

  Future<OwnershipLocalRules?> _resolveRules() async {
    if (ownershipRules != null) return ownershipRules!();
    final a = api as Object;
    if (a is OwnershipRulesV3Api) {
      return a.localOwnershipRules();
    }
    return OwnershipUploadGate.forCurrentUnit()?.localRules();
  }

  Future<V3UploadResult> _run({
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
    List<V3QueueObservation> observations = const [],
    String? accountId,
    required void Function() onEnvelopeRenewalExhausted,
    required V3UploadResult result,
  }) async {
    await freshnessCheckpoint?.call();
    await fence();
    V3Failure? ownershipHold;
    // Local-only settlement/idle discovery must not fetch a snapshot/session.
    // Pending batches and due receipts still enter the same ownership gates.
    final at = now();
    final due = inputs.isEmpty
        ? await v3NextDue(
            state,
            now: at,
            ownershipRevision: (await _signingPin())?.acr,
            ownershipScope: _ownershipScope(),
          )
        : at;
    final networkDue = due != null && !due.isAfter(at);
    if (networkDue && api is OwnershipAwareV3Api) {
      try {
        await (api as OwnershipAwareV3Api).checkOwnership({
          'connection_id': binding?['connection_id'],
        }, refresh: false);
      } on V3Failure catch (error) {
        if (error.code != 'ownership_blocked' ||
            !error.queueHold ||
            purpose == 'campaign') {
          rethrow;
        }
        ownershipHold = error;
      }
    }
    // D88: rules are read AFTER the ownership check so a release/refresh done
    // by it (new exclusions, owed re-reads) governs this very run, then
    // exclusions leave the inputs before any event/head/ACK exists (all lanes).
    // The ONE entrance for the own snapshot of an allowed account on the lane:
    // none applied / stale => one ownership-status read (cold Worker/wake units
    // have no foreground status before them). Failure keeps the old state.
    if (networkDue && ownershipRules == null && api is OwnershipRulesV3Api) {
      await (api as OwnershipRulesV3Api).refreshOwnershipRulesIfDue();
    }
    final transport = api is V3Http ? api as V3Http : null;
    final control = await transport?.ownershipUploadGate?.read();
    await _fenced(
      () => reconcileV3OwnershipPending(
        state,
        dataset: datasetKey,
        owner: accountId,
        grant: binding?['consent_grant_id'],
        controlRevision: control?.revision,
        blocked: control?.blocked == true,
      ),
    );
    var rules = await _resolveRules();
    _reuploadOwed = rules?.owed ?? const {};
    if (rules != null && rules.excluded.isNotEmpty) {
      inputs = [
        for (final input in inputs)
          if (!rules.holds(input['source_report_id'])) input,
      ];
    }
    final unconfirmed = <String>{};
    final heldOrigins = <String>{};
    await for (final entry in v3Entries(state, v3OwnershipUnconfirmed)) {
      final held = entry.value;
      if (held['awaiting_renewal'] != true &&
          held['dataset_key'] == datasetKey &&
          (accountId == null || held['account_id'] == accountId) &&
          (binding == null ||
              held['consent_grant_id'] == binding['consent_grant_id'])) {
        final id = entry.key.substring(v3OwnershipUnconfirmed.length);
        heldOrigins.add(id);
        final original = held['receipt_confirmed'] == true
            ? await v3HeldOriginal(state, id)
            : null;
        if (original == null ||
            validatedRecoveredReceipt(
                  original,
                  await state.read('binding_recovery:$id'),
                  id,
                ) ==
                null) {
          unconfirmed.add(id);
        }
      }
    }
    result['ownership_unconfirmed'] = unconfirmed.length;
    final retiredOrigins = await RetiredProductOrigins.read(state);
    _retiredOrigins = retiredOrigins;
    bool eventAllowed(String id) => retiredOrigins.allows(id);
    final settled = <String>{};
    Future<bool> networkAllowed() async =>
        ((await state.read('retry'))?['after_ms'] as int? ?? 0) <=
        now().millisecondsSinceEpoch;
    final step = RuntimeDiagnostics.uploadStep;
    // A segment interrupted before its tail must not starve prior ACKs.
    if (freshnessCheckpoint != null &&
        await networkAllowed() &&
        await _hasDueReceipt()) {
      await freshnessCheckpoint?.call();
      await _pollDueReceipts(
        result,
        datasetKey,
        pollStoredReceipts: pollStoredReceipts,
        eventAllowed: eventAllowed,
        oneChunk: true,
      );
    }

    Future<void> settle(
      V3QueueObservation item,
      String id,
      String kind,
      String reference,
    ) async {
      final row = V3Settlement(
        observation: item,
        eventId: id,
        kind: kind,
        reference: reference,
      );
      await v3Atomic(
        state,
        (tx) => writeV3Metadata(
          tx,
          'settlement:${v3Hash(item.scope)}:${item.itemId}',
          row.toJson(),
        ),
      );
      if (settled.add(item.itemId)) result.settlements.add(row);
    }

    Future<void> settleEvent(
      V3State tx,
      Map<String, Object?> e,
      String id,
      String kind,
      String reference, {
      Set<V3QueueObservation>? written,
    }) async {
      for (final item in observations.where((item) => item.matches(e))) {
        final link = await tx.read(
          'intent_item:${v3Hash(item.scope)}:${item.itemId}',
        );
        if (link?['event_id'] != id ||
            link?['identity'] != item.identity ||
            link?['source_id'] != item.sourceId) {
          continue;
        }
        final handoff = 'handoff:$id:${v3Hash(item.scope)}:${item.itemId}';
        await writeV3Metadata(tx, handoff, {
          ...item.toJson(),
          'event_id': id,
          'kind': kind,
          'reference': reference,
        });
        await writeV3Metadata(
          tx,
          'settlement:${v3Hash(item.scope)}:${item.itemId}',
          V3Settlement(
            observation: item,
            eventId: id,
            kind: kind,
            reference: reference,
          ).toJson(),
        );
        if (written != null &&
            link?['scope'] == item.scope &&
            link?['item_id'] == item.itemId &&
            link?['state'] == item.state &&
            link?['source_revision'] == e['source_revision']) {
          written.add(item);
        }
      }
    }

    for (final id in heldOrigins) {
      final body = await v3HeldOriginal(state, id);
      if (body == null ||
          !eventAllowed(id) ||
          await state.read('ownership_conflict:$id') != null) {
        continue;
      }
      final cached = await state.read('ack:$id');
      final inspection = await _decide(
        id,
        body,
        cached,
        datasetKey,
        compactV3Binding(body),
        accountId,
      );
      final ack = inspection.kind == 'finalize'
          ? cached
          : inspection.kind == 'resend'
          ? await _heldLateAck(id, body)
          : null;
      if (ack == null) continue;
      final active = await state.read('batch:$id');
      final completed = active == null
          ? await _finalizeHeldRenewal(id, body, ack, cached, settleEvent)
          : v3Hash(active) == v3Hash(body) &&
                await _finalize(
                  id,
                  body,
                  ack,
                  settleEvent,
                  freshAck: cached == null,
                );
      if (completed) {
        unconfirmed.remove(id);
        if (v3SupersededAckCandidate(ack)) {
          result.completedEvents.add(id);
          result['superseded'] = result['superseded']! + 1;
        } else if (v3SingleAckRow(ack)?['status'] != 'rejected') {
          result.completedEvents.add(id);
          result['acked'] = result['acked']! + 1;
        }
      }
    }
    result['ownership_unconfirmed'] = unconfirmed.length;
    if (ownershipHold != null) {
      // Upload restriction does not hide already stored ACK/receipt evidence.
      // Read-only receipt queries remain bounded and no new event is selected.
      await _repairReceiptWork();
      if (((await state.read('retry'))?['after_ms'] as int? ?? 0) <=
          now().millisecondsSinceEpoch) {
        await _pollDueReceipts(
          result,
          datasetKey,
          pollStoredReceipts: pollStoredReceipts,
          eventAllowed: retiredOrigins.allows,
        );
        if (await _probeHeldReceipt(
          unconfirmed,
          datasetKey,
          binding,
          trigger,
        )) {
          result['ownership_unconfirmed'] = unconfirmed.length;
        }
      }
      result['ownership_blocked'] = 1;
      return result;
    }
    Future<Map<String, Object?>?> loadSettlement(
      V3QueueObservation item,
    ) async {
      final saved = await state.read(
        'settlement:${v3Hash(item.scope)}:${item.itemId}',
      );
      if (saved == null ||
          saved['identity'] != item.identity ||
          saved['scope'] != item.scope ||
          saved['item_id'] != item.itemId ||
          saved['source_id'] != item.sourceId) {
        return null;
      }
      if (item.state == 'ready') {
        final link = await state.read(
          'intent_item:${v3Hash(item.scope)}:${item.itemId}',
        );
        if (link?['event_id'] != saved['event_id'] ||
            link?['identity'] != item.identity ||
            link?['source_id'] != item.sourceId) {
          return null;
        }
        if (saved['kind'] == 'serverSuperseded') {
          if (saved['event_id'] is! String ||
              saved['reference'] is! String ||
              saved['state'] != item.state ||
              !await matchesV3ServerSupersededSettlement(
                state,
                V3Settlement.fromJson(saved),
              )) {
            return null;
          }
        }
      } else if (!v3FinalSourceStates.contains(item.state) ||
          saved['kind'] != 'finalNonDelivery') {
        return null;
      }
      return saved;
    }

    // Durable settlements are rediscovered before any HTTP after a caller crash.
    for (final item in observations) {
      final saved = await loadSettlement(item);
      if (saved != null) {
        result.settlements.add(V3Settlement.fromJson(saved));
        settled.add(item.itemId);
      } else if (v3FinalSourceStates.contains(item.state)) {
        // Final non-delivery rows are supplied only by the verified drain.
        await fence();
        await settle(item, '', 'finalNonDelivery', 'source:${item.identity}');
      }
    }
    final events = <String, Map<String, Object?>>{};
    final renewalOrigins = <String, Map<String, Object?>>{};
    final waitingSources = <String>{};
    final countedInactive = <String>{};
    final deferredBinding =
        <
          ({String id, Map<String, Object?> body, Map<String, Object?>? event})
        >[];
    Future<void> recoverBinding(
      String id,
      Map<String, Object?> body,
      Map<String, Object?>? originalEvent,
    ) async {
      await freshnessCheckpoint?.call();
      final recovered = await V3BindingRecovery(
        state: state,
        api: api,
        current: current,
        now: now,
      ).resolve(id, dataset: datasetKey, owner: accountId, binding: binding!);
      if (recovered.disposition == V3BindingDisposition.notReceived) {
        await _transition(id, body, await state.read('ack:$id'), (tx) async {
          await tx.write('superseded:$id', body);
          await tx.remove('batch:$id');
        });
      } else {
        final source = originalEvent?['source_report_id'];
        final changedBytes = inputs.any(
          (input) =>
              input['source_report_id'] == source &&
              ((input['raw'] as Map?)?['sha256'] !=
                      (originalEvent?['raw'] as Map?)?['sha256'] ||
                  input['supplement_sha256'] !=
                      originalEvent?['supplement_sha256']),
        );
        final head = source is String ? await state.read('head:$source') : null;
        final headEvent = head?['event'];
        final newerHead =
            headEvent is Map &&
            headEvent['event_id'] != originalEvent?['event_id'] &&
            headEvent['source_revision'] is int &&
            originalEvent?['source_revision'] is int &&
            (headEvent['source_revision'] as int) >
                (originalEvent!['source_revision'] as int);
        final owed = source is String
            ? _reuploadOwed[v3SourceKey(source)]
            : null;
        final owedFresh =
            owed != null &&
            await state.read('reupload_event:${owed.token}') == null;
        final changedInput = changedBytes || newerHead || owedFresh;
        if (recovered.disposition == V3BindingDisposition.serverSuperseded) {
          final ack = await state.read('ack:$id');
          if (ack != null &&
              v3SupersededAckCandidate(ack) &&
              await _finalize(id, body, ack, settleEvent)) {
            result.completedEvents.add(id);
            result['superseded'] = result['superseded']! + 1;
          }
          if (source is String && !changedInput) waitingSources.add(source);
          return;
        }
        if (recovered.disposition == V3BindingDisposition.complete &&
            !changedInput &&
            originalEvent != null) {
          await fence();
          await _fenced(
            () => v3Atomic(state, (tx) async {
              final original = await tx.read('batch:$id');
              if (original == null ||
                  validatedRecoveredReceipt(
                        original,
                        await tx.read('binding_recovery:$id'),
                        id,
                      ) ==
                      null) {
                return;
              }
              // This settles only an EXISTING alias of the original event. No
              // ACK, head, identity or current-binding success is manufactured.
              await settleEvent(
                tx,
                originalEvent,
                id,
                'delivered',
                'binding_recovery:$id',
              );
            }),
          );
        }
        if (source is String &&
            (!changedInput ||
                recovered.disposition == V3BindingDisposition.unresolved)) {
          waitingSources.add(source);
        }
        if (recovered.disposition != V3BindingDisposition.complete) {
          result['waiting'] = result['waiting']! + 1;
        }
      }
    }

    await for (final entry in v3Entries(state, 'quarantined:')) {
      final id = entry.key.substring('quarantined:'.length);
      if (entry.value['reason'] == 'ack_batch_mismatch' && eventAllowed(id)) {
        if (await validatedV3ServerSuperseded(state, id) != null) continue;
        if (purpose == 'upload' &&
            headNamespace.isEmpty &&
            binding != null &&
            // Necessary conditions only. The transaction keeps its original
            // checks; this gate just avoids opening a write transaction that
            // can only return false (old binding or a newer head).
            await _canAttemptReclassifyQuarantinedSupersededReadOnly(
              id,
              datasetKey,
              binding,
              accountId,
            ) &&
            await _reclassifyQuarantinedSuperseded(
              id,
              datasetKey,
              binding,
              accountId,
              settleEvent,
            )) {
          result.completedEvents.add(id);
          result['superseded'] = result['superseded']! + 1;
          continue;
        }
      }
      // Read before write: this cleanup transaction only deletes
      // `receipt_due` or rewrites a legacy marker/guard with the same value.
      // When nothing would change, do not open it.
      final hasReceiptDue = await v3KeyPresent(state, 'receipt_due:$id');
      final hasBatch = await v3KeyPresent(state, 'batch:$id');
      var needsWrite = hasReceiptDue;
      if (!needsWrite && !hasBatch) {
        needsWrite =
            await _quarantineMarkerNeedsRepairReadOnly(id, entry.value) ||
            await _needsGuardWriteReadOnly(
              state,
              id,
              sourceReportId: entry.value['source_report_id'] is String
                  ? entry.value['source_report_id'] as String
                  : null,
              rawSha256: entry.value['raw_sha256'],
              supplementSha256: entry.value['supplement_sha256'],
              connectionId: entry.value['connection_id'],
              consentGrantId: entry.value['consent_grant_id'],
              writerEpoch: entry.value['writer_epoch'],
            );
      }
      if (needsWrite) {
        await fence();
        await _fenced(
          () => v3Atomic(state, (tx) async {
            final marker = await tx.read(entry.key);
            if (marker == null) return;
            if (await tx.read('batch:$id') == null) {
              // I3/I8: orphan legacy markers still supply unresolved membership.
              // The repair tombstone is authoritative even without an active batch.
              await quarantineEntry(
                tx,
                keyId: id,
                reason: 'legacy_marker',
                keepExistingMarker: marker['reason'] == 'ack_batch_mismatch',
                sourceReportId: marker['source_report_id'] is String
                    ? marker['source_report_id'] as String
                    : null,
                rawSha256: marker['raw_sha256'],
                supplementSha256: marker['supplement_sha256'],
                connectionId: marker['connection_id'],
                consentGrantId: marker['consent_grant_id'],
                writerEpoch: marker['writer_epoch'],
                observation: (marker['observation'] as Map?)
                    ?.cast<String, Object?>(),
              );
            }
            await tx.remove('receipt_due:$id');
          }),
        );
      }
      countedInactive.add(id);
      result['quarantined'] = result['quarantined']! + 1;
    }
    if (ownershipHold == null && recoverSuperseded != null) {
      final refreshed = await recoverSuperseded!(at);
      if (refreshed != null) {
        rules = await _resolveRules();
        _reuploadOwed = rules?.owed ?? const {};
        inputs = [
          for (final input in refreshed.inputs)
            if (rules?.holds(input['source_report_id']) != true) input,
        ];
        observations = refreshed.observations;
      }
    }
    await for (final entry in v3Entries(state, 'batch:')) {
      await fence();
      final id = entry.key.substring('batch:'.length), body = entry.value;
      if (body['purpose'] == 'campaign') continue;
      final originalEvent = _singleEvent(body);
      // Recovery changes binding policy only. It cannot grant malformed old
      // request bytes permission to make even a receipt HTTP request. Apply
      // the original scope/shape/ACK classifier with the ORIGINAL binding first.
      final originalDecision = await _decide(
        id,
        body,
        await state.read('ack:$id'),
        datasetKey,
        compactV3Binding(body),
        accountId,
      );
      if (heldOrigins.contains(id)) continue;
      if (['resend', 'finalize'].contains(originalDecision.kind) &&
          purpose == 'upload' &&
          headNamespace.isEmpty &&
          binding != null &&
          body['purpose'] == 'upload' &&
          body['consent_grant_id'] == binding['consent_grant_id'] &&
          (body['connection_id'] != binding['connection_id'] ||
              body['writer_epoch'] != binding['writer_epoch']) &&
          !await v3IsInactive(state, id) &&
          eventAllowed(id)) {
        final source = originalEvent?['source_report_id'];
        if (inputs.isNotEmpty && inputs.first['source_report_id'] != source) {
          if (source is String) waitingSources.add(source);
          // A different source's unresolved request cannot put receipt HTTP
          // ahead of this newly saved JSON. Its original obligation remains
          // durable and is recovered below, after fresh sends in THIS run.
          deferredBinding.add((id: id, body: body, event: originalEvent));
        } else {
          await recoverBinding(id, body, originalEvent);
        }
        continue;
      }
      final inactive = await v3IsInactive(state, id);
      final cached = inactive ? null : await state.read('ack:$id');
      final decision = await _decide(
        id,
        body,
        cached,
        datasetKey,
        binding,
        accountId,
      );
      final ev = _singleEvent(body);
      if (decision.kind == 'skip_superseded') {
        if (await v3KeyPresent(state, 'receipt_due:$id')) {
          await state.remove('receipt_due:$id');
        }
        continue;
      }
      if (decision.kind == 'skip') {
        if (countedInactive.add(id)) {
          result['quarantined'] = result['quarantined']! + 1;
        }
        // Skip was decided before decoding. Bounded legacy evidence repair is
        // local only, and cannot authorize sending or re-signing.
        //
        // Read before write: `_quarantine` only rewrites existing evidence and
        // settlements here. When every value is already what it would write,
        // skip both the full `batch:` body read and the write transaction.
        if (await _inactiveBatchQuarantineIsNoOp(id, observations)) continue;
        final original = await state.read('batch:$id') ?? body;
        final originalAck = await state.read('ack:$id');
        await _quarantine(
          id,
          original,
          originalAck,
          'legacy_marker',
          settleEvent,
        );
        continue;
      }
      if (decision.kind == 'quarantine') {
        final moved = await _quarantine(
          id,
          body,
          cached,
          decision.reason!,
          settleEvent,
        );
        if (moved && countedInactive.add(id)) {
          result['quarantined'] = result['quarantined']! + 1;
        }
        continue;
      }
      if (decision.kind == 'supersede') {
        await _transition(id, body, cached, (tx) async {
          await tx.write('superseded:$id', body);
          await tx.remove('receipt_due:$id');
          await tx.remove('batch:$id');
        });
        continue;
      }
      if (decision.kind == 'wait') {
        result['waiting'] = result['waiting']! + 1;
        if (ev?['source_report_id'] is String) {
          waitingSources.add(ev!['source_report_id'] as String);
        }
        continue;
      }
      if (!eventAllowed(id)) {
        result['waiting'] = result['waiting']! + 1;
        if (ev?['source_report_id'] is String) {
          waitingSources.add(ev!['source_report_id'] as String);
        }
        continue;
      }
      if (decision.kind == 'resend' &&
          v3InternalWakeTrigger(body['trigger']) != null) {
        // This exact body could never pass the server's trigger enum. Retain it
        // as the renewal origin before signing a new request for the same event.
        final moved = await _transition(id, body, null, (tx) async {
          if (await tx.read('tracking:$id') != null) {
            throw const V3StorageWait();
          }
          await tx.write('renewal:$id', {
            'body': body,
            'code': InvalidV3UploadTrigger.code,
          });
          await tx.remove('batch:$id');
        });
        if (!moved) result['waiting'] = result['waiting']! + 1;
        continue;
      }
      if (decision.kind == 'finalize') {
        if (!await _finalize(id, body, cached!, settleEvent)) continue;
        if (v3SupersededAckCandidate(cached)) {
          result.completedEvents.add(id);
          result['superseded'] = result['superseded']! + 1;
          continue;
        }
      }
      events[id] = ev!;
    }
    // Definitive session renewal is durable work too. It must not depend on
    // fresh inputs or a mutable head to recover the original event/origin.
    await for (final entry in v3Entries(state, 'renewal:')) {
      final id = entry.key.substring('renewal:'.length);
      if (heldOrigins.contains(id) ||
          await state.read('batch:$id') != null ||
          await v3IsInactive(state, id) ||
          await state.read('ack:$id') != null) {
        continue;
      }
      final saved = entry.value['body'];
      if (saved is! Map) {
        result['waiting'] = result['waiting']! + 1;
        continue;
      }
      final body = saved.cast<String, Object?>();
      if (v3IsOwnershipRenewal(entry.value) &&
          !await _canPrepareOwnershipRenewal(id, body, entry.value, binding)) {
        continue;
      }
      if (body['purpose'] == 'campaign') continue;
      // I10e: session renewal is not evidence that disambiguates a target.
      if (!eventAllowed(id)) {
        result['waiting'] = result['waiting']! + 1;
        final source = _singleEvent(body)?['source_report_id'];
        if (source is String) waitingSources.add(source);
        continue;
      }
      final decision = await _decide(
        id,
        body,
        null,
        datasetKey,
        binding,
        accountId,
      );
      if (decision.kind == 'resend') {
        events[id] = _singleEvent(body)!;
        renewalOrigins[id] = entry.value;
      } else if (decision.kind == 'supersede' ||
          decision.kind == 'quarantine') {
        await fence();
        await _fenced(
          () => v3Atomic(state, (tx) async {
            if (jsonEncode(await tx.read(entry.key)) !=
                jsonEncode(entry.value)) {
              return;
            }
            if (decision.kind == 'supersede') {
              await tx.write('superseded:$id', body);
            } else {
              final observation = await tx.read('observation:$id');
              final e = _singleEvent(body);
              await quarantineEntry(
                tx,
                keyId: id,
                body: body,
                reason: decision.reason!,
                sourceReportId: observation?['source_report_id'] as String?,
                rawSha256: observation?['raw_sha256'],
                supplementSha256: observation?['supplement_sha256'],
                connectionId: body['connection_id'],
                consentGrantId: body['consent_grant_id'],
                writerEpoch: body['writer_epoch'],
                observation: observation,
                quarantinedAtMs: now().millisecondsSinceEpoch,
              );
              if (e != null && e['event_id'] == id) {
                await settleEvent(
                  tx,
                  e,
                  id,
                  'quarantinedDurable',
                  'quarantined:$id',
                );
              }
            }
          }),
        );
      } else {
        result['waiting'] = result['waiting']! + 1;
      }
    }
    // I5/I8: durable completion precedes fresh selection, including head loss.
    for (final item in observations) {
      if (settled.contains(item.itemId)) continue;
      var saved = await loadSettlement(item);
      if (saved == null && item.state == 'ready') {
        final link = await state.read(
          'intent_item:${v3Hash(item.scope)}:${item.itemId}',
        );
        final id = link?['event_id'];
        if (id is String && !await v3IsInactive(state, id)) {
          final tracking = await state.read('tracking:$id');
          final e = tracking?['event'];
          final ackRows = (tracking?['ack'] as Map?)?['results'];
          final superseded = v3ServerSupersededTrackingCandidate(tracking);
          if (e is Map &&
              item.matches(e.cast<String, Object?>()) &&
              ackRows is List &&
              ackRows.length == 1 &&
              ackRows.single is Map &&
              [
                'stored',
                'duplicate',
                'attestation_promoted',
                'stale_ignored',
                'superseded',
                'quarantined',
                'rejected',
              ].contains((ackRows.single as Map)['status'])) {
            await fence();
            await _fenced(
              () => v3Atomic(state, (tx) async {
                if (jsonEncode(await tx.read('tracking:$id')) !=
                        jsonEncode(tracking) ||
                    await v3IsInactive(tx, id) ||
                    superseded &&
                        await validatedV3ServerSuperseded(
                              tx,
                              id,
                              tracking: tracking,
                            ) ==
                            null) {
                  return;
                }
                await settleEvent(
                  tx,
                  e.cast<String, Object?>(),
                  id,
                  superseded ? 'serverSuperseded' : 'delivered',
                  'tracking:$id',
                );
              }),
            );
            saved = await loadSettlement(item);
          }
        }
      }
      if (saved != null && settled.add(item.itemId)) {
        result.settlements.add(V3Settlement.fromJson(saved));
      }
    }
    Future<Map<String, Object?>?> prepareInput(Map<String, Object?> input) async {
      await freshnessCheckpoint?.call();
      await fence();
      // I5/I6: completion excludes ITEMS, not all aliases of their content.
      final remaining = observations
          .where((o) => !settled.contains(o.itemId))
          .toList();
      if (observations.any((o) => o.matches(input)) &&
          !remaining.any((o) => o.matches(input))) {
        return null;
      }
      if (waitingSources.contains(input['source_report_id'])) return null;
      try {
        if (RetiredProductOrigins.productEvent(input)) {
          result['blocked'] = result['blocked']! + 1;
          return null;
        }
        final e = await _selectAndLink(
          input,
          remaining,
          binding,
          revisionOverrides?[input['source_report_id'] as String],
        );
        if (e == null) {
          result['waiting'] = result['waiting']! + 1;
          return null;
        }
        final id = e['event_id'] as String;
        if (await v3IsInactive(state, id)) return null;
        if (!eventAllowed(id) || RetiredProductOrigins.productEvent(e)) {
          result['waiting'] = result['waiting']! + 1;
          return null;
        }
        return e;
      } on StateError catch (error) {
        if (!['quarantined', 'unresolved'].contains(error.message)) rethrow;
        result['waiting'] = result['waiting']! + 1;
        // An intent guard is unresolved, not an ACK. Rediscover its durable
        // quarantine reference only when this exact observation was handed off.
        final key = quarantineGuardKey(
          sourceReportId: input['source_report_id'] as String,
          rawSha256: (input['raw'] as Map?)?['sha256'],
          supplementSha256: input['supplement_sha256'],
          connectionId: binding?['connection_id'],
          consentGrantId: binding?['consent_grant_id'],
          writerEpoch: binding?['writer_epoch'],
        );
        final guard = await state.read(key);
        final id = guard?['quarantined_event_id'];
        if (id is String) {
          await fence();
          await _fenced(
            () => v3Atomic(state, (tx) async {
              if (await tx.read('quarantined:$id') == null ||
                  await tx.read(key) == null) {
                return;
              }
              await settleEvent(
                tx,
                input,
                id,
                'quarantinedDurable',
                'quarantined:$id',
              );
            }),
          );
        }
        return null;
      }
    }
    IssuedUploadSession? issued;
    // Stored batch/renewal events (not only fresh inputs) are judged by the
    // same rules; the HTTP boundary re-checks after any refresh.
    final heldRules = rules;
    // Resolve a selected source's origin before its prepared batches reach
    // the send boundary. Prepare only the source that is about to be sent.
    Stream<Map<String, Object?>> ordered() async* {
      final used = <String>{};
      for (final input in inputs.take(20)) {
        final prepared = await prepareInput(input);
        if (prepared != null) {
          events[prepared['event_id'] as String] = prepared;
        }
        for (final event in events.values) {
          if (event['source_report_id'] == input['source_report_id'] &&
              used.add(event['event_id'] as String)) {
            yield event;
          }
        }
      }
      for (final event in events.values) {
        if (used.add(event['event_id'] as String)) yield event;
      }
    }

    final rejectedSources = <Object?>{};
    nextEvent:
    await for (final e in ordered()) {
      await freshnessCheckpoint?.call();
      await step(UploadStep.permit, _fenceWithPermit);
      final id = e['event_id'] as String;
      if (heldOrigins.contains(id)) continue;
      if (rejectedSources.contains(e['source_report_id'])) {
        result['waiting'] = result['waiting']! + 1;
        continue;
      }
      // I10e common boundary: every producer (batch, renewal, fresh) reaches
      // this check before session supply, request/sequence allocation or sign.
      if (!eventAllowed(id)) {
        result['waiting'] = result['waiting']! + 1;
        continue;
      }
      if (await step(UploadStep.inactive, () => v3IsInactive(state, id))) {
        continue;
      }
      final trackingAtSend = await step(
        UploadStep.readTracking,
        () => state.read('tracking:$id'),
      );
      if (v3ServerSupersededTrackingCandidate(trackingAtSend)) {
        if (await step(
              UploadStep.validateSuperseded,
              () => validatedV3ServerSuperseded(
                state,
                id,
                tracking: trackingAtSend,
              ),
            ) ==
            null) {
          result['waiting'] = result['waiting']! + 1;
        }
        continue;
      }
      var ack =
          await step(UploadStep.readAck, () => state.read('ack:$id')) ??
          trackingAtSend?['ack'] as Map<String, Object?>?;
      var settledWithFreshAck = false;
      var committedAck = false;
      var renewEnvelope = renewRejectedSession;
      while (ack == null) {
        if (heldRules != null && heldRules.holds(e['source_report_id'])) {
          // Held, never sent: the stored batch/renewal and any ACK stay as is.
          result['ownership_excluded_local'] =
              (result['ownership_excluded_local'] ?? 0) + 1;
          continue nextEvent;
        }
        if (!await step(UploadStep.networkAllowed, networkAllowed)) {
          result['waiting'] = result['waiting']! + 1;
          continue nextEvent;
        }
        var body = await step(
          UploadStep.readBatch,
          () => state.read('batch:$id'),
        );
        var freshBatchInstalled = false;
        var firstPossible = false;
        String? attemptToken;
        try {
          if (body == null) {
            // D90: no session/sequence/signature before an applied complete
            // snapshot supplies the revision; the stored state stays as is.
            final renewal = renewalOrigins[id];
            final stored = await step(
              UploadStep.readRenewal,
              () => state.read('renewal:$id'),
            );
            if (v3Hash(stored) != v3Hash(renewal)) continue nextEvent;
            final origin = renewal?['body'] as Map<String, Object?>?;
            final pin = await step(UploadStep.signingPin, _signingPin);
            final acr = pin?.acr;
            if (pin == null || acr == null) {
              if (v3IsOwnershipRenewal(renewal)) continue nextEvent;
              result['waiting'] = result['waiting']! + 1;
              result['ownership_snapshot_pending'] =
                  (result['ownership_snapshot_pending'] ?? 0) + 1;
              continue nextEvent;
            }
            if (renewal != null &&
                v3IsOwnershipRenewal(renewal) &&
                (origin == null ||
                    !await step(
                      UploadStep.ownershipRenewal,
                      () => _canPrepareOwnershipRenewal(
                        id,
                        origin,
                        renewal,
                        binding,
                        pin: pin,
                      ),
                    ))) {
              continue nextEvent;
            }
            final IssuedUploadSession uploadSession =
                issued ??
                await step<IssuedUploadSession>(UploadStep.session, session);
            issued = uploadSession;
            if (binding != null &&
                binding.keys.any(
                  (k) => uploadSession.scope.fields[k] != binding[k],
                )) {
              throw const V3Failure('context_mismatch', retryable: false);
            }
            final nextSequence = await step(
              UploadStep.sequence,
              () => sequence(uploadSession.sessionId),
            );
            final String envelopeRun =
                origin?['run_id'] as String? ??
                await step<String>(UploadStep.runId, runId);
            final signed = await step(
              UploadStep.sign,
              () => signV3Batch(
                v3Envelope(
                  session: uploadSession,
                  events: [e],
                  sequence: nextSequence,
                  runId: envelopeRun,
                  version: version,
                  trigger: v3InternalWakeTrigger(origin?['trigger']) ?? trigger,
                  purpose: origin?['purpose'] as String? ?? purpose,
                  accountControlRevision: acr,
                  campaignGeneration: origin == null
                      ? campaignGeneration
                      : origin['campaign_generation'],
                  manifestVersion: origin == null
                      ? manifestVersion
                      : origin['manifest_version'] as String?,
                ),
                sign,
              ),
            );
            final canonical = signed.body;
            body = canonical;
            body = await step<Map<String, Object?>?>(
              UploadStep.installBatch,
              () => _installBatch(id, canonical, renewal),
            );
            if (body == null) continue nextEvent;
            freshBatchInstalled =
                renewal == null &&
                body['request_id'] == canonical['request_id'];
            final a0 = api as Object;
            if (a0 is OwnershipRulesV3Api &&
                body['request_id'] == canonical['request_id']) {
              a0.notePreparation(body['request_id'] as String, pin.stamp);
            }
          }
          final rawBody = body;
          // Reclassify immediately before HTTP; never send an unvalidated cache.
          final decision = await step(
            UploadStep.classifyBatch,
            () => _decide(id, rawBody, null, datasetKey, binding, accountId),
          );
          if (decision.kind != 'resend') continue nextEvent;
          await step(UploadStep.freshness, fence);
          if (rawBody['purpose'] == 'campaign' ||
              rawBody['campaign_generation'] != null ||
              rawBody['manifest_version'] != null) {
            result['waiting'] = result['waiting']! + 1;
            continue nextEvent;
          }
          requireV3WireUploadTrigger(rawBody['trigger']);
          Future<Map<String, Object?>> submit() => step(
            UploadStep.request,
            () => api.post('community-ingest-v3', rawBody, compressed: true),
          );
          final Map<String, Object?> received;
          if (transport == null) {
            final attempt = await step(
              UploadStep.recordAttempt,
              () => _recordWriteAttempt(id, rawBody),
            );
            firstPossible = attempt.first;
            attemptToken = attempt.token;
            received = await submit();
          } else {
            received = await step(
              UploadStep.ingestAttempt,
              () => transport.withIngestAttempt(rawBody, () async {
                final attempt = await step(
                  UploadStep.recordAttempt,
                  () => _recordWriteAttempt(id, rawBody),
                );
                firstPossible = attemptToken == null && attempt.first;
                attemptToken = attempt.token;
              }, submit),
            );
          }
          ack = received;
          try {
            validateV3Ack(received, rawBody, v3HashForRequest(rawBody));
          } on FormatException catch (error) {
            if (error.message == 'ack_unknown') {
              final saved = await step(
                UploadStep.saveAck,
                () => _transition(
                  id,
                  rawBody,
                  null,
                  (tx) => tx.write('ack:$id', received),
                ),
              );
              if (!saved) {
                await step(
                  UploadStep.rememberAck,
                  () => _rememberLateAck(
                    id,
                    received,
                    body: rawBody,
                    verified: false,
                    unknownProtocol: true,
                  ),
                );
              }
              result['waiting'] = result['waiting']! + 1;
            } else {
              final moved = await step(
                UploadStep.quarantine,
                () => _quarantine(
                  id,
                  rawBody,
                  received,
                  'ack_batch_mismatch',
                  settleEvent,
                  expectedAck: null,
                  freshAck: true,
                ),
              );
              if (moved) {
                result['quarantined'] = result['quarantined']! + 1;
              } else {
                await step(
                  UploadStep.rememberAck,
                  () => _rememberLateAck(
                    id,
                    received,
                    body: rawBody,
                    verified: false,
                  ),
                );
              }
            }
            continue nextEvent;
          }
          final written = freshBatchInstalled && firstPossible
              ? <V3QueueObservation>{}
              : null;
          if (!await step(
            UploadStep.finalizeAck,
            () => _finalize(
              id,
              rawBody,
              received,
              (tx, event, id, kind, reference) =>
                  settleEvent(tx, event, id, kind, reference, written: written),
              freshAck: true,
            ),
          )) {
            continue nextEvent;
          }
          if (v3SupersededAckCandidate(received)) {
            result.completedEvents.add(id);
            result['superseded'] = result['superseded']! + 1;
            continue nextEvent;
          }
          // The write set is usable only after the ACK transaction commits.
          committedAck = true;
          final signedEvent = _singleEvent(rawBody)!;
          settledWithFreshAck =
              written != null &&
              written.isNotEmpty &&
              binding != null &&
              const {'connection_id', 'consent_grant_id', 'writer_epoch'}.every(
                (key) => binding[key] != null && binding[key] == rawBody[key],
              ) &&
              signedEvent['writer_epoch'] == rawBody['writer_epoch'] &&
              const {
                'event_id',
                'source_revision',
                'source_report_id',
                'supplement_sha256',
                'client_observation_sha256',
              }.every((key) => signedEvent[key] == e[key]) &&
              (signedEvent['raw'] as Map)['sha256'] ==
                  (e['raw'] as Map)['sha256'] &&
              observations
                  .where((item) => item.matches(e))
                  .every(written.contains);
          result['sent'] = result['sent']! + 1;
        } on FormatException catch (error) {
          if (['raw_too_large', 'envelope_too_large'].contains(error.message)) {
            await step(UploadStep.freshness, fence);
            await step(
              UploadStep.recordLocalFailure,
              () => _fenced(
                () => state.write('blocked:$id', {'code': error.message}),
              ),
            );
            result['blocked'] = result['blocked']! + 1;
            continue nextEvent;
          }
          if ([
            'response_invalid',
            'response_too_large',
          ].contains(error.message)) {
            await step(UploadStep.freshness, fence);
            await step(
              UploadStep.recordLocalFailure,
              () => _fenced(
                () => state.write('protocol_wait:$id', {
                  'code': error.message,
                  'request_id': body?['request_id'],
                }),
              ),
            );
            result['waiting'] = result['waiting']! + 1;
            continue nextEvent;
          }
          rethrow;
        } on V3Failure catch (error) {
          final rejectedBody = body;
          if (rejectedBody != null &&
              error is V3PreSubmitFailure &&
              error.code == 'ownership_fence_unavailable' &&
              firstPossible &&
              attemptToken != null) {
            await step(
              UploadStep.resetUnsubmitted,
              () => _resetUnsubmitted(id, rejectedBody, attemptToken!),
            );
          }
          // A 403 is not a durable per-event decision. Keep the exact pending
          // body/event/content for rediscovery; no quarantine or new UUID.
          if (rejectedBody != null &&
              const {
                'ownership_blocked',
                'ownership_refresh_required',
                'ownership_rebuild_required',
              }.contains(error.code)) {
            final decision = await step(
              UploadStep.holdOwnership,
              () => _holdOwnershipRequest(
                id,
                rejectedBody,
                error,
                firstPossible: firstPossible,
                attemptToken: attemptToken,
              ),
            );
            if (decision == 'held') {
              unconfirmed.add(id);
              heldOrigins.add(id);
              result['ownership_unconfirmed'] = unconfirmed.length;
            }
            if (error.code == 'ownership_blocked') {
              result['ownership_blocked'] = 1;
              break nextEvent;
            }
            if (decision == 'renewal') rethrow;
            continue nextEvent;
          }
          if (e['expected_state_token'] != null &&
              (error.httpStatus == 404 || error.httpStatus == 422)) {
            throw V3Failure(
              error.code,
              retryable: true,
              httpStatus: error.httpStatus,
            );
          }
          if (error.queueHold) rethrow;
          // A pre-storage refusal proves the outcome of this submission only.
          // If an earlier submission could have reached the sink, preserve
          // the unresolved request and the original queue-wide hold.
          if (error is V3ServerFailure &&
              error.definitiveSchemaRejection &&
              error.firstSubmission &&
              firstPossible &&
              attemptToken != null &&
              rejectedBody != null &&
              error.requestId == rejectedBody['request_id'] &&
              error.requestDigest == v3HashForRequest(rejectedBody)) {
            final moved = await step(
              UploadStep.quarantine,
              () => _quarantine(
                id,
                rejectedBody,
                null,
                'definitive_reject_schema_invalid',
                settleEvent,
                rejectedAttempt: attemptToken,
              ),
            );
            if (!moved) rethrow;
            rejectedSources.add(e['source_report_id']);
            result['quarantined'] = result['quarantined']! + 1;
            result['blocked'] = result['blocked']! + 1;
            result['schema_rejected'] = (result['schema_rejected'] ?? 0) + 1;
            continue nextEvent;
          }
          final transition = _failureTransition(error);
          if (transition == 'renew' && rejectedBody != null) {
            // Preserve event/origin and exact rejected request for audit. Only
            // definitive session errors permit a new envelope next time.
            final renewal = {'body': rejectedBody, 'code': error.code};
            final moved = await step(
              UploadStep.saveRenewal,
              () => _transition(id, rejectedBody, null, (tx) async {
                await tx.write('renewal:$id', renewal);
                await tx.remove('batch:$id');
              }),
            );
            if (uploadSessionRejected(
              error.code,
              status: error.httpStatus,
              mode: error.mode,
            )) {
              if (moved && renewEnvelope) {
                renewEnvelope = false;
                renewalOrigins[id] = renewal;
                if (issued?.sessionId == rejectedBody['session_id']) {
                  issued = null;
                }
                ack = null;
                await step(UploadStep.permit, _fenceWithPermit);
                continue;
              }
              onEnvelopeRenewalExhausted();
            }
          } else if (transition == 'quarantine' && rejectedBody != null) {
            final moved = await step(
              UploadStep.quarantine,
              () => _quarantine(
                id,
                rejectedBody,
                null,
                'definitive_reject_${error.code}',
                settleEvent,
              ),
            );
            if (moved) {
              result['quarantined'] = result['quarantined']! + 1;
            } else {
              result['waiting'] = result['waiting']! + 1;
            }
            continue nextEvent;
          }
          rethrow;
        }
      }
      if (await step(
            UploadStep.readTracking,
            () => state.read('tracking:$id'),
          ) ==
          null) {
        result['waiting'] = result['waiting']! + 1;
        continue;
      }
      final row = (ack['results'] as List).single as Map;
      if (v3SupersededWithoutReceipt(row)) {
        if (await step(
              UploadStep.validateSuperseded,
              () => validatedV3ServerSuperseded(state, id),
            ) ==
            null) {
          result['waiting'] = result['waiting']! + 1;
        }
        continue;
      }
      if (row['status'] == 'rejected') {
        if (row['error'] is Map &&
            (row['error'] as Map)['code'] == 'ownership_excluded') {
          result['ownership_excluded'] =
              (result['ownership_excluded'] ?? 0) + 1;
        }
        result['blocked'] = result['blocked']! + 1;
        continue;
      }
      if (committedAck) result.completedEvents.add(id);
      result['acked'] = result['acked']! + 1;
      if (settledWithFreshAck) continue;
      // The same identity can enter a new queue UUID after a caller restart.
      final tracking = await step(
        UploadStep.readTracking,
        () => state.read('tracking:$id'),
      );
      if (tracking != null) {
        await step(UploadStep.freshness, fence);
        await step(
          UploadStep.settle,
          () => _fenced(
            () => v3Atomic(
              state,
              (tx) => settleEvent(tx, e, id, 'delivered', 'tracking:$id'),
            ),
          ),
        );
      }
    }
    for (final pending in deferredBinding) {
      await freshnessCheckpoint?.call();
      if (await step(UploadStep.networkAllowed, networkAllowed)) {
        await step(
          UploadStep.recoverBinding,
          () => recoverBinding(pending.id, pending.body, pending.event),
        );
      } else {
        result['waiting'] = result['waiting']! + 1;
      }
    }
    await step(UploadStep.freshness, fence);
    // Snapshot enumeration avoids N per-row DB reads on each campaign slice.
    // Tracking + due are sufficient with inputs=[], no mutable head required.
    await freshnessCheckpoint?.call();
    await step(UploadStep.repairReceipts, _repairReceiptWork);
    if (await step(UploadStep.networkAllowed, networkAllowed)) {
      await _pollDueReceipts(
        result,
        datasetKey,
        pollStoredReceipts: pollStoredReceipts,
        freshIds: events.keys.toSet(),
        eventAllowed: eventAllowed,
      );
      if (await step(
        UploadStep.probeHeldReceipt,
        () => _probeHeldReceipt(unconfirmed, datasetKey, binding, trigger),
      )) {
        result['ownership_unconfirmed'] = unconfirmed.length;
      }
    }
    for (final item in observations) {
      if (settled.contains(item.itemId)) continue;
      final row = await step(
        UploadStep.loadSettlement,
        () => loadSettlement(item),
      );
      if (row != null) {
        settled.add(item.itemId);
        result.settlements.add(V3Settlement.fromJson(row));
      } else {
        result.unsettled[item.itemId] = 'waiting';
      }
    }
    if (!await step(UploadStep.networkAllowed, networkAllowed) &&
        (await step(
          UploadStep.receiptWork,
          () => state.entries('receipt_due:'),
        )).isNotEmpty) {
      result['waiting'] = result['waiting']! + 1;
    }
    return result;
  }

  Map<String, Object?>? _singleEvent(Map<String, Object?> body) =>
      v3SingleFrozenEvent(body);

  Future<Map<String, Object?>?> _heldLateAck(
    String id,
    Map<String, Object?> body,
  ) async {
    Map<String, Object?>? match;
    await for (final entry in v3Entries(state, 'late_ack:$id:')) {
      final ack = entry.value;
      if (entry.key != 'late_ack:$id:${v3Hash(ack)}') continue;
      if (!v3AckMatchesOriginal(ack, body)) continue;
      if (match != null && v3Hash(match) != v3Hash(ack)) return null;
      match = ack;
    }
    return match;
  }

  Future<bool> _finalizeHeldRenewal(
    String id,
    Map<String, Object?> body,
    Map<String, Object?> ack,
    Map<String, Object?>? cached,
    Future<void> Function(V3State, Map<String, Object?>, String, String, String)
    settle,
  ) async {
    await fence();
    return _fenced(
      () => v3Atomic(state, (tx) async {
        if (await tx.read('batch:$id') != null ||
            v3Hash(await v3HeldOriginal(tx, id)) != v3Hash(body) ||
            v3Hash(await tx.read('ack:$id')) != v3Hash(cached) ||
            await tx.read('tracking:$id') != null ||
            await tx.read('ownership_conflict:$id') != null ||
            await v3IsInactive(tx, id)) {
          return false;
        }
        await _writeFinalAck(tx, id, body, ack, _singleEvent(body)!, settle);
        await tx.remove('$v3OwnershipUnconfirmed$id');
        return true;
      }),
    );
  }

  Future<bool> _probeHeldReceipt(
    Set<String> unconfirmed,
    String dataset,
    Map<String, Object?>? binding,
    String trigger,
  ) async {
    final transport = api;
    if (transport is! V3Http ||
        transport.ownershipUploadGate == null ||
        !const {'manual', 'recovery'}.contains(trigger)) {
      return false;
    }
    final at = now();
    for (final id in unconfirmed.toList()) {
      final hold = await state.read('$v3OwnershipUnconfirmed$id');
      if (hold == null ||
          (hold['next_probe_ms'] as int? ?? 0) > at.millisecondsSinceEpoch ||
          await state.read('ownership_conflict:$id') != null ||
          await v3IsInactive(state, id) ||
          await state.read('ack:$id') != null) {
        continue;
      }
      final body = await v3HeldOriginal(state, id);
      if (body == null ||
          body['account_id'] != transport.ownershipUploadGate!.owner ||
          body['dataset_key'] != dataset ||
          (binding != null &&
              body['consent_grant_id'] != binding['consent_grant_id'])) {
        continue;
      }
      final inspection = inspectV3FrozenBodyReadOnly(
        id: id,
        body: body,
        ack: null,
        expectedDataset: dataset,
        binding: compactV3Binding(body),
        expectedOwner: transport.ownershipUploadGate!.owner,
      );
      if (inspection.kind != 'resend') continue;
      final event = _singleEvent(body)!;
      final reserved = await _fenced(
        () => v3Atomic(state, (tx) async {
          if (v3Hash(await tx.read('$v3OwnershipUnconfirmed$id')) !=
                  v3Hash(hold) ||
              await tx.read('ack:$id') != null ||
              await tx.read('ownership_conflict:$id') != null ||
              await v3IsInactive(tx, id)) {
            return false;
          }
          await writeV3Metadata(tx, '$v3OwnershipUnconfirmed$id', {
            ...hold,
            'next_probe_ms': at
                .add(const Duration(minutes: 15))
                .millisecondsSinceEpoch,
          });
          return true;
        }),
      );
      if (!reserved) continue;
      Map<String, Object?>? receipt;
      try {
        receipt = await discoverV3OriginalReceipt(
          api,
          id,
          dataset,
          event,
          fence,
        );
      } on FormatException {
        return false;
      } on V3Failure catch (e) {
        if (e.code == 'context_mismatch') rethrow;
        return false;
      } on TimeoutException {
        return false;
      } on ClientException {
        return false;
      } on SocketException {
        return false;
      }
      if (receipt == null) return false;
      final evidence = v3OriginalReceiptEvidence(
        id,
        body,
        event,
        receipt,
        at.add(const Duration(minutes: 15)),
      );
      if (validatedRecoveredReceipt(body, evidence, id) == null) return false;
      final saved = await _fenced(
        () => v3Atomic(state, (tx) async {
          final live = await tx.read('$v3OwnershipUnconfirmed$id');
          if (live == null ||
              live['request_digest'] != hold['request_digest'] ||
              v3Hash(await v3HeldOriginal(tx, id)) != v3Hash(body) ||
              await tx.read('ack:$id') != null ||
              await tx.read('ownership_conflict:$id') != null ||
              await tx.read('binding_recovery:$id') != null ||
              await v3IsInactive(tx, id)) {
            return false;
          }
          await writeV3Metadata(tx, 'binding_recovery:$id', evidence);
          await writeV3Metadata(tx, '$v3OwnershipUnconfirmed$id', {
            ...live,
            'receipt_confirmed': true,
          });
          return true;
        }),
      );
      if (saved) unconfirmed.remove(id);
      return saved;
    }
    return false;
  }

  Map<String, Object?>? _ownershipScope() {
    final transport = api;
    if (transport is! V3Http) return null;
    final gate = transport.ownershipUploadGate;
    if (gate == null) return null;
    return {
      'origin': transport.origin,
      'owner': gate.owner,
      'login': gate.loginInstance,
      'db': gate.dbNamespace,
    };
  }

  Future<bool> _canPrepareOwnershipRenewal(
    String id,
    Map<String, Object?> original,
    Map<String, Object?> renewal,
    Map<String, Object?>? binding, {
    AppliedPin? pin,
  }) async {
    final scope = _ownershipScope();
    final identity = v3WriteIdentity(id, original);
    if (scope == null ||
        identity == null ||
        scope['owner'] != original['account_id'] ||
        v3Hash(scope) != v3Hash(renewal['scope']) ||
        binding != null && binding.keys.any((k) => original[k] != binding[k])) {
      return false;
    }
    final next = BigInt.tryParse((pin ?? await _signingPin())?.acr ?? '');
    if (next == null) return false;
    final minimum = v3OwnershipRenewalMinimum(id, original, renewal);
    return minimum != null && next >= minimum;
  }

  Future<bool> _winningSendEvidence(V3State tx, String id) async =>
      await v3IsInactive(tx, id) ||
      await tx.read('ack:$id') != null ||
      await tx.read('tracking:$id') != null ||
      await tx.read('receipt:$id') != null ||
      await tx.read('binding_recovery:$id') != null ||
      (await tx.entries('late_ack:$id:')).isNotEmpty ||
      (await tx.entries('late_receipt:$id:')).isNotEmpty ||
      (await tx.entries('handoff:$id:')).isNotEmpty;

  Future<Map<String, Object?>?> _installBatch(
    String id,
    Map<String, Object?> packet,
    Map<String, Object?>? renewal,
  ) async {
    final identity = v3WriteIdentity(id, packet);
    if (identity == null) throw const V3StorageWait();
    await fence();
    return _fenced(
      () => v3Atomic(state, (tx) async {
        final holdKey = '$v3OwnershipUnconfirmed$id';
        final renewalKey = 'renewal:$id';
        final batchKey = 'batch:$id';
        final Map<String, Map<String, Object?>?>? installRows;
        final Map<String, Object?>? hold;
        if (tx is SqlV3State && tx.executor is Transaction) {
          if (await tx.hasBatchInstallEvidence(id)) return null;
          installRows = await tx.readSendRows(
            payloadKeys: [holdKey, renewalKey],
            presenceKeys: [batchKey],
          );
          hold = installRows[holdKey];
        } else {
          installRows = null;
          hold = await tx.read(holdKey);
          if (await _winningSendEvidence(tx, id)) return null;
        }
        final original = renewal?['body'];
        final renewalIdentity = original is Map<String, Object?>
            ? v3WriteIdentity(id, original)
            : null;
        if (hold != null &&
            (hold['awaiting_renewal'] != true ||
                renewalIdentity == null ||
                !v3SameWrite(hold, renewalIdentity))) {
          return null;
        }
        final liveRenewal = installRows == null
            ? await tx.read(renewalKey)
            : installRows[renewalKey];
        if (v3Hash(liveRenewal) != v3Hash(renewal)) return null;
        final accepted =
            installRows == null || installRows.containsKey(batchKey)
            ? await tx.read(batchKey)
            : null;
        if (accepted != null) {
          return v3Hash(accepted['events']) == v3Hash(packet['events']) &&
                  const {
                    'account_id',
                    'dataset_key',
                    'consent_grant_id',
                    'connection_id',
                    'writer_epoch',
                    'account_control_revision',
                  }.every((key) => accepted[key] == packet[key])
              ? accepted
              : null;
        }
        await tx.write('batch:$id', packet);
        await writeV3Metadata(tx, '$v3WriteAttempt$id', {
          ...identity,
          'phase': 'prepared',
        });
        if (hold != null) await tx.remove('$v3OwnershipUnconfirmed$id');
        return packet;
      }),
    );
  }

  /// Complete this write before entering the egress fence. A restart after
  /// this transaction cannot infer that the sink was never entered.
  Future<({bool first, String token})> _recordWriteAttempt(
    String id,
    Map<String, Object?> body,
  ) async {
    final identity = v3WriteIdentity(id, body);
    if (identity == null) throw const V3StorageWait();
    var first = false;
    final token = newUuidV4();
    final attemptKey = '$v3WriteAttempt$id';
    final holdKey = '$v3OwnershipUnconfirmed$id';
    final trackingKey = 'tracking:$id';
    final receiptKey = 'receipt:$id';
    Future<void> record(V3State tx, Map<String, Object?>? prior) async {
      first = v3SameWrite(prior, identity) && prior?['phase'] == 'prepared';
      await writeV3Metadata(tx, attemptKey, {
        ...identity,
        'phase': 'possible',
        'attempt_id': token,
      });
    }

    final recorded = await _transition(
      id,
      body,
      null,
      (tx) async {
        if (await tx.read(holdKey) != null ||
            await tx.read(trackingKey) != null ||
            await tx.read(receiptKey) != null) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        await record(tx, await tx.read(attemptKey));
      },
      indexed: (tx) async {
        final batchKey = 'batch:$id';
        final ackKey = 'ack:$id';
        final quarantinedKey = 'quarantined:$id';
        final supersededKey = 'superseded:$id';
        final rows = await tx.readSendRows(
          payloadKeys: [batchKey, attemptKey],
          presenceKeys: [
            quarantinedKey,
            supersededKey,
            ackKey,
            holdKey,
            trackingKey,
            receiptKey,
          ],
        );
        if (rows.containsKey(quarantinedKey) ||
            rows.containsKey(supersededKey) ||
            jsonEncode(rows[batchKey]) != jsonEncode(body) ||
            rows.containsKey(ackKey)) {
          return false;
        }
        if (rows.containsKey(holdKey) ||
            rows.containsKey(trackingKey) ||
            rows.containsKey(receiptKey)) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        await record(tx, rows[attemptKey]);
        return true;
      },
    );
    if (!recorded) throw const V3Failure('context_mismatch', retryable: false);
    return (first: first, token: token);
  }

  Future<void> _resetUnsubmitted(
    String id,
    Map<String, Object?> body,
    String token,
  ) async {
    final identity = v3WriteIdentity(id, body);
    if (identity == null) return;
    await _transition(id, body, null, (tx) async {
      final attempt = await tx.read('$v3WriteAttempt$id');
      if (v3SameWrite(attempt, identity) &&
          attempt?['attempt_id'] == token &&
          !await _winningSendEvidence(tx, id)) {
        await writeV3Metadata(tx, '$v3WriteAttempt$id', {
          ...identity,
          'phase': 'prepared',
        });
      }
    });
  }

  Future<String> _holdOwnershipRequest(
    String id,
    Map<String, Object?> body,
    V3Failure error, {
    required bool firstPossible,
    required String? attemptToken,
  }) async {
    final identity = v3WriteIdentity(id, body);
    if (identity == null) return 'unchanged';
    final scope = _ownershipScope();
    final refusal = error is V3ServerFailure ? error.writeRefusal : null;
    final refresh = error is V3ServerFailure && error.firstSubmission
        ? error.refreshRevision
        : null;
    var decision = 'unchanged';
    // Check ACK and body in one transaction, even on the path that can only
    // preserve competing evidence, never select it as a new request.
    await fence();
    await _fenced(
      () => v3Atomic(state, (tx) async {
        if (v3Hash(await tx.read('batch:$id')) != v3Hash(body)) return;
        final attempt = await tx.read('$v3WriteAttempt$id');
        final prepared =
            v3SameWrite(attempt, identity) && attempt?['phase'] == 'prepared';
        if (prepared &&
            attemptToken == null &&
            error.code == 'ownership_blocked') {
          return;
        }
        final sameFirst =
            firstPossible &&
            attemptToken != null &&
            v3SameWrite(attempt, identity) &&
            attempt?['attempt_id'] == attemptToken;
        final locallyUnsent = sameFirst && error is V3PreSubmitFailure;
        if (scope != null &&
            scope['owner'] == body['account_id'] &&
            (refusal != null ||
                locallyUnsent ||
                (sameFirst && refresh != null))) {
          final renewal = <String, Object?>{
            'body': body,
            'code': error.code,
            'scope': scope,
            'write_refusal': ?refusal,
            if (locallyUnsent) 'proven_unsent': identity,
            if (sameFirst && refresh != null) 'confirmed_refresh': '$refresh',
            if (sameFirst && refresh != null)
              'confirmed_refresh_origin': identity,
          };
          if (await _winningSendEvidence(tx, id)) {
            if (refusal != null) {
              await writeV3Metadata(tx, 'ownership_conflict:$id', {
                ...identity,
                'write_refusal': refusal,
              });
            }
          } else {
            final prior = await tx.read('renewal:$id');
            if (prior != null) {
              final original = prior['body'] as Map?;
              await tx.write(
                'renewal_history:$id:${original?['request_id']}',
                prior,
              );
            }
            await tx.write('renewal:$id', renewal);
            await tx.remove('batch:$id');
            await writeV3Metadata(
              tx,
              '$v3OwnershipUnconfirmed$id',
              await v3OwnershipMarker(tx, id, identity, awaitingRenewal: true),
            );
            decision = 'renewal';
            return;
          }
        }
        await writeV3Metadata(
          tx,
          '$v3OwnershipUnconfirmed$id',
          await v3OwnershipMarker(tx, id, identity),
        );
        decision = 'held';
      }),
    );
    return decision;
  }

  /// First-match classification, shared by all pending and send-time paths.
  Future<_ResumeDecision> _decide(
    String id,
    Map<String, Object?> body,
    Map<String, Object?>? ack,
    String dataset,
    Map<String, Object?>? binding,
    String? owner,
  ) async {
    final decision = await inspectV3ResumeReadOnly(
      state: state,
      id: id,
      body: body,
      ack: ack,
      expectedDataset: dataset,
      binding: binding,
      expectedOwner: owner,
    );
    return _ResumeDecision(decision.kind, decision.reason);
  }

  Future<bool> _transition(
    String id,
    Map<String, Object?> body,
    Map<String, Object?>? expectedAck,
    Future<void> Function(V3State tx) action, {
    bool allowInactive = false,
    Future<bool> Function(SqlV3State tx)? indexed,
  }) async {
    await fence();
    return _fenced(
      () => v3Atomic(state, (tx) async {
        if (indexed != null && tx is SqlV3State && tx.executor is Transaction) {
          return indexed(tx);
        }
        if (!allowInactive && await v3IsInactive(tx, id)) return false;
        if (jsonEncode(await tx.read('batch:$id')) != jsonEncode(body) ||
            jsonEncode(await tx.read('ack:$id')) != jsonEncode(expectedAck)) {
          return false;
        }
        await action(tx);
        return true;
      }),
    );
  }

  Future<bool> _quarantine(
    String id,
    Map<String, Object?> body,
    Map<String, Object?>? ack,
    String reason,
    Future<void> Function(V3State, Map<String, Object?>, String, String, String)
    settle, {
    Map<String, Object?>? expectedAck,
    bool freshAck = false,
    String? rejectedAttempt,
  }) async {
    final e = _singleEvent(body);
    return _transition(id, body, freshAck ? expectedAck : ack, (tx) async {
      if (rejectedAttempt != null) {
        final identity = v3WriteIdentity(id, body);
        final attempt = await tx.read('$v3WriteAttempt$id');
        if (identity == null ||
            !v3SameWrite(attempt, identity) ||
            attempt?['phase'] != 'possible' ||
            attempt?['attempt_id'] != rejectedAttempt ||
            await _winningSendEvidence(tx, id) ||
            await tx.read('$v3OwnershipUnconfirmed$id') != null ||
            await tx.read('qbatch:$id') != null) {
          throw const V3StorageWait();
        }
      }
      final observation = await tx.read('observation:$id');
      await quarantineEntry(
        tx,
        keyId: id,
        body: body,
        cachedAck: ack,
        reason: reason,
        sourceReportId: observation?['source_report_id'] is String
            ? (observation!['source_report_id'] as String)
            : ((e?['event_id'] == id && e?['source_report_id'] is String)
                  ? (e!['source_report_id'] as String)
                  : null),
        rawSha256:
            observation?['raw_sha256'] ??
            ((e?['raw'] is Map) ? (e!['raw'] as Map)['sha256'] : null),
        supplementSha256:
            observation?['supplement_sha256'] ?? e?['supplement_sha256'],
        connectionId:
            (observation?['binding'] as Map?)?['connection_id'] ??
            body['connection_id'],
        consentGrantId:
            (observation?['binding'] as Map?)?['consent_grant_id'] ??
            body['consent_grant_id'],
        writerEpoch:
            (observation?['binding'] as Map?)?['writer_epoch'] ??
            body['writer_epoch'],
        quarantinedAtMs: now().millisecondsSinceEpoch,
        observation: observation,
      );
      final source = observation?['source_report_id'];
      if (source is String) {
        await settle(
          tx,
          {
            'source_report_id': source,
            'raw': {'sha256': observation?['raw_sha256']},
            'supplement_sha256': observation?['supplement_sha256'],
          },
          id,
          'quarantinedDurable',
          'quarantined:$id',
        );
      } else if (e != null && e['event_id'] == id) {
        await settle(tx, e, id, 'quarantinedDurable', 'quarantined:$id');
      }
    }, allowInactive: true);
  }

  Future<bool> _finalize(
    String id,
    Map<String, Object?> body,
    Map<String, Object?> ack,
    Future<void> Function(V3State, Map<String, Object?>, String, String, String)
    settle, {
    bool freshAck = false,
  }) async {
    validateV3Ack(ack, body, v3HashForRequest(body));
    final e = _singleEvent(body)!;
    final row = (ack['results'] as List).single as Map;
    final changed = await _transition(id, body, freshAck ? null : ack, (
      tx,
    ) async {
      await _writeFinalAck(tx, id, body, ack, e, settle);
      await tx.remove('batch:$id');
      final held = await tx.read('$v3OwnershipUnconfirmed$id');
      final identity = v3WriteIdentity(id, body);
      if (identity != null && v3SameWrite(held, identity)) {
        await tx.remove('$v3OwnershipUnconfirmed$id');
      }
      if (identity != null &&
          v3SameWrite(await tx.read('$v3WriteAttempt$id'), identity)) {
        await tx.remove('$v3WriteAttempt$id');
      }
    });
    if (changed &&
        row['error'] is Map &&
        (row['error'] as Map)['code'] == 'ownership_excluded') {
      OwnershipUploadGate.notifyChanged();
    }
    if (!changed && freshAck) {
      await _rememberLateAck(id, ack, body: body, verified: true);
    }
    return changed;
  }

  /// Read-only necessary conditions for [_reclassifyQuarantinedSuperseded].
  ///
  /// The transaction body keeps its original checks unchanged; this gate only
  /// avoids opening a write transaction that is guaranteed to return false
  /// (a body bound to an older binding, or a head that already moved on).
  /// Every condition here is also checked inside the transaction.
  Future<bool> _canAttemptReclassifyQuarantinedSupersededReadOnly(
    String id,
    String dataset,
    Map<String, Object?> binding,
    String? owner,
  ) async {
    final marker = await state.read('quarantined:$id');
    final body = await state.read('qbatch:$id');
    final ack = await state.read('qack:$id');
    if (marker?['reason'] != 'ack_batch_mismatch' ||
        body == null ||
        ack == null ||
        !v3SupersededAckCandidate(ack) ||
        body['purpose'] != 'upload' ||
        inspectV3FrozenBodyReadOnly(
              id: id,
              body: body,
              ack: ack,
              expectedDataset: dataset,
              binding: binding,
              expectedOwner: owner,
            ).kind !=
            'finalize') {
      return false;
    }
    final e = _singleEvent(body)!;
    final source = e['source_report_id'] as String;
    final head = await state.read('head:$source');
    if (head != null && (head['event'] as Map?)?['event_id'] != id) {
      return false;
    }
    final observation = await state.read('observation:$id');
    final raw = (e['raw'] as Map)['sha256'];
    final supplement = e['supplement_sha256'];
    if (observation == null ||
        marker!['request_id'] != body['request_id'] ||
        marker['ack_request_id'] != ack['request_id'] ||
        marker['source_report_id'] != source ||
        marker['raw_sha256'] != raw ||
        marker['supplement_sha256'] != supplement ||
        observation['source_report_id'] != source ||
        observation['raw_sha256'] != raw ||
        observation['supplement_sha256'] != supplement ||
        observation['source_revision'] != e['source_revision'] ||
        v3Hash(marker['observation']) !=
            v3Hash(compactV3Observation(observation)) ||
        ['connection_id', 'consent_grant_id', 'writer_epoch'].any(
          (key) =>
              marker[key] != body[key] ||
              (observation['binding'] as Map?)?[key] != body[key],
        )) {
      return false;
    }
    final active = await state.read('batch:$id');
    final priorAck = await state.read('ack:$id');
    if (active != null && v3Hash(active) != v3Hash(body) ||
        priorAck != null && v3Hash(priorAck) != v3Hash(ack)) {
      return false;
    }
    for (final key in [
      'superseded',
      'repair',
      'renewal',
      'receipt',
      'tracking',
      'binding_recovery',
    ]) {
      if (await v3KeyPresent(state, '$key:$id')) return false;
    }
    return v3SupersededGuardReleasable(state, id, marker);
  }

  /// True when [quarantineEntry] would rewrite an orphan marker.
  ///
  /// Mirrors persistence.dart's marker repair: only a non-`ack_batch_mismatch`
  /// marker without `qbatch` is rewritten, and only when the stored value is
  /// not already the normalized `{...compact, evidence: 'missing'}`.
  Future<bool> _quarantineMarkerNeedsRepairReadOnly(
    String id,
    Map<String, Object?> marker,
  ) async {
    if (marker['reason'] == 'ack_batch_mismatch') return false;
    if (await v3KeyPresent(state, 'qbatch:$id')) return false;
    return jsonEncode(marker) !=
        jsonEncode({
          ...compactV3QuarantineMarker(marker),
          'evidence': 'missing',
        });
  }

  /// True when `quarantineEntry`'s guard block would store a different value.
  ///
  /// Inputs are the same six fields the caller passes to `quarantineEntry`
  /// (marker fields in the quarantine loop, `observation ?? body` in the batch
  /// loop). The check mirrors persistence.dart's guard block, including the
  /// v1 (`guard_version != 2`) summary fallback and the repair tombstone.
  Future<bool> _needsGuardWriteReadOnly(
    V3State view,
    String id, {
    required String? sourceReportId,
    required Object? rawSha256,
    required Object? supplementSha256,
    required Object? connectionId,
    required Object? consentGrantId,
    required Object? writerEpoch,
  }) async {
    final src = sourceReportId ?? '';
    if (src.isEmpty ||
        rawSha256 is! String ||
        supplementSha256 is! String ||
        (connectionId != null && connectionId is! String) ||
        (consentGrantId != null && consentGrantId is! String) ||
        (writerEpoch != null && writerEpoch is! int)) {
      return false;
    }
    final guardKey = quarantineGuardKey(
      sourceReportId: src,
      rawSha256: rawSha256,
      supplementSha256: supplementSha256,
      connectionId: connectionId,
      consentGrantId: consentGrantId,
      writerEpoch: writerEpoch,
    );
    final guard = await view.read(guardKey);
    final member = await view.read('${v3IntentPrefix(guardKey)}$id');
    if (await v3KeyPresent(view, 'repair:$id')) {
      if (guard == null &&
          (await v3UnresolvedIntents(view, guardKey)).isEmpty) {
        return false;
      }
      // A v2 summary without this id's member is already what the guarded
      // write stores (the id stays out of the intent set).
      return !(guard != null && guard['guard_version'] == 2 && member == null);
    }
    // A v2 summary with this id's member is rewritten with the same values.
    return !(guard != null && guard['guard_version'] == 2 && member != null);
  }

  /// True when the `skip` branch's `_quarantine(..., 'legacy_marker')` would
  /// write nothing.
  ///
  /// Reads only. The full `batch:` body (up to the storage bound) is loaded
  /// only when a write source still needs it: a missing `qbatch`, a decode
  /// error that may need marker normalization, guard fields the observation
  /// does not carry, or a settle target that is only in the event. Unknown or
  /// different values always fall back to the write path.
  Future<bool> _inactiveBatchQuarantineIsNoOp(
    String id,
    List<V3QueueObservation> observations,
  ) async {
    final marker = await state.read('quarantined:$id');
    if (marker == null) return false;
    Map<String, Object?>? original;
    Future<Map<String, Object?>?> loadOriginal() async =>
        original ??= await state.read('batch:$id');
    Map<String, Object?>? event;
    var eventLoaded = false;
    Future<Map<String, Object?>?> loadEvent() async {
      if (eventLoaded) return event;
      eventLoaded = true;
      final raw = await loadOriginal();
      if (raw != null) event = _singleEvent(raw);
      return event;
    }

    if (!await v3KeyPresent(state, 'qbatch:$id')) {
      final raw = await loadOriginal();
      if (raw == null || raw['_v3_decode_error'] == null) return false;
      if (jsonEncode(marker) !=
          jsonEncode({
            ...compactV3QuarantineMarker(marker),
            'evidence': 'in_place',
            'payload_ref': 'batch:$id',
          })) {
        return false;
      }
    }
    if (await v3KeyPresent(state, 'ack:$id') &&
        !await v3KeyPresent(state, 'qack:$id')) {
      return false;
    }
    if (await v3KeyPresent(state, 'receipt_due:$id')) return false;

    final observation = await state.read('observation:$id');
    // Guard identity: the same `observation ?? body` inputs `_quarantine` uses.
    String? sourceReportId;
    Object? rawSha256;
    Object? supplementSha256;
    final observationSource = observation?['source_report_id'];
    if (observationSource is String) {
      sourceReportId = observationSource;
    } else {
      final e = await loadEvent();
      sourceReportId = e != null && e['event_id'] == id
          ? e['source_report_id'] as String?
          : null;
    }
    rawSha256 = observation?['raw_sha256'];
    if (rawSha256 == null) {
      final e = await loadEvent();
      rawSha256 = e?['raw'] is Map ? (e!['raw'] as Map)['sha256'] : null;
    }
    supplementSha256 = observation?['supplement_sha256'];
    if (supplementSha256 == null) {
      final e = await loadEvent();
      supplementSha256 = e?['supplement_sha256'];
    }
    final binding = (observation?['binding'] as Map?)?.cast<String, Object?>();
    if (['connection_id', 'consent_grant_id', 'writer_epoch'].any(
      (key) => binding?[key] == null,
    )) {
      // `_quarantine` falls back to the stored body for these three fields.
      await loadOriginal();
    }
    Object? guardField(String key) => binding?[key] ?? original?[key];

    if (await _needsGuardWriteReadOnly(
      state,
      id,
      sourceReportId: sourceReportId,
      rawSha256: rawSha256,
      supplementSha256: supplementSha256,
      connectionId: guardField('connection_id'),
      consentGrantId: guardField('consent_grant_id'),
      writerEpoch: guardField('writer_epoch'),
    )) {
      return false;
    }

    if (observations.isEmpty) return true;
    // Settle target: `_quarantine` prefers the observation, else the event.
    Map<String, Object?>? target;
    if (observationSource is String) {
      target = {
        'source_report_id': observationSource,
        'raw': {'sha256': observation?['raw_sha256']},
        'supplement_sha256': observation?['supplement_sha256'],
      };
    } else {
      final e = await loadEvent();
      if (e != null && e['event_id'] == id) target = e;
    }
    if (target == null) return true;
    final settleTarget = target;
    for (final item in observations.where((item) => item.matches(settleTarget))) {
      final link = await state.read(
        'intent_item:${v3Hash(item.scope)}:${item.itemId}',
      );
      if (link?['event_id'] != id ||
          link?['identity'] != item.identity ||
          link?['source_id'] != item.sourceId) {
        continue;
      }
      final handoffKey = 'handoff:$id:${v3Hash(item.scope)}:${item.itemId}';
      final settlementKey = 'settlement:${v3Hash(item.scope)}:${item.itemId}';
      // settleEvent writes both; compare the exact values it would store.
      final expectedHandoff = <String, Object?>{
        ...item.toJson(),
        'event_id': id,
        'kind': 'quarantinedDurable',
        'reference': 'quarantined:$id',
      };
      final expectedSettlement = V3Settlement(
        observation: item,
        eventId: id,
        kind: 'quarantinedDurable',
        reference: 'quarantined:$id',
      ).toJson();
      if (jsonEncode(await state.read(handoffKey)) !=
              jsonEncode(expectedHandoff) ||
          jsonEncode(await state.read(settlementKey)) !=
              jsonEncode(expectedSettlement)) {
        return false;
      }
    }
    return true;
  }

  Future<bool> _reclassifyQuarantinedSuperseded(
    String id,
    String dataset,
    Map<String, Object?> binding,
    String? owner,
    Future<void> Function(V3State, Map<String, Object?>, String, String, String)
    settle,
  ) async {
    await fence();
    return _fenced(
      () => v3Atomic(state, (tx) async {
        final marker = await tx.read('quarantined:$id');
        final body = await tx.read('qbatch:$id');
        final ack = await tx.read('qack:$id');
        if (marker?['reason'] != 'ack_batch_mismatch' ||
            body == null ||
            ack == null ||
            !v3SupersededAckCandidate(ack) ||
            body['purpose'] != 'upload' ||
            inspectV3FrozenBodyReadOnly(
                  id: id,
                  body: body,
                  ack: ack,
                  expectedDataset: dataset,
                  binding: binding,
                  expectedOwner: owner,
                ).kind !=
                'finalize') {
          return false;
        }
        final e = _singleEvent(body)!;
        final source = e['source_report_id'] as String;
        final raw = (e['raw'] as Map)['sha256'];
        final supplement = e['supplement_sha256'];
        final observation = await tx.read('observation:$id');
        if (observation == null ||
            marker!['request_id'] != body['request_id'] ||
            marker['ack_request_id'] != ack['request_id'] ||
            marker['source_report_id'] != source ||
            marker['raw_sha256'] != raw ||
            marker['supplement_sha256'] != supplement ||
            observation['source_report_id'] != source ||
            observation['raw_sha256'] != raw ||
            observation['supplement_sha256'] != supplement ||
            observation['source_revision'] != e['source_revision'] ||
            v3Hash(marker['observation']) !=
                v3Hash(compactV3Observation(observation)) ||
            ['connection_id', 'consent_grant_id', 'writer_epoch'].any(
              (key) =>
                  marker[key] != body[key] ||
                  (observation['binding'] as Map?)?[key] != body[key],
            )) {
          return false;
        }
        final active = await tx.read('batch:$id');
        final priorAck = await tx.read('ack:$id');
        final head = await tx.read('head:$source');
        if (active != null && v3Hash(active) != v3Hash(body) ||
            priorAck != null && v3Hash(priorAck) != v3Hash(ack) ||
            head != null && (head['event'] as Map?)?['event_id'] != id) {
          return false;
        }
        for (final key in [
          'superseded',
          'repair',
          'renewal',
          'receipt',
          'tracking',
          'binding_recovery',
        ]) {
          if (await tx.read('$key:$id') != null) return false;
        }
        if (!await releaseV3ServerSupersededGuard(tx, id, marker)) return false;
        await _writeFinalAck(
          tx,
          id,
          body,
          ack,
          e,
          settle,
          keepExistingAck: priorAck != null,
        );
        await tx.remove('batch:$id');
        return true;
      }),
    );
  }

  Future<void> _writeFinalAck(
    V3State tx,
    String id,
    Map<String, Object?> body,
    Map<String, Object?> ack,
    Map<String, Object?> e,
    Future<void> Function(V3State, Map<String, Object?>, String, String, String)
    settle, {
    bool keepExistingAck = false,
  }) async {
    final row = (ack['results'] as List).single as Map;
    final superseded = v3SupersededWithoutReceipt(row);
    final observation = await tx.read('observation:$id');
    final existing = await tx.read('tracking:$id');
    final receipt = await tx.read('receipt:$id');
    if (superseded && receipt != null) throw const V3StorageWait();
    final tracking = <String, Object?>{
      'event_id': id,
      'event': {
        'event_id': id,
        'source_report_id': e['source_report_id'],
        'source_revision': e['source_revision'],
        'raw': {'sha256': (e['raw'] as Map)['sha256']},
        'supplement_sha256': e['supplement_sha256'],
        if (e['client_observation_sha256'] != null)
          'client_observation_sha256': e['client_observation_sha256'],
      },
      'request_id': body['request_id'],
      'request_digest': v3HashForRequest(body),
      'ack': compactV3Ack(ack),
      'head_namespace': observation?['head_namespace'] is String
          ? observation!['head_namespace']
          : _batchHeadNamespace(body),
      'purpose': body['purpose'],
      'campaign_generation': body['campaign_generation'],
      'manifest_version': body['manifest_version'],
      'run_id': body['run_id'],
      'dataset_key': body['dataset_key'],
      'account_id': body['account_id'],
      if (superseded) 'disposition': 'serverSuperseded',
      'binding': {
        for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
          k: body[k],
      },
      if (observation != null) 'observation': compactV3Observation(observation),
      'finalized_at_ms': existing?['finalized_at_ms'] is int
          ? existing!['finalized_at_ms']
          : now().millisecondsSinceEpoch,
    };
    checkV3Metadata(tracking);
    if (existing?['event'] is Map &&
        (existing?['request_digest'] != tracking['request_digest'] ||
            jsonEncode(compactV3Ack(existing!['ack'] as Map)) !=
                jsonEncode(compactV3Ack(ack)))) {
      throw const V3StorageWait();
    }
    if (row['error'] is Map &&
        (row['error'] as Map)['code'] == 'ownership_excluded') {
      await tx.write('ownership_receipt_note', {
        'code': 'ownership_excluded',
        'source': 'ack',
      });
    }
    if (!keepExistingAck) await tx.write('ack:$id', ack);
    await writeV3Metadata(tx, 'tracking:$id', tracking);
    if (!superseded &&
        row['status'] != 'rejected' &&
        !v3ReceiptPollingFinished(receipt)) {
      await tx.write('receipt_due:$id', {
        'ms': receipt?['_next_poll_ms'] as int? ?? now().millisecondsSinceEpoch,
      });
    } else {
      await tx.remove('receipt_due:$id');
    }
    await settle(
      tx,
      e,
      id,
      superseded ? 'serverSuperseded' : 'delivered',
      'tracking:$id',
    );
  }

  /// [verified] says whether [ack] passed `validateV3Ack` against [body]. Only a
  /// verified copy may queue its challenge (M1e table A); an unverified copy is
  /// held (`unknownProtocol`) or recorded as untrusted, never queued. The flag
  /// has no default on purpose.
  Future<void> _rememberLateAck(
    String id,
    Map<String, Object?> ack, {
    required Map<String, Object?> body,
    required bool verified,
    bool unknownProtocol = false,
  }) async {
    await fence();
    await _fenced(
      () => v3Atomic(state, (tx) async {
        final key = 'late_ack:$id:${v3Hash(ack)}';
        if (await tx.read(key) != null) return;
        await tx.write(key, ack);
      }),
    );
  }

  bool _terminalPublished(Map<String, Object?>? row) =>
      row?['_validated'] == true &&
      row?['attested'] == true &&
      row?['state'] == 'published';

  /// Repair legacy receipt/due splits and new tracking work in one scan.
  /// Only rows requiring a change enter a transaction and recheck live state.
  Future<void> _repairReceiptWork() async {
    if (state is SqlBacked) {
      for (final id in await sqlV3ReceiptRepairs(state as SqlBacked)) {
        await fence();
        await _fenced(
          () => v3Atomic(state, (tx) async {
            final receipt = await tx.read('receipt:$id'),
                tracking = await tx.read('tracking:$id');
            final rows = (tracking?['ack'] as Map?)?['results'];
            final rejected =
                rows is List &&
                rows.length == 1 &&
                rows.single is Map &&
                (rows.single as Map)['status'] == 'rejected';
            final retired =
                tracking?['purpose'] == 'campaign' ||
                (receipt?['_head_namespace'] is String &&
                    (receipt!['_head_namespace'] as String).startsWith(
                      'campaign:',
                    )) ||
                await tx.read('campaign_target_for:$id') != null;
            if (await v3IsInactive(tx, id) ||
                v3ReceiptPollingFinished(receipt) ||
                rejected ||
                v3ServerSupersededTrackingCandidate(tracking) ||
                retired) {
              await tx.remove('receipt_due:$id');
            } else if (await tx.read('receipt_due:$id') == null) {
              await tx.write('receipt_due:$id', {
                'ms':
                    receipt?['_next_poll_ms'] as int? ??
                    now().millisecondsSinceEpoch,
              });
            }
          }),
        );
      }
      return;
    }
    final receipts = await state.entries('receipt:');
    final tracking = await state.entries('tracking:');
    final due = await state.entries('receipt_due:');
    final inactive = {
      for (final key in (await state.entries('quarantined:')).keys)
        key.substring('quarantined:'.length),
      for (final key in (await state.entries('superseded:')).keys)
        key.substring('superseded:'.length),
    };
    final ids = {
      for (final key in receipts.keys) key.substring('receipt:'.length),
      for (final key in tracking.keys) key.substring('tracking:'.length),
    };
    for (final id in ids) {
      final receipt = receipts['receipt:$id'];
      final record = tracking['tracking:$id'];
      final results = (record?['ack'] as Map?)?['results'];
      final rejected =
          results is List &&
          results.length == 1 &&
          results.single is Map &&
          (results.single as Map)['status'] == 'rejected';
      final terminal =
          inactive.contains(id) ||
          rejected ||
          v3ReceiptPollingFinished(receipt) ||
          v3ServerSupersededTrackingCandidate(record);
      if (terminal
          ? !due.containsKey('receipt_due:$id')
          : due.containsKey('receipt_due:$id')) {
        continue;
      }
      // A malformed receipt without usable origin remains unresolved.
      if (!terminal &&
          record?['event'] is! Map &&
          receipt?['_source_report_id'] is! String) {
        continue;
      }
      await fence();
      await _fenced(
        () => v3Atomic(state, (tx) async {
          final liveReceipt = await tx.read('receipt:$id');
          final liveTracking = await tx.read('tracking:$id');
          final rows = (liveTracking?['ack'] as Map?)?['results'];
          final liveRejected =
              rows is List &&
              rows.length == 1 &&
              rows.single is Map &&
              (rows.single as Map)['status'] == 'rejected';
          if (await v3IsInactive(tx, id) ||
              v3ReceiptPollingFinished(liveReceipt) ||
              v3ServerSupersededTrackingCandidate(liveTracking) ||
              liveRejected) {
            await tx.remove('receipt_due:$id');
          } else if (await tx.read('receipt_due:$id') == null) {
            await tx.write('receipt_due:$id', {
              'ms':
                  liveReceipt?['_next_poll_ms'] as int? ??
                  now().millisecondsSinceEpoch,
            });
          }
        }),
      );
    }
    if (await state.read('receipt_due_backfilled') == null) {
      await fence();
      await _fenced(() => state.write('receipt_due_backfilled', {'v': 1}));
    }
  }

  /// One receipts query batch (≤20 ids). Returns per-id buckets.
  /// Re-polled rows land in `repolled_<bucket>` keys so fresh-run counts
  /// (`acked`/`waiting`/`published`) are never inflated by catch-up polls.
  ///
  /// Q4: the whole 20-row answer is stored in ONE write transaction instead of
  /// one per row. A row the server contradicts still only stops the rows after
  /// it: everything validated before it is committed in that same transaction
  /// and the same error is raised (C3 — a bad row must never hold back the
  /// rows that were fine).
  Future<void> _pollReceipts(
    Map<String, int> result,
    String datasetKey,
    List<_ReceiptQuery> queries,
  ) async {
    for (var i = 0; i < queries.length; i += 20) {
      final chunk = queries.sublist(i, (i + 20).clamp(0, queries.length));
      await freshnessCheckpoint?.call();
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
      // Validate in server order first. Only the prefix before the first
      // contradiction is written; that prefix (and only it) commits, then the
      // original error is rethrown exactly as the per-row loop did.
      final pending = <_ReceiptBatchRow>[];
      FormatException? failure;
      for (final q in chunk) {
        final rawRow = byId[q.id];
        try {
          validateV3ReceiptEvidence(
            rawRow,
            eventId: q.id,
            event: q.event,
            receiptId: q.receiptId,
          );
        } on FormatException catch (error) {
          failure = error;
          break;
        }
        final row = rawRow as Map;
        final status = row['state'];
        final validated = {...compactV3Receipt(row), '_validated': true};
        final published = _terminalPublished(validated);
        final notPublic = status == 'not_public' && row['attested'] == true;
        final pollingFinished =
            published || v3NonPollingReceiptStates.contains(status);
        final nextMs = pollingFinished
            ? null
            : now()
                  .add(
                    _receiptProcessing(status)
                        ? const Duration(minutes: 15)
                        : const Duration(hours: 24),
                  )
                  .millisecondsSinceEpoch;
        pending.add(
          _ReceiptBatchRow(
            query: q,
            row: row,
            validated: validated,
            published: published,
            notPublic: notPublic,
            nextMs: nextMs,
          ),
        );
      }
      if (pending.isNotEmpty) {
        await fence();
        final inactive = <String>{};
        await _fenced(
          () => v3Atomic(state, (tx) async {
            // The whole batch shares this one upload-lease renewal (C4).
            for (final p in pending) {
              final q = p.query;
              // The inactive decision is made in THIS transaction, so
              // receipt:/late_receipt: routing matches the state being written.
              if (await v3IsInactive(tx, q.id)) {
                inactive.add(q.id);
                await tx.write(
                  'late_receipt:${q.id}:${v3Hash(p.row)}',
                  p.row.cast<String, Object?>(),
                );
                continue;
              }
              final tracking = await tx.read('tracking:${q.id}');
              final observation = tracking?['observation'];
              await writeV3Metadata(tx, 'receipt:${q.id}', {
                ...p.validated,
                '_source_report_id': q.event['source_report_id'],
                '_ack_bound': true,
                '_observation_created_ms': observation is Map
                    ? observation['created_at_ms']
                    : null,
                '_binding': v3Hash(tracking?['binding']),
                '_next_poll_ms': ?p.nextMs,
                // 인계 정보 (P2-A handoff): 소유 lane·generation namespace를
                // _ReceiptQuery가 들고 오므로 처리 worker와 무관하게 정확하다.
                // 복구 batch는 원본 batch에서, 신규 event는 생성 worker에서,
                // due 재조회는 저장된 값에서 가져온다.
                '_head_namespace': q.headNamespace,
              });
              if (p.nextMs == null) {
                await tx.remove('receipt_due:${q.id}');
              } else {
                await tx.write('receipt_due:${q.id}', {'ms': p.nextMs});
              }
            }
          }),
        );
        // Count only rows the committed transaction stored as active receipts;
        // inactive rows keep their old "stored, not counted" behaviour.
        for (final p in pending) {
          if (inactive.contains(p.query.id)) continue;
          final bucket = p.published
              ? 'published'
              : (p.notPublic ? 'not_public' : 'waiting');
          final key = p.query.repolled ? 'repolled_$bucket' : bucket;
          result[key] = (result[key] ?? 0) + 1;
        }
      }
      if (failure != null) throw failure;
    }
  }

  bool _receiptProcessing(Object? state) =>
      state == 'parse_pending' || state == 'received';

  Future<bool> _hasDueReceipt() async {
    final at = now();
    final backing = state;
    if (backing is SqlBacked) {
      final due = await sqlV3ReceiptDue(backing as SqlBacked, at);
      return due != null && !due.isAfter(at);
    }
    return (await state.entries('receipt_due:')).values.any(
      (row) => (row['ms'] as int? ?? 0) <= at.millisecondsSinceEpoch,
    );
  }

  Future<void> _pollDueReceipts(
    Map<String, int> result,
    String datasetKey, {
    bool pollStoredReceipts = true,
    Set<String> freshIds = const {},
    bool Function(String id)? eventAllowed,
    bool oneChunk = false,
  }) async {
    final nowMs = now().millisecondsSinceEpoch;
    late final Stream<MapEntry<String, Map<String, Object?>>> due;
    if (state is SqlBacked) {
      due = sqlV3ReceiptDueEntries(
        state as SqlBacked,
        nowMs: nowMs,
        freshIds: freshIds,
      );
    } else {
      final rows = (await state.entries('receipt_due:')).entries.toList()
        ..sort(
          (a, b) => (a.value['ms'] as int? ?? 0).compareTo(
            b.value['ms'] as int? ?? 0,
          ),
        );
      due = Stream.fromIterable(rows);
    }
    final fresh = <_ReceiptQuery>[], repolled = <_ReceiptQuery>[];
    final chunk = <_ReceiptQuery>[];
    await for (final entry in due) {
      if (fresh.length + repolled.length + chunk.length >= 20) break;
      final id = entry.key.substring('receipt_due:'.length);
      // I10e: do not allocate a receipt request for an unresolved target either.
      // Keep its due/tracking evidence for a later unambiguous run.
      if (entry.value['report_state'] == true ||
          (eventAllowed != null && !eventAllowed(id))) {
        continue;
      }
      if ((entry.value['ms'] as int? ?? 0) > nowMs && !freshIds.contains(id)) {
        continue;
      }
      await fence();
      if (await v3IsInactive(state, id)) {
        await _fenced(() => state.remove(entry.key));
        continue;
      }
      final row = await state.read('receipt:$id');
      if (v3ReceiptPollingFinished(row)) {
        await _fenced(() => state.remove(entry.key));
        continue;
      }
      // Preserve immediate receipt checks on an explicit send of an active
      // event. Reselecting a non-progressing receipt keeps its long interval.
      final isFresh = freshIds.contains(id) &&
          (row?['_validated'] != true || _receiptProcessing(row?['state']));
      if ((entry.value['ms'] as int? ?? 0) > nowMs && !isFresh) continue;
      if (!pollStoredReceipts && row != null) continue;
      final tracking = await state.read('tracking:$id');
      if (v3ServerSupersededTrackingCandidate(tracking)) continue;
      Map<String, Object?>? event;
      String? ns;
      if (tracking?['event'] is Map) {
        event = (tracking!['event'] as Map).cast<String, Object?>();
        ns = tracking['head_namespace'] as String?;
      } else if (row?['_source_report_id'] is String &&
          row?['_head_namespace'] is String) {
        // Backward-compatible receipt handoff with explicit origin only.
        ns = row!['_head_namespace'] as String;
        final head = await state.read('head:$ns${row['_source_report_id']}');
        event = (head?['event'] as Map?)?.cast<String, Object?>();
      }
      if (event == null || event['event_id'] != id || ns == null) continue;
      final ack =
          await state.read('ack:$id') ??
          tracking?['ack'] as Map<String, Object?>?;
      final rows = ack?['results'];
      if (rows is! List || rows.length != 1 || rows.single is! Map) continue;
      final ackRow = rows.single as Map;
      if (ackRow['status'] == 'rejected' || ackRow['receipt_id'] is! String) {
        continue;
      }
      final q = _ReceiptQuery(
        id: id,
        event: event,
        receiptId: ackRow['receipt_id'] as String,
        headNamespace: ns,
        repolled: row != null && !isFresh,
      );
      (oneChunk ? chunk : q.repolled ? repolled : fresh).add(q);
    }
    if (chunk.isEmpty && fresh.isEmpty && repolled.isEmpty) return;
    await RuntimeDiagnostics.uploadStep(UploadStep.pollReceipts, () async {
      if (oneChunk) {
        await _pollReceipts(result, datasetKey, chunk);
      } else {
        await _pollReceipts(result, datasetKey, fresh);
        await _pollReceipts(result, datasetKey, repolled);
      }
    });
  }
}

class _ReceiptQuery {
  const _ReceiptQuery({
    required this.id,
    required this.event,
    required this.receiptId,
    required this.headNamespace,
    required this.repolled,
  });
  final bool repolled;
  final String id;
  final Map<String, Object?> event;
  final String receiptId;

  /// 이 receipt가 속한 lane·generation head namespace (P2-A handoff).
  /// fresh 조회는 소유 batch·worker에서, due 조회는 저장된 인계 정보에서
  /// 가져온다.
  final String headNamespace;
}

/// One validated row of a receipts answer, ready to be written in the batch
/// transaction (Q4). Keeping the derived values here makes the transaction
/// body a pure sequence of state writes.
class _ReceiptBatchRow {
  const _ReceiptBatchRow({
    required this.query,
    required this.row,
    required this.validated,
    required this.published,
    required this.notPublic,
    required this.nextMs,
  });
  final _ReceiptQuery query;
  final Map row;
  final Map<String, Object?> validated;
  final bool published;
  final bool notPublic;
  final int? nextMs;
}

class _ResumeDecision {
  const _ResumeDecision(this.kind, [this.reason]);
  final String kind;
  final String? reason;
}

String _failureTransition(V3Failure error) {
  final status = error.httpStatus;
  if (status == 429 || (status != null && status >= 500)) return 'wait';
  if (uploadSessionRejected(error.code, status: status, mode: error.mode)) {
    return 'renew';
  }
  if (['signature_invalid', 'request_conflict'].contains(error.code) &&
      !error.retryable &&
      error.mode == null &&
      (status == null ||
          status == (error.code == 'request_conflict' ? 409 : 403))) {
    return 'quarantine';
  }
  return 'wait';
}

/// Domain selection waits roll back the original shared SQL transaction and
/// remain per-source waits, including retained legacy origin selection.
class _SelectionDeferred extends V3Failure {
  _SelectionDeferred(this.original)
    : super('selection_deferred', retryable: false);
  final StateError original;
}

class _LegacySelectionRequired extends V3Failure {
  const _LegacySelectionRequired()
    : super('legacy_selection_required', retryable: true);
}
