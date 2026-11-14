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

import '../../services/community_auth_config.dart';
import '../../services/fine_estimate.dart' as fine_estimate;
import '../../services/law_values.dart';
import '../../services/local_db_service.dart';
import '../../services/sync_operation_admission.dart';
import '../community_store.dart';
import '../sharing/sharing_status.dart';
import '../upload_hooks.dart';
import 'community_capture.dart';
import 'original_observation_scope.dart';

/// 공유 판정 주입이 없을 때 모든 공유 보충 진입이 내는 fail-closed 오류(D213 선례).
///
/// "연동 안 함"(미선택·동의 없음·철회 — 조용한 0/null/false)과 다르다.
/// 배선이 빠졌다는 뜻이며, 호출자는 이 경로를 실행하지 않은 것으로 다룬다.
/// 개인 저장은 이 오류와 무관하게 확정된다(사진 촬영시각 등 개인 쓰기는 throw 전에 끝낸다).
class SharingUninstalled implements Exception {
  const SharingUninstalled();
  @override
  String toString() => 'SharingUninstalled(SharingStatusService 미주입)';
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
  SharingStatusService? sharing,
}) async {
  final s = store ?? await CommunityStore.open();
  // 미주입은 SharingUninstalled(연동 안 함과 구분). 미선택·근거 없음·현재 grant
  // 불일치는 조용한 null(연동 안 함)이다.
  final gate = sharing;
  if (gate == null) throw const SharingUninstalled();
  bool mayQuery;
  try {
    mayQuery = await gate.mayQueryServer();
  } catch (_) {
    return null;
  }
  if (!mayQuery) return null;
  LocalCaptureOrigin origin;
  try {
    origin = await gate.readLocalCaptureOrigin();
  } catch (_) {
    return null;
  }
  if (!origin.isKnownGrant) return null;
  final ctx = await s.activeContext();
  // 값 대조는 전송 담당과 같은 helper로 한다. 현재 context 관측이 원본 grant
  // 범위와 값으로 같을 때만 재해석한다.
  final scopeSame = ctx != null &&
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
  final rows = await LocalDbService.communityResendRows([id]);
  if (rows.isEmpty) return null;
  final cap = await capture(
    adapterInputFromResendRow(rows.first),
    scope: await UploadScope.read(projectNamespace: projectNamespaceOverride ?? _projectNamespace(), store: s),
    sourceReportId: id,
    trigger: 'fine_estimate_resend',
    store: s,
    beforeWrite: (tx) => SyncOperationAdmission.checkOwnership(executor: tx),
  );
  // 개인 DB 는 이미 커밋돼 있다(사진 시각 저장 뒤) — PC 와 같이 saved 로 표시한다.
  await markPersonalSave(cap.eventId, true, store: s);
  if (cap.eventId != null) {
    CommunityUploadHooks.wakeUploadNow('fine_estimate_resend');
  }
  return cap;
}

/// 이미 이 (rule_version, parser_version) 로 끝났으면 바로 반환(0). 아니면 ID 오름차순으로
/// 기존에 한 번이라도 적격 캡처된 신고(`report_latest`)를 훑어 capture() 를 다시 돌린다.
/// 반환값 = 새 이벤트를 만든(=payload 가 바뀐) 신고 수.
Future<int> resendFineEstimateIfNeeded({CommunityStore? store, String? projectNamespaceOverride, SharingStatusService? sharing}) async {
  final s = store ?? await CommunityStore.open();
  // 미주입은 SharingUninstalled(연동 안 함과 구분). 미선택·근거 없음·로컬 DB
  // 불일치는 조용한 0(연동 안 함)이다.
  final gate = sharing;
  if (gate == null) throw const SharingUninstalled();
  bool mayQuery;
  try {
    mayQuery = await gate.mayQueryServer();
  } catch (_) {
    return 0;
  }
  if (!mayQuery) return 0;
  LocalCaptureOrigin read;
  try {
    read = await gate.readLocalCaptureOrigin();
  } catch (_) {
    return 0;
  }
  if (!read.isKnownGrant) return 0;
  if (read.localDatasetId != null &&
      read.localDatasetId != await s.localDatasetId()) {
    return 0;
  }
  // 값 대조는 전송 담당과 같은 helper로 한다. 비어 있으면 같은 것으로 추정하지
  // 않고 닫는다(helper가 빈 값을 false로 본다).
  // 현재 context의 grant가 원본과 다르면(교체 중) 실행하지 않는다.
  // context 자체가 없으면 기존대로 journal-only로 둔다(업로드 불가 표시).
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
  final target = _targetVersion();
  if (await s.meta(_metaDoneKey) == target) return 0;

  // Keep the personal DB file alive while the shared sync lease covers the snapshot.
  return LocalDbService.runBackgroundWork(
    () => SyncOperationAdmission.run(
      () async {
        var resent = 0;
        final ns = projectNamespaceOverride ?? _projectNamespace();
        final datasetId = await s.localDatasetId();
        final cursorVersion = await s.meta(_metaCursorVersionKey);
        var afterId = cursorVersion == target
            ? (await s.meta(_metaCursorKey) ?? '')
            : ''; // 버전이 바뀌었으면 이전 커서는 의미가 없다 — 처음부터.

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
              try {
                final cap = await capture(
                  adapterInputFromResendRow(row),
                  scope: await UploadScope.read(projectNamespace: ns, store: s),
                  sourceReportId: id,
                  trigger: 'fine_estimate_resend',
                  store: s,
                  beforeWrite: (tx) =>
                      SyncOperationAdmission.checkOwnership(executor: tx),
                );
                // PC resend_fine_estimate_updates 와 같이 개인 DB 가 이미 있는 재해석 관측은 saved 로 둔다.
                await markPersonalSave(cap.eventId, true, store: s);
                if (cap.eventId != null) resent++;
              } catch (_) {
                // 이 신고에서 멈춘다 — 다음 실행이 같은 커서(이 ID 이전)부터 다시 본다.
                await s.setMeta(_metaCursorKey, afterId);
                await s.setMeta(_metaCursorVersionKey, target);
                return resent;
              }
            }
            afterId = id;
          }
          await s.setMeta(_metaCursorKey, afterId);
          await s.setMeta(_metaCursorVersionKey, target);
        }
        await s.transaction((tx) async {
          await SyncOperationAdmission.checkOwnership(executor: tx);
          await s.setMeta(_metaDoneKey, target, tx);
        });
        if (resent > 0) {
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
