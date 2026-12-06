import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart'
    show CaptureStoreUnavailable;
import 'package:safetyreport/screens/sharing_setup_screen.dart'
    show sharingProgressCountLines;
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/upload/share_upload_defaults.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/services/official_ios_transport.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../v3/normal_source_fixture.dart';

/// 멈추게 만들고 → 기록된 wait_reason → (화면 문구는 sharing_setup_screen_test).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late ShareFullSyncJobs jobs;
  late PersistentShareUploadService service;
  late ShareFullCollector collect;
  late SharingServerDecision decision;
  String? blockedState;
  ShareUploadScope? scopeNow;
  var collections = 0;

  setUp(() async {
    f = NormalSourceFixture();
    await f.open();
    collections = 0;
    decision = SharingServerDecision.allowed;
    blockedState = null;
    scopeNow = f.scope;
    jobs = ShareFullSyncJobs(db: f.store.db, write: <T>(a) => f.store.transaction(a));
    collect = (_, _) async => const ShareCollectionOutcome(
      complete: false,
      waitReason: ShareUploadWaitReason.otherSyncRunning,
    );
    service = PersistentShareUploadService(
      jobs: jobs,
      sharing: SharingStatusService(
        gateCheck: () async =>
            (decision: decision, blockedState: blockedState),
      ),
      currentScope: () async => scopeNow,
      collect: (a, c) {
        collections++;
        return collect(a, c);
      },
      progress: (scope, job) =>
          readShareJobProgress(db: f.store.db, scope: scope, job: job),
      scheduleExistingWake: (scope, at) async {},
      reportFailure: (e, s) {},
    );
    // 허용된 상태에서 작업 행을 만든다(수집은 아직 돌리지 않는다).
    await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
  });
  tearDown(() => f.close());

  Future<ShareUploadProgress> stopWith({
    SharingServerDecision? server,
    String? state,
    ShareUploadScope? scope,
    bool unselected = false,
  }) async {
    if (unselected) SharedPreferences.setMockInitialValues({});
    decision = server ?? decision;
    blockedState = state;
    scopeNow = scope ?? scopeNow;
    service.wake(f.scope);
    await service.idle();
    return (await service.readProgress(f.scope))!;
  }

  final other = ShareUploadScope(
    projectNamespace: 'ns',
    ownerId: 'o',
    datasetKey: 'd',
    localDatasetId: 'l',
    consentGrantId: 'other-grant',
  );

  final gateCases = <(String, ShareUploadWaitReason)>[
    ('consent_required', ShareUploadWaitReason.consentRequired),
    ('revoke_pending', ShareUploadWaitReason.consentRequired),
    ('kakao_required', ShareUploadWaitReason.authenticationRequired),
    ('kakao_reauth_required', ShareUploadWaitReason.authenticationRequired),
    ('writer_conflict', ShareUploadWaitReason.connectionRequired),
    ('connection_superseded', ShareUploadWaitReason.connectionRequired),
    ('ownership_blocked', ShareUploadWaitReason.scopeChanged),
    ('official_account_mismatch', ShareUploadWaitReason.scopeChanged),
    ('update_required', ShareUploadWaitReason.updateRequired),
    ('session_unreadable', ShareUploadWaitReason.causeUnknown),
    ('config_invalid', ShareUploadWaitReason.causeUnknown),
  ];
  for (final (state, reason) in gateCases) {
    test('server denial $state is recorded as ${reason.name}', () async {
      final p = await stopWith(
        server: SharingServerDecision.denied,
        state: state,
      );
      expect(p.waitReason, reason);
      expect(p.phase, ShareUploadPhase.waiting);
      expect(collections, 0);
    });
  }

  test('unverified server state is recorded without guessing a cause', () async {
    final p = await stopWith(
      server: SharingServerDecision.unknown,
      state: 'verification_required',
    );
    expect(p.waitReason, ShareUploadWaitReason.causeUnknown);
  });

  test('sharing not selected is recorded', () async {
    final p = await stopWith(unselected: true);
    expect(p.waitReason, ShareUploadWaitReason.sharingNotSelected);
    expect(collections, 0);
  });

  test('no local consent scope is consentRequired; another scope is scopeChanged', () async {
    scopeNow = null;
    service.wake(f.scope);
    await service.idle();
    expect(
      (await service.readProgress(f.scope))!.waitReason,
      ShareUploadWaitReason.consentRequired,
    );
    final p = await stopWith(scope: other);
    expect(p.waitReason, ShareUploadWaitReason.scopeChanged);
  });

  test('start request while blocked records the reason before throwing', () async {
    decision = SharingServerDecision.denied;
    blockedState = 'kakao_required';
    await expectLater(
      service.startOrResume(f.scope, reason: ShareUploadStartReason.resume),
      throwsA(anything),
    );
    expect(
      (await service.readProgress(f.scope))!.waitReason,
      ShareUploadWaitReason.authenticationRequired,
    );
  });

  test('allowed again clears the gate reason', () async {
    await stopWith(server: SharingServerDecision.denied, state: 'writer_conflict');
    decision = SharingServerDecision.allowed;
    blockedState = null;
    final snapshot = await service.startOrResume(
      f.scope,
      reason: ShareUploadStartReason.recoverPending,
    );
    expect(snapshot!.waitReason, isNull);
    await service.idle();
  });

  test('a collector reason is not erased by an allowed check', () async {
    await stopWith(); // collector → otherSyncRunning
    await service.startOrResume(f.scope, reason: ShareUploadStartReason.recoverPending);
    expect(
      (await service.readProgress(f.scope))!.waitReason,
      ShareUploadWaitReason.otherSyncRunning,
    );
    await service.idle();
  });

  test('a user pause is never overwritten by a gate reason', () async {
    await service.pause(f.scope);
    final p = await stopWith(server: SharingServerDecision.denied, state: 'consent_required');
    expect(p.phase, ShareUploadPhase.paused);
    expect(p.waitReason, isNull);
  });

  test('blocked right after collection is recorded, not dropped', () async {
    collect = (_, _) async {
      decision = SharingServerDecision.denied;
      blockedState = 'consent_required';
      return const ShareCollectionOutcome(complete: true);
    };
    final p = await stopWith();
    expect(p.collectionComplete, isFalse);
    expect(p.waitReason, ShareUploadWaitReason.consentRequired);
  });

  group('collector exception', () {
    for (final (name, error, reason) in <(String, Object, ShareUploadWaitReason)>[
      ('unknown failure', StateError('x'), ShareUploadWaitReason.causeUnknown),
      ('store unavailable', CaptureStoreUnavailable('x'), ShareUploadWaitReason.storageUnavailable),
    ]) {
      test('$name → ${reason.name}', () async {
        collect = (_, _) async => throw error;
        final p = await stopWith();
        expect(p.waitReason, reason);
        expect(p.phase, ShareUploadPhase.waiting);
      });
    }
  });

  group('SyncRunResult → wait reason', () {
    ShareUploadWaitReason of(SyncRunResult r) => shareWaitReasonForSyncResult(r);
    SyncRunResult failed({
      String? message,
      Object? official,
      Set<int> statuses = const {},
      bool busy = false,
      SyncAdmissionReason? admission,
      bool cancelled = false,
      SyncFailureKind? kind,
    }) => SyncRunResult(
      failureKind: kind,
      done: 0,
      errors: 0,
      failed: true,
      busy: busy,
      cancelled: cancelled,
      errorMessage: message,
      officialFailure: official,
      httpStatuses: statuses,
      admissionReason: admission,
    );
    test('network and login-text failures are not storage', () {
      expect(of(failed(message: '안전신문고에 연결하지 못했어요.')), ShareUploadWaitReason.causeUnknown);
      expect(of(failed(message: 'sync_incomplete')), ShareUploadWaitReason.causeUnknown);
      expect(of(failed(message: '로그인이 만료됐어요.', statuses: {401})), ShareUploadWaitReason.causeUnknown);
      expect(of(failed(cancelled: true)), ShareUploadWaitReason.causeUnknown);
      expect(of(const SyncRunResult(done: 1, errors: 0, started: true)), ShareUploadWaitReason.causeUnknown);
    });
    test('typed failure kind maps; account notice sources are a login recheck', () {
      expect(of(failed(kind: SyncFailureKind.network)), ShareUploadWaitReason.networkUnavailable);
      expect(of(failed(kind: SyncFailureKind.authentication)), ShareUploadWaitReason.authenticationRequired);
      expect(
        of(failed(admission: SyncAdmissionReason.communityBlocked)),
        ShareUploadWaitReason.authenticationRequired,
      );
      expect(
        of(failed(message: 'local_account_unverified')),
        ShareUploadWaitReason.authenticationRequired,
      );
    });
    test('typed sources map to their reason', () {
      expect(of(failed(busy: true)), ShareUploadWaitReason.otherSyncRunning);
      expect(of(failed(statuses: {429})), ShareUploadWaitReason.officialRateLimited);
      expect(
        of(failed(official: const OfficialIosTransportException('network'))),
        ShareUploadWaitReason.networkUnavailable,
      );
      expect(
        of(failed(admission: SyncAdmissionReason.ownershipBlocked)),
        ShareUploadWaitReason.scopeChanged,
      );
      expect(
        of(failed(message: 'community_store_unavailable: x')),
        ShareUploadWaitReason.storageUnavailable,
      );
      expect(
        of(failed(message: SyncEngine.rebuildBlockedMessage)),
        ShareUploadWaitReason.otherSyncRunning,
      );
    });
  });

  group('D540 share progress', () {
    const event = 'cannot-send-event', source = 'cannot-send-source';

    Future<void> seedPermanentCannotSend() async {
      final rawSha = 'a' * 64;
      await f.store.db.insert('source_journal', {
        'event_id': event,
        'project_namespace': f.scope.projectNamespace,
        'local_dataset_id': f.scope.localDatasetId,
        ...f.context,
        'source_report_id': source,
        'source_revision': 500,
        'event_type': 'upsert',
        'captured_at': '2026-11-21T12:00:00.000Z',
        'capture_trigger': 'realtime',
        'schema_version': 3,
        'parser_version': 'test',
        'payload_json': '{}',
        'payload_sha256': rawSha,
        'raw_event_json': jsonEncode({
          'compact': false,
          'raw': {
            'sha256': rawSha,
            'fetched_at': '2026-11-21T12:00:00.000Z',
            'source': 'crawl',
          },
          'supplement_sha256': 'b' * 64,
        }),
        'eligible': 1,
        'personal_save_state': 'saved',
        'blocked_reason': null,
      }..remove('policy_version'));
      await f.state.write('${f.bridge.retryPrefix}$event', {
        'source_id': source,
        'journal_event_id': event,
        'retries': 1,
        'reason': 'personal_raw_missing',
        'next_retry_ms': f.now
            .add(const Duration(days: 1))
            .millisecondsSinceEpoch,
      });
    }

    test('cannotSend with zero pending blocks and is shown separately', () async {
      await seedPermanentCannotSend();
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, source));
      await jobs.finish(attempt, collectionComplete: true);
      final p = await readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      expect(p.checkedReports, 1);
      expect(p.completedReports, 0);
      expect(p.pendingReports, 0);
      expect(p.cannotSendReports, 1);
      expect(p.phase, ShareUploadPhase.blocked);
      expect(sharingProgressCountLines(p), [
        '신고 확인 1건 / 서버 보관 완료 0건 (지도 공개 0건) / 전송 대기 0건',
        '확인 필요 1건',
      ]);
    });

    test('transient retry keeps the report in pending', () async {
      await seedPermanentCannotSend();
      await f.state.write('${f.bridge.retryPrefix}$event', {
        'source_id': source,
        'journal_event_id': event,
        'retries': 1,
        'reason': 'unavailable',
        'next_retry_ms': f.now
            .add(const Duration(minutes: 15))
            .millisecondsSinceEpoch,
      });
      await jobs.request(f.scope, ShareUploadStartReason.consentGranted);
      final attempt = (await jobs.claim(f.scope))!;
      await f.store.transaction((tx) => jobs.checkedIn(tx, attempt, source));
      await jobs.finish(attempt, collectionComplete: true);
      final p = await readShareJobProgress(
        db: f.store.db,
        scope: f.scope,
        job: (await jobs.read(f.scope))!,
      );
      expect(p.pendingReports, 1);
      expect(p.cannotSendReports, 0);
      expect(p.phase, ShareUploadPhase.confirming);
      expect(sharingProgressCountLines(p), [
        '신고 확인 1건 / 서버 보관 완료 0건 (지도 공개 0건) / 전송 대기 1건',
      ]);
    });
  });
}
