// 기존 신고 다시 보내기(크롤링 없음) — fine-estimate-contract.md "기존 신고 다시 보내기".
//
// 이미 공유한 신고의 journal 최신 payload에서 fine_estimate만 다시 계산한다.
// 개인 DB는 추정 입력만 제공하고, 답변·확정 금액 등 나머지 필드는 journal 그대로 보존한다.
// 변경이 없으면 이벤트를 만들지 않는다. 동의·계정 문맥의 전송 제약은 capture()를 따른다.
//
// 앱 업데이트 뒤 Standalone 게이트 통과 때 1회(ReportProvider.onGatePassed). 완료 표시는
// (rule_version, parser_version) 기준 — 둘 중 하나라도 바뀌면 다시 돈다. 중간에 멈추면(DB 닫힘,
// capture 실패 등) 커서를 남겨 다음 실행이 이어간다. Client 모드는 PC 서버가 올리므로 호출하지
// 않는다(ReportProvider 쪽에서 Standalone 일 때만 부른다).

import 'dart:convert';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../../services/app_storage_scope.dart';
import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/fine_estimate.dart' as fine_estimate;
import '../../services/law_values.dart';
import '../../services/local_db_service.dart';
import '../../services/sync_operation_admission.dart';
import '../community_store.dart';
import '../sharing/sharing_status.dart';
import '../upload/share_upload_service.dart';
import '../v3/capability.dart';
import '../v3/normal_observation.dart';
import '../v3/normal_personal_commit.dart';
import '../v3/persistence.dart';
import '../v3/wire.dart';
import '../ownership/upload_gate.dart';
import '../upload_hooks.dart';
import 'community_capture.dart';
import 'original_observation_scope.dart';

/// 폰에 기록된 동의 근거를 읽지 못했다(D225: 확인 못 함은 연동 안 함이 아니다).
/// 조용한 null/0으로 바꾸지 않고 호출자에게 낸다 — 사진 보충은 재시도 의도를,
/// 일괄 재전송은 완료 표시를 남기지 않아 다음 실행이 다시 본다.
class SharingOriginUnavailable implements Exception {
  const SharingOriginUnavailable();
  @override
  String toString() =>
      'SharingOriginUnavailable(local_capture_origin_unavailable)';
}

/// 재해석할 최신 관측의 개인 저장이 아직 확인되지 않았다(pending/failed). 공유 재전송은
/// 개인 저장이 확인된 관측만 보낸다(D212·D214·D234) — 보류하고, 개인 저장이 확인된 뒤
/// 다시 시도한다. 사진 보충은 이 오류를 받으면 재시도 의도를 남긴다.
class ResendHeldUntilPersonalSave implements Exception {
  const ResendHeldUntilPersonalSave(this.sourceReportId);
  final String sourceReportId;
  @override
  String toString() => 'ResendHeldUntilPersonalSave($sourceReportId)';
}

/// 그 신고의 최신 관측(같은 로컬 dataset)의 개인 저장 상태. 없으면 null.
Future<String?> _latestPersonalSaveState(
  DatabaseExecutor db,
  String localDatasetId,
  String id,
) async {
  final rows = await db.rawQuery(
    'SELECT personal_save_state FROM source_journal WHERE local_dataset_id=? AND source_report_id=? ORDER BY source_revision DESC LIMIT 1',
    [localDatasetId, id],
  );
  return rows.isEmpty ? null : rows.first['personal_save_state'] as String?;
}

/// 재전송 capture 한 번. 발급 트랜잭션 안에서 원 관측의 개인 저장이 확인됐을 때만
/// 새 이벤트를 saved로 둔다(무조건 saved로 표시하지 않는다 — 미확인 pending 우회 금지).
Future<CaptureResult> _resendCapture(
  CommunityStore s,
  String id,
  Map<String, Object?> row,
  UploadScope scope,
) async {
  var sourceSaved = false;
  final localDatasetId = await s.localDatasetId();
  final cap = await capture(
    adapterInputFromResendRow(row),
    scope: scope,
    sourceReportId: id,
    trigger: fineEstimateResendTrigger,
    store: s,
    beforeWrite: (tx) async {
      await SyncOperationAdmission.checkOwnership(executor: tx);
      sourceSaved =
          await _latestPersonalSaveState(tx, localDatasetId, id) == 'saved';
    },
  );
  if (cap.eventId != null && sourceSaved) {
    await markPersonalSave(cap.eventId, true, store: s);
  }
  return cap;
}

