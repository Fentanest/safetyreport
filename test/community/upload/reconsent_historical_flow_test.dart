// 재동의(2026-12-08.1) 뒤 기존 이력 3,268건이 있는 사용자의 실제 공유 시작
// 경로를 돈다. 예전 상관 EXISTS 쿼리는 v3_client_state를 행마다 다시 스캔해
// community.db를 10초 넘게 잡았고(sqflite 잠금 경고·교착), 진행 화면의 5초
// 조회가 겹치며 경합을 키웠다. 이 시험은 같은 경로가 정해진 상한 안에서
// 잠금 경고 없이 진행 조회와 업로드 세션 발급 단계까지 도달함을 검증한다.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/utils/utils.dart' show setLockWarningInfo;
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/persistence.dart' show v3StateScope;
import 'package:safetyreport/community/v3/upload_gate.dart';

import '../v3/normal_source_fixture.dart';

const _sessionId = '11111111-1111-4111-8111-111111111111';
const _keyId = '22222222-2222-4222-8222-222222222222';

/// 서버 업로드 세션 발급 게이트의 status 응답만 대신한다.
class _SessionApi implements V3Api {
  _SessionApi(this.consentEpoch);
  final int consentEpoch;
  int statusCalls = 0;

  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    expect(route, 'community-account/status');
    statusCalls++;
    return {
      'account': {'consent_epoch': consentEpoch},
      'upload_allowed': {
        'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
        'can_upload_batch': {'allowed': true, 'code': 'allowed'},
      },
    };
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late ShareFullSyncJobs jobs;
  late PersistentShareUploadService service;
  late List<String> failures;
  var collections = 0;

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    collections = 0;
    failures = [];
    jobs = ShareFullSyncJobs(
      db: f.store.db,
      write: f.store.transaction,
    );
    service = PersistentShareUploadService(
      jobs: jobs,
      sharing: SharingStatusService(
        serverCheck: () async => SharingServerDecision.allowed,
      ),
      currentScope: () async => f.scope,
      // 실제 수집기는 UPLOAD 파이프라인을 타므로, 이 시험은 그 자리에서
      // 진행 화면과 같은 로컬 진행 조회(무거운 DB 경로)를 한다.
      collect: (attempt, shouldContinue) async {
        collections++;
        await readShareJobProgress(
          db: f.store.db,
          scope: attempt.scope,
          job: (await jobs.read(attempt.scope))!,
        );
        if (!await shouldContinue()) {
          return const ShareCollectionOutcome(
            complete: false,
            waitReason: ShareUploadWaitReason.otherSyncRunning,
          );
        }
        return const ShareCollectionOutcome(
          complete: false,
          waitReason: ShareUploadWaitReason.historicalEvidenceUnconfirmed,
        );
      },
      progress: (scope, job) =>
          readShareJobProgress(db: f.store.db, scope: scope, job: job),
      scheduleExistingWake: (scope, at) async {},
      reportFailure: (error, stack) => failures.add('$error'),
    );
  });

  tearDown(() => f.close());

  /// 옛 grant 시절의 큐 3,268건과 v3_client_state 3,268건(batch·tracking).
  /// 배포된 v3 행은 grant/namespace 신원을 남기지 않았다(파일 머리 주석과 같은
  /// 계약). 그래서 이 행들은 다른 grant 증거로 분류되지 않고 미확인으로 남는다.
  Future<void> seedHistorical(int rows) async {
    final legacyScope =
        '${f.scope.ownerId}/${f.scope.datasetKey}/${f.scope.localDatasetId}';
    final stateScope = v3StateScope(
      owner: f.scope.ownerId,
      dataset: f.scope.datasetKey,
      local: f.scope.localDatasetId,
    );
    final seed = f.store.db.batch();
    for (var i = 0; i < rows; i++) {
      final source = 'old-${i.toString().padLeft(5, '0')}';
      seed.insert('v3_source_queue', {
        'scope': legacyScope,
        'item_id': 'old-item-$i',
        'source_id': source,
        'identity': 'old-identity-$i',
        'source_state': 'ready',
        'delivery': 'delivered',
      });
      seed.insert('v3_client_state', {
        'scope': stateScope,
        'key': '${i.isEven ? 'batch' : 'tracking'}:old-$i',
        'value': jsonEncode(
          i.isEven
              ? {
                  'account_id': f.scope.ownerId,
                  'dataset_key': f.scope.datasetKey,
                  'purpose': 'upload',
                  'events': [
                    {'source_report_id': source},
                  ],
                }
              : {
                  'account_id': f.scope.ownerId,
                  'dataset_key': f.scope.datasetKey,
                  'purpose': 'upload',
                  'event': {'source_report_id': source},
                },
        ),
      });
    }
    await seed.commit(noResult: true);
  }

  test(
    're-consent start reaches session issuance without lock warnings on 3,268 rows',
    () async {
      const rows = 3268;
      // 상한 근거: 수리 전 이 경로는 진행 조회 한 번이 ~57,000ms였고 3번
      // (시작·수집·진행 조회) 겹치면 3분 가까이 걸렸다. 수리 후 한 번은
      // ~35~100ms다. 느린 CI 러너 여유를 크게 잡아 3,000ms로 둔다.
      const budget = Duration(milliseconds: 3000);
      await seedHistorical(rows);
      setLockWarningInfo(duration: const Duration(seconds: 2));
      addTearDown(() => setLockWarningInfo(duration: const Duration(seconds: 10)));
      final warnings = <String>[];
      final api = _SessionApi(1);
      final binding = <String, Object?>{
        ...f.context,
        'account_id': f.scope.ownerId,
        'consent_epoch': 1,
      };

      late ShareUploadProgress? started;
      late ShareUploadProgress? polled;
      late IssuedUploadSessionRef issued;
      final elapsed = await runZoned(
        () async {
          final watch = Stopwatch()..start();
          started = await ConsentCatchup(
            sharing: service.sharing,
            uploads: service,
          ).startOrResume(
            f.scope,
            reason: ShareUploadStartReason.consentGranted,
          );
          await service.idle();
          polled = await service.readProgress(f.scope);
          issued = await _issueSession(api, binding, f.scope.ownerId);
          watch.stop();
          return watch.elapsed;
        },
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => warnings.add(line),
        ),
      );

      expect(collections, 1);
      expect(failures, isEmpty);
      expect(started, isNotNull);
      // 옛 이력은 이 grant의 작업에서 미확인으로 남는다(가짜 0 완료 금지).
      expect(polled, isNotNull);
      expect(polled!.unconfirmedReports, rows);
      expect(polled!.phase, ShareUploadPhase.blocked);
      expect(
        polled!.waitReason,
        ShareUploadWaitReason.historicalEvidenceUnconfirmed,
      );
      expect(issued.grant, f.scope.consentGrantId);
      expect(issued.account, f.scope.ownerId);
      expect(api.statusCalls, 2);
      expect(
        warnings.where((line) => line.contains('Warning database has been locked')),
        isEmpty,
      );
      expect(elapsed, lessThan(budget), reason: 'elapsed: $elapsed');
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

typedef IssuedUploadSessionRef = ({String grant, String account});

/// V3Upload가 세션을 얻을 때 쓰는 실제 함수 경로를 그대로 탄다.
Future<IssuedUploadSessionRef> _issueSession(
  _SessionApi api,
  Map<String, Object?> binding,
  String owner,
) async {
  final session = await prepareV3UploadSession(
    api: api,
    context: binding,
    owner: owner,
    current: () async => true,
    prove: () async => {
      'protocol': 3,
      'purpose': 'upload',
      'session_id': _sessionId,
      'key_id': _keyId,
      'account_id': owner,
      'policy_version': null,
      'issued_at': '2026-12-08T00:00:00Z',
      'renew_after': '2026-12-08T00:50:00Z',
      'expires_at': '2026-12-08T01:00:00Z',
      'upload_scope': binding,
    },
  );
  return (
    grant: session.scope.fields['consent_grant_id'] as String,
    account: session.scope.fields['account_id'] as String,
  );
}
