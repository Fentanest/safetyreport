import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import '../challenge/challenge_join.dart';
import 'dart:convert';
import 'dart:typed_data';
import '../attestation/session_contract.dart';
import '../attestation/upload_session_cache.dart';
import '../community_store.dart' show newUuidV4;
import 'client.dart';
import 'persistence.dart';
import 'wire.dart';
import 'settlement.dart';
import 'metadata.dart';
import 'campaign_target.dart';
import 'legacy_outbox.dart';
import 'product_authority.dart';
import 'source_queue.dart' show v3FinalSourceStates;
import 'binding_recovery.dart';
import '../ownership/upload_gate.dart';
export 'settlement.dart';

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
    this.renewRejectedSession = false,
    this.journalEvidence,
    this.legacyCurrent,
    this.challenge,
    this.legacySelection,
    this.ownershipRules,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  /// D88 local rules (own exclusions, owed re-read revision floors). Null =
  /// read them from the current auth unit's applied snapshot, if any.
  final Future<OwnershipLocalRules?> Function()? ownershipRules;
  final Future<Map<String, Object?>?> Function(Map<String, Object?> input)?
  journalEvidence;
  final Future<bool> Function(DatabaseExecutor)? legacyCurrent;

  /// M1e: stores an ACK's challenge in the same transaction as the ACK.
  /// Null keeps the lane exactly as before (tests, tools).
  final V3ChallengeJoin? challenge;
  final LegacySelectionExecutor? legacySelection;
  final bool renewRejectedSession;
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

  /// D88 reupload floors for this run (source key -> minimum source revision).
  Map<String, OwnershipOwedReupload> _reuploadOwed = const {};

  Future<Map<String, Object?>> event(
    Map<String, Object?> rawEvent, {
    Map<String, Object?>? binding,
    // Campaign lane은 journal에서 검증한 revision을 그대로 싣는다.
    // head가 있으면 revision·content가 같은 때만 재사용하고,
    // 다르면 덮어쓰지 않고 실패한다 (호출자는 unresolved로 둔다).
    int? revisionOverride,
  }) async {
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
    final floor = sharedMax > normalRev ? sharedMax : normalRev;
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
    // An owed re-read (award_to_b) needs a FRESH event (new event_id) at a
    // revision >= the requirement, once per requirement revision. A prior
    // rejected event of equal content must not be replayed. After that, the
    // normal head reuse keeps resends idempotent.
    final owed = revisionOverride == null
        ? _reuploadOwed[v3SourceKey(sourceId)]
        : null;
    final owedMarker = owed == null ? null : 'reupload_event:${owed.token}';
    final needsFresh = owed != null && await state.read(owedMarker!) == null;
    if (!repaired &&
        !needsFresh &&
        h != null &&
        h['content'] == content &&
        h['binding'] == bindingHash &&
        h['event'] is Map) {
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
      if (owed != null && BigInt.from(revision) < owed.floor) {
        revision = owed.floor.toInt();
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
    await state.write(headKey, {
      'revision': revision,
      'content': content,
      'binding': bindingHash,
      'event': row,
    });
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
      selected = await v3Atomic<Map<String, Object?>?>(state, (tx) async {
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
          legacyCurrent: legacyCurrent,
        ).._reuploadOwed = _reuploadOwed;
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
        if (tx is SqlV3State) await tx.db.execute('SAVEPOINT v3_intent_links');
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
      });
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
          legacyCurrent: authority.current,
        ).._reuploadOwed = _reuploadOwed;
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
    try {
      for (var renewal = 0; ; renewal++) {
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
            observations: observations,
            accountId: accountId,
          );
        } on V3Failure catch (error) {
          if (!renewRejectedSession ||
              renewal != 0 ||
              !uploadSessionRejected(
                error.code,
                status: error.httpStatus,
                mode: error.mode,
              )) {
            rethrow;
          }
          // The rejected batch was moved to renewal by _run. Rebuild from that
          // preserved origin once; never patch an already signed request.
        }
      }
    } on V3Failure catch (error) {
      if ((error.retryable || error.queueHold) && error.code != 'cooldown') {
        try {
          await state.write('retry', {
            'after_ms': now().add(error.retryAfter).millisecondsSinceEpoch,
          });
        } catch (_) {
          throw const V3StorageWait();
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
  }) async {
    await fence();
    V3Failure? ownershipHold;
    if (api is OwnershipAwareV3Api) {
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
    if (ownershipRules == null && api is OwnershipRulesV3Api) {
      await (api as OwnershipRulesV3Api).refreshOwnershipRulesIfDue();
    }
    var rules = await _resolveRules();
    _reuploadOwed = rules?.owed ?? const {};
    if (rules != null && rules.excluded.isNotEmpty) {
      inputs = [
        for (final input in inputs)
          if (!rules.holds(input['source_report_id'])) input,
      ];
    }
    final result = V3UploadResult();
    final campaignAudit = V3CampaignTargets(
      state: state,
      run: purpose == 'campaign' ? await runId() : '',
      dataset: datasetKey,
      account: accountId,
      binding: binding,
      generation: campaignGeneration,
      manifest: manifestVersion,
      revisions: revisionOverrides,
      attemptSeq: campaignAttemptOfNamespace(headNamespace),
    );
    final campaign = purpose == 'campaign' ? campaignAudit : null;
    await campaignAudit.prepare(campaign == null ? const [] : inputs);
    final selectedNormalEvents = <String>{};
    bool eventAllowed(String id) => campaign != null
        ? campaignAudit.allowsEvent(id)
        : campaignAudit.allowsOutsideCampaign(id) ||
              selectedNormalEvents.contains(id);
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
          eventAllowed: campaignAudit.allowsOutsideCampaign,
        );
      }
      result['ownership_blocked'] = 1;
      return result;
    }
    final settled = <String>{};
    Future<bool> networkAllowed() async =>
        ((await state.read('retry'))?['after_ms'] as int? ?? 0) <=
        now().millisecondsSinceEpoch;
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
      String reference,
    ) async {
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
      }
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
            link?['identity'] != item.identity) {
          return null;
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
    final batches = await state.entries('batch:');
    for (final entry in (await state.entries('quarantined:')).entries) {
      final id = entry.key.substring('quarantined:'.length);
      await fence();
      await v3Atomic(state, (tx) async {
        final marker = await tx.read(entry.key);
        if (marker == null) return;
        if (!batches.containsKey('batch:$id')) {
          // I3/I8: orphan legacy markers still supply unresolved membership.
          // The repair tombstone is authoritative even without an active batch.
          await quarantineEntry(
            tx,
            keyId: id,
            reason: 'legacy_marker',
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
      });
      countedInactive.add(id);
      result['quarantined'] = result['quarantined']! + 1;
    }
    for (final entry in batches.entries) {
      await fence();
      final id = entry.key.substring('batch:'.length), body = entry.value;
      final originalEvent = _singleEvent(body);
      if (purpose == 'upload' &&
          headNamespace.isEmpty &&
          binding != null &&
          body['purpose'] == 'upload' &&
          body['consent_grant_id'] == binding['consent_grant_id'] &&
          (body['connection_id'] != binding['connection_id'] ||
              body['writer_epoch'] != binding['writer_epoch']) &&
          !await v3IsInactive(state, id) &&
          eventAllowed(id)) {
        final recovered = await V3BindingRecovery(
          state: state,
          api: api,
          current: current,
          now: now,
        ).resolve(id, dataset: datasetKey, owner: accountId, binding: binding);
        if (recovered.disposition == V3BindingDisposition.notReceived) {
          await _transition(id, body, await state.read('ack:$id'), (tx) async {
            await tx.write('superseded:$id', body);
            await tx.remove('batch:$id');
          });
        } else {
          final source = originalEvent?['source_report_id'];
          final changedInput = inputs.any(
            (input) =>
                input['source_report_id'] == source &&
                ((input['raw'] as Map?)?['sha256'] !=
                        (originalEvent?['raw'] as Map?)?['sha256'] ||
                    input['supplement_sha256'] !=
                        originalEvent?['supplement_sha256']),
          );
          if (source is String &&
              (!changedInput ||
                  recovered.disposition == V3BindingDisposition.unresolved)) {
            waitingSources.add(source);
          }
          if (recovered.disposition != V3BindingDisposition.complete) {
            result['waiting'] = result['waiting']! + 1;
          }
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
        await state.remove('receipt_due:$id');
        continue;
      }
      if (decision.kind == 'skip') {
        if (countedInactive.add(id)) {
          result['quarantined'] = result['quarantined']! + 1;
        }
        // Skip was decided before decoding. Bounded legacy evidence repair is
        // local only, and cannot authorize sending or re-signing.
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
      if (decision.kind == 'finalize') {
        if (!await _finalize(id, body, cached!, settleEvent)) continue;
      }
      events[id] = ev!;
    }
    // Definitive session renewal is durable work too. It must not depend on
    // fresh inputs or a mutable head to recover the original event/origin.
    for (final entry in (await state.entries('renewal:')).entries) {
      final id = entry.key.substring('renewal:'.length);
      if (batches.containsKey('batch:$id') ||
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
        renewalOrigins[id] = body;
      } else if (decision.kind == 'supersede' ||
          decision.kind == 'quarantine') {
        await fence();
        await v3Atomic(state, (tx) async {
          if (jsonEncode(await tx.read(entry.key)) != jsonEncode(entry.value)) {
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
        });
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
            await v3Atomic(state, (tx) async {
              if (jsonEncode(await tx.read('tracking:$id')) !=
                      jsonEncode(tracking) ||
                  await v3IsInactive(tx, id)) {
                return;
              }
              await settleEvent(
                tx,
                e.cast<String, Object?>(),
                id,
                'delivered',
                'tracking:$id',
              );
            });
            saved = await loadSettlement(item);
          }
        }
      }
      if (saved != null && settled.add(item.itemId)) {
        result.settlements.add(V3Settlement.fromJson(saved));
      }
    }
    for (final input in inputs.take(20)) {
      await fence();
      // I5/I6: completion excludes ITEMS, not all aliases of their content.
      final remaining = observations
          .where((o) => !settled.contains(o.itemId))
          .toList();
      if (observations.any((o) => o.matches(input)) &&
          !remaining.any((o) => o.matches(input))) {
        continue;
      }
      if (waitingSources.contains(input['source_report_id'])) continue;
      try {
        Map<String, Object?>? e;
        if (campaign != null) {
          final evidence = await journalEvidence?.call(input);
          await fence();
          try {
            e = await campaign.select(input, (tx, target) async {
              final selector = V3Upload(
                api: api,
                state: tx,
                session: session,
                sequence: sequence,
                sign: sign,
                current: () async => true,
                runId: runId,
                headNamespace: target.headNamespace,
                now: now,
                journalEvidence: (_) async => evidence,
              ).._reuploadOwed = _reuploadOwed;
              try {
                return await selector.event(
                  input,
                  binding: binding,
                  revisionOverride: target.revision,
                );
              } on StateError catch (error) {
                throw _SelectionDeferred(error);
              }
            });
          } on _SelectionDeferred catch (deferred) {
            throw deferred.original;
          }
        } else {
          e = await _selectAndLink(
            input,
            remaining,
            binding,
            revisionOverrides?[input['source_report_id'] as String],
          );
        }
        if (e == null) {
          result['waiting'] = result['waiting']! + 1;
          continue;
        }
        final id = e['event_id'] as String;
        if (await v3IsInactive(state, id)) continue;
        if (campaign == null && !campaignAudit.isCampaignEvent(id)) {
          selectedNormalEvents.add(id);
        }
        if (!eventAllowed(id)) {
          result['waiting'] = result['waiting']! + 1;
          continue;
        }
        if (campaign != null) {
          final body = await state.read('batch:$id');
          if (body != null) {
            final cached = await state.read('ack:$id');
            final decision = await _decide(
              id,
              body,
              cached,
              datasetKey,
              binding,
              accountId,
            );
            if (decision.kind == 'finalize') {
              if (!await _finalize(id, body, cached!, settleEvent)) continue;
            } else if (decision.kind != 'resend') {
              result['waiting'] = result['waiting']! + 1;
              continue;
            }
          }
        }
        events[id] = e;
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
          await v3Atomic(state, (tx) async {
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
          });
        }
      }
    }
    IssuedUploadSession? issued;
    // Stored batch/renewal events (not only fresh inputs) are judged by the
    // same rules; the HTTP boundary re-checks after any refresh.
    final heldRules = rules;
    // Normal selected sources lead the HTTP order, including their original
    // batch/renewal. Other sources cannot make old failures a fresh prerequisite.
    final ordered = <Map<String, Object?>>[];
    final used = <String>{};
    if (purpose == 'upload' && headNamespace.isEmpty) {
      for (final input in inputs.take(20)) {
        for (final event in events.values) {
          if (event['source_report_id'] == input['source_report_id'] &&
              used.add(event['event_id'] as String)) {
            ordered.add(event);
          }
        }
      }
    }
    for (final event in events.values) {
      if (used.add(event['event_id'] as String)) ordered.add(event);
    }
    for (final e in ordered) {
      await fence();
      final id = e['event_id'] as String;
      // I10e common boundary: every producer (batch, renewal, fresh) reaches
      // this check before session supply, request/sequence allocation or sign.
      if (!eventAllowed(id)) {
        result['waiting'] = result['waiting']! + 1;
        continue;
      }
      if (await v3IsInactive(state, id)) continue;
      var ack =
          await state.read('ack:$id') ??
          (await state.read('tracking:$id'))?['ack'] as Map<String, Object?>?;
      if (ack == null) {
        if (heldRules != null && heldRules.holds(e['source_report_id'])) {
          // Held, never sent: the stored batch/renewal and any ACK stay as is.
          result['ownership_excluded_local'] =
              (result['ownership_excluded_local'] ?? 0) + 1;
          continue;
        }
        if (!await networkAllowed()) {
          result['waiting'] = result['waiting']! + 1;
          continue;
        }
        var body = await state.read('batch:$id');
        try {
          if (body == null) {
            // D90: no session/sequence/signature before an applied complete
            // snapshot supplies the revision; the stored state stays as is.
            final pin = await _signingPin();
            final acr = pin?.acr;
            if (pin == null || acr == null) {
              result['waiting'] = result['waiting']! + 1;
              result['ownership_snapshot_pending'] =
                  (result['ownership_snapshot_pending'] ?? 0) + 1;
              continue;
            }
            issued ??= await session();
            if (binding != null &&
                binding.keys.any(
                  (k) => issued!.scope.fields[k] != binding[k],
                )) {
              throw const V3Failure('context_mismatch', retryable: false);
            }
            final origin = renewalOrigins[id];
            final signed = await signV3Batch(
              v3Envelope(
                session: issued,
                events: [e],
                sequence: await sequence(issued.sessionId),
                runId:
                    origin?['run_id'] as String? ??
                    campaign?.run ??
                    await runId(),
                version: version,
                trigger: trigger,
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
            );
            body = signed.body;
            final a0 = api as Object;
            if (a0 is OwnershipRulesV3Api && body['request_id'] is String) {
              a0.notePreparation(body['request_id'] as String, pin.stamp);
            }
            await fence();
            final canonical = body;
            await v3Atomic(state, (tx) async {
              await recordCampaignRequest(tx, canonical);
              await tx.write('batch:$id', canonical);
            });
          }
          // Reclassify immediately before HTTP; never send an unvalidated cache.
          final decision = await _decide(
            id,
            body,
            null,
            datasetKey,
            binding,
            accountId,
          );
          if (decision.kind != 'resend') continue;
          await fence();
          await v3Atomic(state, (tx) => recordCampaignRequest(tx, body!));
          ack = await api.post('community-ingest-v3', body, compressed: true);
          try {
            validateV3Ack(ack, body, v3HashForRequest(body));
          } on FormatException catch (error) {
            if (error.message == 'ack_unknown') {
              final saved = await _transition(
                id,
                body,
                null,
                (tx) => tx.write('ack:$id', ack!),
              );
              if (!saved) {
                await _rememberLateAck(
                  id,
                  ack,
                  body: body,
                  verified: false,
                  unknownProtocol: true,
                );
              }
              result['waiting'] = result['waiting']! + 1;
            } else {
              final moved = await _quarantine(
                id,
                body,
                ack,
                'ack_batch_mismatch',
                settleEvent,
                expectedAck: null,
                freshAck: true,
              );
              if (moved) {
                result['quarantined'] = result['quarantined']! + 1;
              } else {
                await _rememberLateAck(id, ack, body: body, verified: false);
              }
            }
            continue;
          }
          if (!await _finalize(id, body, ack, settleEvent, freshAck: true)) {
            continue;
          }
          result['sent'] = result['sent']! + 1;
        } on FormatException catch (error) {
          if (['raw_too_large', 'envelope_too_large'].contains(error.message)) {
            await fence();
            await state.write('blocked:$id', {'code': error.message});
            result['blocked'] = result['blocked']! + 1;
            continue;
          }
          if ([
            'response_invalid',
            'response_too_large',
          ].contains(error.message)) {
            await fence();
            await state.write('protocol_wait:$id', {
              'code': error.message,
              'request_id': body?['request_id'],
            });
            result['waiting'] = result['waiting']! + 1;
            continue;
          }
          rethrow;
        } on V3Failure catch (error) {
          // A 403 is not a durable per-event decision. Keep the exact pending
          // body/event/content for rediscovery; no quarantine or new UUID.
          if ((error.code == 'ownership_refresh_required' ||
                  error.code == 'ownership_rebuild_required') &&
              body != null) {
            // The exact stored bytes were refused BEFORE any write (a committed
            // replay would have returned its stored ACK). Never resend or patch
            // them: keep them as the renewal origin and rebuild a NEW envelope
            // for the same event after the next complete snapshot refresh.
            await _transition(id, body, null, (tx) async {
              await tx.write('renewal:$id', {'body': body, 'code': error.code});
              await tx.remove('batch:$id');
            });
            rethrow;
          }
          if (error.queueHold && !error.definitiveOwnershipRejection) rethrow;
          final transition = error.definitiveOwnershipRejection
              ? 'renew'
              : _failureTransition(error);
          if (transition == 'renew' && body != null) {
            // Preserve event/origin and exact rejected request for audit. Only
            // definitive session errors permit a new envelope next time.
            await _transition(id, body, null, (tx) async {
              await tx.write('renewal:$id', {'body': body, 'code': error.code});
              await tx.remove('batch:$id');
            });
          } else if (transition == 'quarantine' && body != null) {
            final moved = await _quarantine(
              id,
              body,
              null,
              'definitive_reject_${error.code}',
              settleEvent,
            );
            if (moved) {
              result['quarantined'] = result['quarantined']! + 1;
            } else {
              result['waiting'] = result['waiting']! + 1;
            }
            continue;
          }
          rethrow;
        }
      }
      if (await state.read('tracking:$id') == null) {
        result['waiting'] = result['waiting']! + 1;
        continue;
      }
      final row = (ack['results'] as List).single as Map;
      if (row['status'] == 'rejected') {
        if (row['error'] is Map &&
            (row['error'] as Map)['code'] == 'ownership_excluded') {
          result['ownership_excluded'] =
              (result['ownership_excluded'] ?? 0) + 1;
        }
        result['blocked'] = result['blocked']! + 1;
        continue;
      }
      result['acked'] = result['acked']! + 1;
      // The same identity can enter a new queue UUID after a caller restart.
      final tracking = await state.read('tracking:$id');
      if (tracking != null) {
        await fence();
        await v3Atomic(
          state,
          (tx) => settleEvent(tx, e, id, 'delivered', 'tracking:$id'),
        );
      }
    }
    await fence();
    // Snapshot enumeration avoids N per-row DB reads on each campaign slice.
    // Tracking + due are sufficient with inputs=[], no mutable head required.
    await _repairReceiptWork();
    if (await networkAllowed()) {
      await _pollDueReceipts(
        result,
        datasetKey,
        pollStoredReceipts: pollStoredReceipts,
        freshIds: events.keys.toSet(),
        eventAllowed: eventAllowed,
      );
    }
    for (final item in observations) {
      if (settled.contains(item.itemId)) continue;
      final row = await loadSettlement(item);
      if (row != null) {
        settled.add(item.itemId);
        result.settlements.add(V3Settlement.fromJson(row));
      } else {
        result.unsettled[item.itemId] = 'waiting';
      }
    }
    if (!await networkAllowed() &&
        (await state.entries('receipt_due:')).isNotEmpty) {
      result['waiting'] = result['waiting']! + 1;
    }
    return result;
  }

  Map<String, Object?>? _singleEvent(Map<String, Object?> body) {
    final rows = body['events'];
    if (rows is! List || rows.length != 1 || rows.single is! Map) return null;
    return (rows.single as Map).cast<String, Object?>();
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
    if (await state.read('quarantined:$id') != null) {
      return const _ResumeDecision('skip');
    }
    if (await state.read('superseded:$id') != null) {
      return const _ResumeDecision('skip_superseded');
    }
    if (body['_v3_decode_error'] is String) {
      return _ResumeDecision('quarantine', body['_v3_decode_error'] as String);
    }
    if (body['storage_version'] != null && body['storage_version'] != 3) {
      return const _ResumeDecision('quarantine', 'unsupported_version');
    }
    final e = _singleEvent(body);
    if (e == null ||
        e['event_id'] is! String ||
        (e['event_id'] as String).isEmpty) {
      return const _ResumeDecision('quarantine', 'decode_failure_shape');
    }
    if (e['event_id'] != id) {
      return const _ResumeDecision('quarantine', 'key_mismatch');
    }
    if (body['dataset_key'] is! String ||
        body['account_id'] is! String ||
        (body['account_id'] as String).isEmpty) {
      return const _ResumeDecision('quarantine', 'scope_shape');
    }
    if (body['dataset_key'] != dataset ||
        (owner != null && body['account_id'] != owner)) {
      return const _ResumeDecision('quarantine', 'scope_mismatch');
    }
    if (e['source_report_id'] is! String ||
        e['raw'] is! Map ||
        (e['raw'] as Map)['sha256'] is! String ||
        e['supplement_sha256'] is! String ||
        e['source_revision'] is! int) {
      return const _ResumeDecision('quarantine', 'decode_failure_shape');
    }
    for (final key in ['connection_id', 'consent_grant_id']) {
      if (body[key] != null &&
          (body[key] is! String || (body[key] as String).isEmpty)) {
        return const _ResumeDecision('quarantine', 'scope_shape');
      }
    }
    if (body['writer_epoch'] != null &&
        (body['writer_epoch'] is! int || (body['writer_epoch'] as int) < 1)) {
      return const _ResumeDecision('quarantine', 'scope_shape');
    }
    if ([
      'connection_id',
      'consent_grant_id',
      'writer_epoch',
    ].any((k) => body[k] == null)) {
      return const _ResumeDecision('wait', 'binding_unresolved');
    }
    if (body['protocol'] != 3 ||
        body['protocol'] is! int ||
        body['contract'] != 'community-ingest-v3' ||
        [
          'session_id',
          'key_id',
          'policy_version',
          'signature',
        ].any((k) => body[k] is! String || (body[k] as String).isEmpty) ||
        body['consent_epoch'] is! int ||
        (body['consent_epoch'] as int) < 1 ||
        (e['source_revision'] as int) < 1 ||
        (e['source_report_id'] as String).isEmpty ||
        !RegExp(
          r'^[0-9a-f]{64}$',
        ).hasMatch((e['raw'] as Map)['sha256'] as String) ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(e['supplement_sha256'] as String)) {
      return const _ResumeDecision('quarantine', 'decode_failure_shape');
    }
    if (body['purpose'] is! String ||
        !['upload', 'campaign'].contains(body['purpose']) ||
        body['request_id'] is! String ||
        (body['request_id'] as String).isEmpty ||
        body['run_id'] is! String ||
        (body['run_id'] as String).isEmpty ||
        body['sequence'] is! int ||
        (body['sequence'] as int) < 1 ||
        (body['purpose'] == 'campaign' &&
            (body['campaign_generation'] is! int ||
                (body['campaign_generation'] as int) < 1 ||
                body['manifest_version'] is! String ||
                (body['manifest_version'] as String).isEmpty))) {
      return const _ResumeDecision('quarantine', 'decode_failure_shape');
    }
    if (binding != null) {
      if (binding.values.any((v) => v == null) ||
          binding.keys.any((k) => body[k] == null)) {
        return const _ResumeDecision('wait', 'binding_unresolved');
      }
      if (binding.keys.any((k) => body[k] != binding[k])) {
        return const _ResumeDecision('supersede');
      }
    }
    if (ack != null) {
      try {
        validateV3Ack(ack, body, v3HashForRequest(body));
      } on FormatException catch (error) {
        return error.message == 'ack_unknown'
            ? const _ResumeDecision('wait', 'protocol')
            : const _ResumeDecision('quarantine', 'ack_batch_mismatch');
      }
      return const _ResumeDecision('finalize');
    }
    return const _ResumeDecision('resend');
  }

  Future<bool> _transition(
    String id,
    Map<String, Object?> body,
    Map<String, Object?>? expectedAck,
    Future<void> Function(V3State tx) action, {
    bool allowInactive = false,
  }) async {
    await fence();
    try {
      return await v3Atomic(state, (tx) async {
        if (!allowInactive && await v3IsInactive(tx, id)) return false;
        if (jsonEncode(await tx.read('batch:$id')) != jsonEncode(body) ||
            jsonEncode(await tx.read('ack:$id')) != jsonEncode(expectedAck)) {
          return false;
        }
        await action(tx);
        return true;
      });
    } on V3Failure {
      rethrow;
    } catch (_) {
      throw const V3StorageWait();
    }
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
  }) async {
    final e = _singleEvent(body);
    return _transition(id, body, freshAck ? expectedAck : ack, (tx) async {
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
      await challenge?.recordQuarantined(tx, id, ack);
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
      final observation = await tx.read('observation:$id');
      final existing = await tx.read('tracking:$id');
      final tracking = <String, Object?>{
        'event_id': id,
        'event': {
          'event_id': id,
          'source_report_id': e['source_report_id'],
          'source_revision': e['source_revision'],
          'raw': {'sha256': (e['raw'] as Map)['sha256']},
          'supplement_sha256': e['supplement_sha256'],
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
        'binding': {
          for (final k in ['connection_id', 'consent_grant_id', 'writer_epoch'])
            k: body[k],
        },
        if (observation != null)
          'observation': compactV3Observation(observation),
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
      await tx.write('ack:$id', ack);
      await challenge?.applyAtAckTx(
        tx,
        ack: ack,
        body: body,
        ackKey: 'ack:$id',
      );
      await writeV3Metadata(tx, 'tracking:$id', tracking);
      final receipt = await tx.read('receipt:$id');
      if (row['status'] != 'rejected' && !_terminalPublished(receipt)) {
        await tx.write('receipt_due:$id', {
          'ms':
              receipt?['_next_poll_ms'] as int? ?? now().millisecondsSinceEpoch,
        });
      } else {
        await tx.remove('receipt_due:$id');
      }
      await settle(tx, e, id, 'delivered', 'tracking:$id');
      await recordCampaignDelivery(tx, id);
      await tx.remove('batch:$id');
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
    await v3Atomic(state, (tx) async {
      final key = 'late_ack:$id:${v3Hash(ack)}';
      if (await tx.read(key) != null) return;
      await tx.write(key, ack);
      final join = challenge;
      if (join == null) return;
      if (verified) {
        await join.applyAtAckTx(tx, ack: ack, body: body, ackKey: key);
      } else {
        await join.applyUnverified(
          tx,
          ackKey: key,
          unknownProtocol: unknownProtocol,
        );
      }
    });
  }

  bool _terminalPublished(Map<String, Object?>? row) =>
      row?['_validated'] == true &&
      row?['attested'] == true &&
      row?['state'] == 'published';

  /// Repair legacy receipt/due splits and new tracking work in one scan.
  /// Only rows requiring a change enter a transaction and recheck live state.
  Future<void> _repairReceiptWork() async {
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
          inactive.contains(id) || rejected || _terminalPublished(receipt);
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
      await v3Atomic(state, (tx) async {
        final liveReceipt = await tx.read('receipt:$id');
        final liveTracking = await tx.read('tracking:$id');
        final rows = (liveTracking?['ack'] as Map?)?['results'];
        final liveRejected =
            rows is List &&
            rows.length == 1 &&
            rows.single is Map &&
            (rows.single as Map)['status'] == 'rejected';
        if (await v3IsInactive(tx, id) ||
            _terminalPublished(liveReceipt) ||
            liveRejected) {
          await tx.remove('receipt_due:$id');
        } else if (await tx.read('receipt_due:$id') == null) {
          await tx.write('receipt_due:$id', {
            'ms':
                liveReceipt?['_next_poll_ms'] as int? ??
                now().millisecondsSinceEpoch,
          });
        }
      });
    }
    if (await state.read('receipt_due_backfilled') == null) {
      await fence();
      await state.write('receipt_due_backfilled', {'v': 1});
    }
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
      final chunk = queries.sublist(i, (i + 20).clamp(0, queries.length));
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
                content['raw_sha256'] != (q.event['raw'] as Map)['sha256'] ||
                content['supplement_sha256'] != q.event['supplement_sha256'])) {
          throw const FormatException('receipt_content_mismatch');
        }
        await fence();
        if (await v3IsInactive(state, q.id)) {
          await state.write(
            'late_receipt:${q.id}:${v3Hash(row)}',
            row.cast<String, Object?>(),
          );
          continue;
        }
        final published = status == 'published' && row['attested'] == true;
        final notPublic = status == 'not_public' && row['attested'] == true;
        final nextMs = now()
            .add(
              Duration(hours: notPublic ? 24 : 0, minutes: notPublic ? 0 : 15),
            )
            .millisecondsSinceEpoch;
        final observation = (await state.read(
          'tracking:${q.id}',
        ))?['observation'];
        await v3Atomic(state, (tx) async {
          if (await v3IsInactive(tx, q.id)) return;
          await writeV3Metadata(tx, 'receipt:${q.id}', {
            ...compactV3Receipt(row),
            '_source_report_id': q.event['source_report_id'],
            '_validated': true, '_ack_bound': true,
            '_observation_created_ms': observation is Map
                ? observation['created_at_ms']
                : null,
            '_binding': v3Hash((await tx.read('tracking:${q.id}'))?['binding']),
            '_next_poll_ms': nextMs,
            // 인계 정보 (P2-A handoff): 소유 lane·generation namespace를
            // _ReceiptQuery가 들고 오므로 처리 worker와 무관하게 정확하다.
            // 복구 batch는 원본 batch에서, 신규 event는 생성 worker에서,
            // due 재조회는 저장된 값에서 가져온다.
            '_head_namespace': q.headNamespace,
          });
          if (published) {
            await tx.remove('receipt_due:${q.id}');
          } else {
            await tx.write('receipt_due:${q.id}', {'ms': nextMs});
          }
        });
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
    String datasetKey, {
    bool pollStoredReceipts = true,
    Set<String> freshIds = const {},
    bool Function(String id)? eventAllowed,
  }) async {
    final nowMs = now().millisecondsSinceEpoch;
    final due = (await state.entries('receipt_due:')).entries.toList()
      ..sort(
        (a, b) =>
            (a.value['ms'] as int? ?? 0).compareTo(b.value['ms'] as int? ?? 0),
      );
    final fresh = <_ReceiptQuery>[], repolled = <_ReceiptQuery>[];
    for (final entry in due) {
      if (fresh.length + repolled.length >= 20) break;
      final id = entry.key.substring('receipt_due:'.length);
      // I10e: do not allocate a receipt request for an unresolved target either.
      // Keep its due/tracking evidence for a later unambiguous run.
      if (eventAllowed != null && !eventAllowed(id)) continue;
      if ((entry.value['ms'] as int? ?? 0) > nowMs && !freshIds.contains(id)) {
        continue;
      }
      await fence();
      if (await v3IsInactive(state, id)) {
        await state.remove(entry.key);
        continue;
      }
      final row = await state.read('receipt:$id');
      final isFresh =
          freshIds.contains(id) &&
          !(row?['_validated'] == true &&
              row?['attested'] == true &&
              ['published', 'not_public'].contains(row?['state']));
      if ((entry.value['ms'] as int? ?? 0) > nowMs && !isFresh) continue;
      if (_terminalPublished(row)) {
        await state.remove(entry.key);
        continue;
      }
      if (!pollStoredReceipts && row != null) continue;
      final tracking = await state.read('tracking:$id');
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
      );
      (row == null || isFresh ? fresh : repolled).add(q);
    }
    await _pollReceipts(result, datasetKey, fresh, repolled: false);
    await _pollReceipts(result, datasetKey, repolled, repolled: true);
  }
}

class _ReceiptQuery {
  const _ReceiptQuery({
    required this.id,
    required this.event,
    required this.receiptId,
    required this.headNamespace,
  });
  final String id;
  final Map<String, Object?> event;
  final String receiptId;

  /// 이 receipt가 속한 lane·generation head namespace (P2-A handoff).
  /// fresh 조회는 소유 batch·worker에서, due 조회는 저장된 인계 정보에서
  /// 가져온다.
  final String headNamespace;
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

/// Domain waits must roll back selection but remain per-item waits, not a
/// storage failure that aborts unrelated healthy work (I4/I9).
class _SelectionDeferred extends V3Failure {
  _SelectionDeferred(this.original)
    : super('selection_deferred', retryable: false);
  final StateError original;
}

class _LegacySelectionRequired extends V3Failure {
  const _LegacySelectionRequired()
    : super('legacy_selection_required', retryable: true);
}