const String _metaDoneKey = 'fine_estimate_resend_done';
const String _metaCursorKey = 'fine_estimate_resend_cursor';
const String _metaCursorVersionKey = 'fine_estimate_resend_cursor_version';
const int _batchSize = 200;

String _targetVersion() => '${fine_estimate.ruleVersion}|$mobileParserVersion';

/// 개인 DB 현재 행에서 일반 캡처와 같은 추정 판정 입력(범칙금_과태료 원문·위반법규 포함)만 전달한다
/// (PC `_resend_adapter_input` + `BACKFILL_PERSONAL_FIELDS`). 나머지 payload 필드는 journal 그대로다.
Map<String, Object?> adapterInputFromResendRow(Map<String, Object?> row) => {
  'penalty_amount': row['범칙금_과태료'],
  // buildAdapterInput 과 같은 단계에서 대표 법규(첫 줄)만 고른다(PC build_adapter_input).
  'violation_law': primaryLaw(row['위반법규']),
  'entry_value': row['entry_value'],
  'ssnpc_cd': row['ssnpc_cd'],
  'ssnpc_type': row['ssnpc_type'],
  'car_number': row['차량번호'],
  'report_name': row['신고명'],
  'occurrence_time': row['발생시각'],
  'photo_first_capture': row['사진_첫촬영'],
  'photo_last_capture': row['사진_끝촬영'],
};

// 업로더가 현재 네임스페이스와 같은 journal 행만 올린다(community_uploader.dart) — 실시간
// capture() 와 같은 방식으로 구해야 재전송분이 outbox 에 쌓인 채 영영 안 올라가지 않는다.
String _projectNamespace() {
  try {
    return projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl);
  } catch (_) {
    return 'unconfigured';
  }
}

/// 사진 촬영 시각을 채운 뒤 그 신고 하나의 공유 추정만 다시 계산한다(PC `photo_capture_time.fill_one` 의
/// `fine_estimate_backfill` 캡처와 같은 자리·같은 판정). 재전송 완료 표시와 무관하다. journal 이 없거나
/// 사용자가 지웠거나 payload 가 바뀌지 않으면 이벤트가 없다. 실패는 호출자에게 던진다(호출자가 재시도 의도를 남김).
Future<CaptureResult?> refreshFineEstimateFor(
  String id, {
  CommunityStore? store,
  String? projectNamespaceOverride,
  required SharingStatusService sharing,
}) async {
  final s = store ?? await CommunityStore.open();
  // 미선택·동의 근거 없음(none)·현재 grant 불일치는 null(공유할 것 없음)이다.
  // 판정·근거를 읽지 못한 것은 null로 바꾸지 않고 예외로 낸다(D225).
  final gate = sharing;
  if (!await gate.mayQueryServer()) return null;
  final origin = await gate.readLocalCaptureOrigin();
  if (origin.kind == LocalCaptureOriginKind.unavailable) {
    throw const SharingOriginUnavailable();
  }
  if (!origin.isKnownGrant) return null;
  final ctx = await s.activeContext();
  // 값 대조는 전송 담당과 같은 helper로 한다. 현재 context 관측이 원본 grant
  // 범위와 값으로 같을 때만 재해석한다.
  final scopeSame =
      ctx != null &&
      sameGrantObservationScope(
        observation: {
          'local_dataset_id': await s.localDatasetId(),
          'dataset_key': ctx['dataset_key'],
          'contributor_fingerprint': ctx['contributor_fingerprint'],
          'consent_grant_id': ctx['consent_grant_id'],
        },
        localDatasetId: origin.localDatasetId ?? '',
        context: {
          'dataset_key': origin.datasetKey,
          'contributor_fingerprint':
              origin.contributorFingerprint ?? origin.ownerId,
          'consent_grant_id': origin.consentGrantId,
        },
      );
  if (!scopeSame) return null;
  // 재해석할 관측 자체가 같은 owner·같은 grant·같은 dataset이어야 한다(P1).
  // 값 대조는 전송 담당과 같은 helper로 한다. 없거나 다르면 발급 0.
  final latest = await s.db.rawQuery(
    'SELECT local_dataset_id, dataset_key, contributor_fingerprint, consent_grant_id FROM source_journal WHERE source_report_id=? ORDER BY source_revision DESC LIMIT 1',
    [id],
  );
  if (latest.isEmpty) return null;
  final observedSame = sameGrantObservationScope(
    observation: latest.first,
    localDatasetId: await s.localDatasetId(),
    context: {
      'dataset_key': origin.datasetKey,
      'contributor_fingerprint':
          origin.contributorFingerprint ?? origin.ownerId,
      'consent_grant_id': origin.consentGrantId,
    },
  );
  if (!observedSame) return null;
  // 개인 저장이 확인되지 않은 관측은 지금 보내지 않는다(D234) — 호출자가 다시 시도한다.
  if (await _latestPersonalSaveState(s.db, await s.localDatasetId(), id) !=
      'saved') {
    throw ResendHeldUntilPersonalSave(id);
  }
  final rows = await LocalDbService.communityResendRows([id]);
  if (rows.isEmpty) return null;
  final cap = await _resendCapture(
    s,
    id,
    rows.first,
    await UploadScope.read(
      projectNamespace: projectNamespaceOverride ?? _projectNamespace(),
      store: s,
    ),
  );
  if (cap.eventId != null) {
    CommunityUploadHooks.wakeUploadNow('fine_estimate_resend');
  }
  return cap;
}

Future<bool> _resendUsesV3(
  CommunityStore store,
  String dataset,
  String? sessionOwner,
) async {
  if (isStagingBuild ||
      (sessionOwner != null &&
          await store.meta('v3_activation:$sessionOwner/$dataset') != null)) {
    return true;
  }
  final status = await store.meta('ingest_status');
  return resolveV3Activation(
        isStagingBuild: false,
        liveStatus: status == null
            ? null
            : (jsonDecode(status) as Map).cast<String, Object?>(),
        bundledAdvertiseV3: kBundledAdvertiseV3,
      ) ==
      V3Activation.v3;
}

Future<bool> _hasCurrentV3ResendReceipt(
  CommunityStore store,
  ShareUploadScope scope,
  Map<String, Object?> binding,
  String id,
  OwnershipLocalRules? rules,
) async {
  final personal = await LocalDbService.db;
  return store.transaction((tx) async {
    final observation = await readNormalObservation(tx, scope, id);
    if (observation == null ||
        observation.trigger != fineEstimateResendTrigger ||
        observation.clientObservationSha == null ||
        !sameNormalBinding(observation.binding, binding) ||
        (await tx.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
        )).isEmpty) {
      return false;
    }
    final reference = await normalCompletionReference(
      db: tx,
      state: SqlV3State.readOnly(
        tx,
        v3StateScope(
          owner: scope.ownerId,
          dataset: scope.datasetKey,
          local: scope.localDatasetId,
        ),
      ),
      scope: scope,
      observation: observation,
      excluded: rules?.holds(id) ?? false,
      reuploadRequired: rules?.owed.containsKey(v3SourceKey(id)) ?? false,
      requiredBinding: binding,
      minimumJournalRevision: observation.revision,
    );
    return reference != null &&
        await matchesPersonalObservation(
          personal,
          observation,
          journal: tx,
          scope: scope,
        );
  });
}

/// 이미 이 (rule_version, parser_version) 로 끝났으면 바로 반환(0). 아니면 ID 오름차순으로
/// 기존에 한 번이라도 적격 캡처된 신고(`report_latest`)를 훑어 capture() 를 다시 돌린다.
/// 반환값 = 새 이벤트를 만든(=payload 가 바뀐) 신고 수.
Future<int> resendFineEstimateIfNeeded({
  CommunityStore? store,
  String? projectNamespaceOverride,
  required SharingStatusService sharing,
}) async {
  final s = store ?? await CommunityStore.open();
  // 미선택·동의 근거 없음(none)·로컬 DB 불일치는 0(보낼 것 없음)이다.
  // 판정·근거를 읽지 못한 것은 0으로 바꾸지 않고 예외로 낸다(D225) — 완료
  // 표시를 남기지 않으므로 다음 실행이 다시 본다.
  final gate = sharing;
  if (!await gate.mayQueryServer()) return 0;
  final read = await gate.readLocalCaptureOrigin();
  if (read.kind == LocalCaptureOriginKind.unavailable) {
    throw const SharingOriginUnavailable();
  }
  if (!read.isKnownGrant) return 0;
  if (read.localDatasetId != null &&
      read.localDatasetId != await s.localDatasetId()) {
    return 0;
  }
  // 값 대조는 전송 담당과 같은 helper로 한다. 비어 있으면 같은 것으로 추정하지
  // 않고 닫는다(helper가 빈 값을 false로 본다).
  // 현재 context의 grant가 원본과 다르면(교체 중) 실행하지 않는다.
  // 서버 context가 없어도 원 grant를 로컬로 확인할 수 있으면(knownGrant) 원 grant의
  // 로컬 관측으로 만든다(보내지 않음 — 연결이 다시 생기면 기존 경로가 올린다, D234).
  final ctx = await s.activeContext();
  if (ctx != null && ctx['consent_grant_id'] != read.consentGrantId) {
    return 0;
  }
  final grant = read.consentGrantId;
  final owner = read.contributorFingerprint ?? read.ownerId;
  final dataset = read.datasetKey;
  if (grant == null ||
      grant.isEmpty ||
      owner == null ||
      owner.isEmpty ||
      dataset == null ||
      dataset.isEmpty) {
    return 0;
  }
  final expectedContext = {
    'dataset_key': dataset,
    'contributor_fingerprint': owner,
    'consent_grant_id': grant,
  };
  final ns = projectNamespaceOverride ?? _projectNamespace();
  final datasetId = await s.localDatasetId();
  final sessionOwner = await CommunityAuthService.instance.sessionUserId();
  final v3 = await _resendUsesV3(s, dataset, sessionOwner);
  if (v3 &&
      (ctx == null ||
          sessionOwner == null ||
          normalContributor(sessionOwner) != owner ||
          !sameGrantObservationScope(
            observation: {...ctx, 'local_dataset_id': datasetId},
            localDatasetId: datasetId,
            context: expectedContext,
          ))) {
    return 0;
  }
  final v3Scope = v3
      ? ShareUploadScope(
          projectNamespace: ns,
          ownerId: sessionOwner!,
          datasetKey: dataset,
          localDatasetId: datasetId,
          consentGrantId: grant,
        )
      : null;
  final target =
      _targetVersion() +
      (v3Scope == null
          ? ''
          : '|v3:${v3Hash([normalObligationScope(v3Scope), ctx!['connection_id'], ctx['writer_epoch']])}');
  if (await s.meta(_metaDoneKey) == target) return 0;
  final rules = v3Scope == null
      ? null
      : await (await OwnershipUploadGate.forStore(s))?.localRules();

  // Keep the personal DB file alive while the shared sync lease covers the snapshot.
  return LocalDbService.runBackgroundWork(
    () => SyncOperationAdmission.run(
      () async {
        var resent = 0;
        var uploadWaiting = false;
        final cursorVersion = await s.meta(_metaCursorVersionKey);
        var afterId = cursorVersion == target
            ? (await s.meta(_metaCursorKey) ?? '')
            : ''; // 버전이 바뀌었으면 이전 커서는 의미가 없다 — 처음부터.
        // 개인 저장 미확인으로 보류한 첫 신고 직전 커서. 있으면 완료로 표시하지 않고
        // 다음 실행이 거기서부터 다시 본다(D234).
        String? heldFrom;

        while (true) {
          if (LocalDbService.closeRequested) return resent;
          await SyncOperationAdmission.checkOwnership();
          // 같은 owner·같은 grant의 관측이 있는 신고만 본다(Astra §4).
          // 값 대조는 전송 담당과 같은 helper로 증거 행마다 직접 한다.
          // 최신 행(join)은 삭제 검사용, EXISTS는 같은 grant 행 존재용,
          // helper는 그 증거 행의 값 대조용이다(빈 값은 false로 닫는다).
          final idRows = await s.db.rawQuery(
            'SELECT l.source_report_id, l.local_dataset_id FROM report_latest l '
            'JOIN source_journal j ON j.event_id=l.event_id '
            "WHERE l.local_dataset_id=? AND l.source_report_id>? AND "
            "(j.blocked_reason IS NULL OR j.blocked_reason!='deleted_by_user') "
            'AND EXISTS (SELECT 1 FROM source_journal e WHERE e.source_report_id=l.source_report_id AND e.local_dataset_id=l.local_dataset_id AND e.consent_grant_id=? AND e.contributor_fingerprint=? AND e.dataset_key=?) '
            'ORDER BY l.source_report_id LIMIT ?',
            [datasetId, afterId, grant, owner, dataset, _batchSize],
          );
          if (idRows.isEmpty) break;
          final batchIds = <String>[];
          for (final r in idRows) {
            final id = r['source_report_id'] as String;
            final evidence = await s.db.rawQuery(
              'SELECT local_dataset_id, dataset_key, contributor_fingerprint, consent_grant_id FROM source_journal WHERE source_report_id=? AND local_dataset_id=? AND consent_grant_id=? AND contributor_fingerprint=? AND dataset_key=? ORDER BY source_revision DESC LIMIT 1',
              [id, datasetId, grant, owner, dataset],
            );
            if (evidence.isNotEmpty &&
                sameGrantObservationScope(
                  observation: evidence.first,
                  localDatasetId: datasetId,
                  context: expectedContext,
                )) {
              batchIds.add(id);
            }
          }
          if (batchIds.isEmpty) {
            // 전부 걸러짐: 읽은 만큼 커서를 진행하고 다음 묶음으로(멈추지 않는다).
            afterId = idRows.last['source_report_id'] as String;
            await s.setMeta(_metaCursorKey, afterId);
            await s.setMeta(_metaCursorVersionKey, target);
            continue;
          }
          final rows = await LocalDbService.communityResendRows(batchIds);
          final byId = {for (final r in rows) r['ID'] as String: r};

          for (final id in batchIds) {
            final row = byId[id];
            if (row != null) {
              if (await _latestPersonalSaveState(s.db, datasetId, id) !=
                  'saved') {
                // 개인 저장 미확인: 지금 보내지 않고 보류한다(D234).
                heldFrom ??= afterId;
                afterId = id;
                continue;
              }
              try {
                final live = await s.activeContext();
                if (v3Scope != null &&
                    (live == null || !sameNormalBinding(live, ctx!))) {
                  throw const UploadScopeChanged();
                }
                final cap = await _resendCapture(
                  s,
                  id,
                  row,
                  live == null
                      ? await UploadScope.localDraft(
                          projectNamespace: ns,
                          store: s,
                          sharing: gate,
                          origin: read,
                        )
                      : await UploadScope.read(projectNamespace: ns, store: s),
                );
                if (cap.eventId != null) resent++;
                if (v3Scope != null) {
                  // An unchanged capture can be the already-persisted retry
                  // from an interrupted scan or an older enqueue-only build.
                  final latest = await s.db.rawQuery(
                    'SELECT capture_trigger FROM source_journal j '
                    'WHERE $normalJournalScope AND j.source_report_id=? '
                    'ORDER BY j.source_revision DESC LIMIT 1',
                    [...normalJournalArgs(v3Scope), id],
                  );
                  if ((cap.eventId != null ||
                          latest.firstOrNull?['capture_trigger'] ==
                              fineEstimateResendTrigger) &&
                      !await _hasCurrentV3ResendReceipt(
                        s,
                        v3Scope,
                        ctx!,
                        id,
                        rules,
                      )) {
                    heldFrom ??= afterId;
                    uploadWaiting = true;
                  }
                }
              } catch (_) {
                // 이 신고에서 멈춘다 — 다음 실행이 같은 커서(이 ID 이전)부터 다시 본다.
                // 오류는 삼키지 않고 호출자에게 낸다.
                await s.setMeta(_metaCursorKey, heldFrom ?? afterId);
                await s.setMeta(_metaCursorVersionKey, target);
                rethrow;
              }
            }
            afterId = id;
          }
          await s.setMeta(_metaCursorKey, afterId);
          await s.setMeta(_metaCursorVersionKey, target);
        }
        final held = heldFrom;
        if (held != null) {
          // 보류가 남았다: 완료로 표시하지 않고 첫 보류 자리부터 다시 보게 한다.
          await s.setMeta(_metaCursorKey, held);
          await s.setMeta(_metaCursorVersionKey, target);
        } else {
          await s.transaction((tx) async {
            await SyncOperationAdmission.checkOwnership(executor: tx);
            if (v3Scope != null) {
              final current = await s.activeContext(tx);
              if (current == null ||
                  !sameNormalBinding(current, ctx!) ||
                  !sameGrantObservationScope(
                    observation: {
                      ...current,
                      'local_dataset_id': await s.meta('local_dataset_id', tx),
                    },
                    localDatasetId: datasetId,
                    context: expectedContext,
                  )) {
                throw const UploadScopeChanged();
              }
            }
            await s.setMeta(_metaDoneKey, target, tx);
          });
        }
        if (resent > 0 || uploadWaiting) {
          CommunityUploadHooks.wakeUploadNow('fine_estimate_resend');
        }
        return resent;
      },
      0,
      openStore: () async => s,
      stopRequested: () => LocalDbService.closeRequested,
    ),
  );
}
