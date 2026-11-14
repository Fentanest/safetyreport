// OPTLINK-BACKFILL-SCOPE: 옛 원문을 새 동의 grant로 올리는 보충 경로 차단.
//
// 주입된 SharingStatusService가 있을 때만 강제 규칙이 동작한다(미주입=기존 동작,
// 기존 시험·미배선 호출부 보존). 판정·읽기 실패는 실패로 닫는다(보충하지 않음).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/fine_estimate_resend.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'optlink_sharing_fake.dart';
import 'uploader_test.dart' as u;

const _kGrant = '22222222-2222-4222-8222-222222222222';
const _kOtherGrant = '33333333-3333-4333-8333-333333333333';
const _kFp = 'fp1';

Map<String, dynamic> _envelopeFor(String id) => {
  'resultCode': '0000',
  'result': {
    'C_NO': id,
    'C_NOW': 10,
    'C_A_CONTENTS':
        '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n'
        '* 차량번호 : 12가3456\n* 발생일자 : 2026-09-01\n* 발생시각 : 08:00\n신고합니다',
    'RN_ADRES': '서울특별시 강서구 마곡동 1',
    'STTEMNT_NO': 'SPP-2512-$id',
    'C_A_TITLE': '(자동차·교통위반) 신호위반',
    'C_DATE': '2025-12-30 23:40:00',
    'answers': [
      {
        'C_MANAGER_TYPE_NM': '수용',
        'C_MANAGE_CONTENTS': '과태료 40,000원을 부과하였습니다.',
        'C_MANAGE_ORG_NAME': '서울특별시 강서경찰서 교통과',
        'C_MANAGE_MAN': '김담당',
        'C_DATE': '2026-01-02',
      },
    ],
  },
};

Report _reportFor(String id) => Report(
  id: id,
  reportNumber: 'SPP-2512-$id',
  name: '(자동차·교통위반) 신호위반',
  date: '2025-12-30',
  responseDate: '2026-01-02',
  agency: '서울특별시 강서경찰서 교통과',
  manager: '김담당',
  status: '수용',
  result: '수용',
  fineInfo: '과태료 40,000원',
  penaltyPoints: '',
  carNumber: '12가3456',
  law: '',
  location: '서울특별시 강서구 마곡동 1',
  occurrenceDate: '2026-09-01',
  occurrenceTime: '08:00',
  reportContent: '신고합니다',
  processContent: '과태료 40,000원을 부과하였습니다.',
  attachedPhotos: '',
);

Future<void> _seedRaw(String id) async {
  await LocalDbService.upsertReport(
    _reportFor(id),
    'traffic',
    '자동차·교통위반-신호위반',
  );
  final prepared = prepareRawDetail(_envelopeFor(id));
  await (await LocalDbService.db).insert('report_detail_raw', {
    'ID': id,
    'raw_zlib': compressRawDetail(prepared.canonical),
    'raw_sha256': prepared.sha256,
    'raw_size': prepared.canonical.length,
    'fetched_at': '2026-10-17T12:00:00.000Z',
    'source': 'crawl',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

Future<void> _markIngestReady(CommunityStore store) async {
  final ctx = (await store.activeContext())!;
  await store.setMeta(
    'ingest_status',
    jsonEncode({
      'consent': {
        'state': 'active',
        'grant_id': ctx['consent_grant_id'],
        'policy_version': ctx['policy_version'],
      },
      'ingest': {
        'contracts': [1, 2],
        'raw_policy_version': ctx['policy_version'],
      },
    }),
  );
}

Future<LocalCaptureOrigin> _originWithLocal(
  CommunityStore store, {
  String grant = _kGrant,
  String contributor = _kFp,
}) async => originFor(
  grant: grant,
  owner: 'owner-1',
  contributor: contributor,
  dataset: 'ds1',
  local: await store.localDatasetId(),
);

/// fine 재전송용: 추정 없는 옛 journal + report_latest (grant·owner 지정 가능).
Future<void> _seedOldJournal(
  CommunityStore store,
  String id, {
  required int revision,
  required String fineInfo,
  required String entryValue,
  String grant = _kGrant,
  String fingerprint = _kFp,
}) async {
  await LocalDbService.upsertReport(
    Report(
      id: id,
      reportNumber: 'SPP-2609-$id',
      name: '장애인구역 불법주차',
      date: '2026-09-01',
      responseDate: '2026-09-10',
      agency: '서울특별시 중구청',
      manager: '홍길동',
      status: '수용',
      result: '수용',
      fineInfo: fineInfo,
      penaltyPoints: '',
      carNumber: '12가3456',
      law: '',
      location: '서울특별시 중구 세종대로 110',
      occurrenceDate: '2026-09-01',
      occurrenceTime: '10:00',
      reportContent: '',
      processContent: '',
    ),
    'parking',
    entryValue,
  );
  final db = await LocalDbService.db;
  final row = (await db.query(
    'reports',
    where: 'ID=?',
    whereArgs: [id],
  )).single;
  String value(String key) => row[key]?.toString() ?? '';
  final payload = buildPayload(
    buildAdapterInput(
      status: value('처리상태'),
      reportNumber: value('신고번호'),
      fineInfo: value('범칙금_과태료'),
      date: value('신고일'),
      responseDate: value('답변일'),
      agency: value('처리기관'),
      agencyCode: row['처리기관코드'] as String?,
      manager: value('담당자'),
      carNumber: value('차량번호'),
      location: value('위반장소'),
      penaltyPoints: value('벌점'),
      entryValue: value('entry_value'),
      ssnpcCd: row['ssnpc_cd'] as String?,
      ssnpcType: row['ssnpc_type'] as String?,
      violationLaw: value('위반법규'),
      progressStatus: value('상태'),
      reportName: value('신고명'),
      occurrenceTime: value('발생시각'),
      photoFirstCapture: row['사진_첫촬영'] as String?,
      photoLastCapture: row['사진_끝촬영'] as String?,
    ),
  );
  payload.remove('fine_estimate');
  final text = canonicalJson(payload);
  final sha = sha256.convert(utf8.encode(text)).toString();
  final eventId = 'old-$id-$revision';
  await store.db.insert('source_journal', {
    'event_id': eventId,
    'project_namespace': 'ns1',
    'local_dataset_id': await store.localDatasetId(),
    'dataset_key': 'ds1',
    'source_report_id': id,
    'report_number': 'SPP-2609-$id',
    'source_revision': revision,
    'event_type': 'completed_observation',
    'captured_at': '2026-10-01T00:00:00.000Z',
    'capture_trigger': 'realtime',
    'schema_version': 1,
    'parser_version': 'mobile-parser-5',
    'payload_json': text,
    'payload_sha256': sha,
    'eligible': 1,
    'contributor_fingerprint': fingerprint,
    'connection_id': '11111111-1111-4111-8111-111111111111',
    'writer_epoch': 1,
    'consent_grant_id': grant,
    'personal_save_state': 'saved',
  });
  await store.db.insert('report_latest', {
    'local_dataset_id': await store.localDatasetId(),
    'source_report_id': id,
    'event_id': eventId,
    'payload_sha256': sha,
    'eligible': 1,
    'source_generation': 0,
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  await store.setMeta('next_revision', '${revision + 1}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dbDir;
  late CommunityStore store;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dbDir = Directory.systemTemp.createTempSync('sr_optlink_scope_');
    await databaseFactory.setDatabasesPath(dbDir.path);
  });
  tearDownAll(() async {
    await LocalDbService.closeDb();
    if (dbDir.existsSync()) dbDir.deleteSync(recursive: true);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await u.openStore();
    await _markIngestReady(store);
    RawBackfillRuntimeBackend.satisfactionForTest = null;
    RawBackfillRuntimeBackend.totalCountForTest = null;
  });
  tearDown(() async {
    RawBackfillRuntimeBackend.satisfactionForTest = null;
    RawBackfillRuntimeBackend.totalCountForTest = null;
    RawBackfillRuntimeBackend.fetchDetailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    RawBackfillRuntime.stop();
    await u.closeStore(store);
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
  });

  RawBackfillRuntimeBackend backend([SharingStatusService? sharing]) =>
      RawBackfillRuntimeBackend(
        store,
        () => true,
        projectNamespaceOverride: u.kNs,
        slice: const Duration(minutes: 5),
        sharing: sharing,
      );

  group('raw_backfill grant gate', () {
    test('옛 grant 원문은 현재 grant로 보충하지 않는다(prepare 차단)', () async {
      await _seedRaw('R1');
      final b = backend(
        FakeBackfillSharing(
          active: true,
          mayQuery: true,
          origin: await _originWithLocal(store, grant: _kOtherGrant),
        ),
      );
      expect(await b.scope(), isNotNull);
      await expectLater(
        b.prepare('R1'),
        throwsA(
          isA<BackfillBlocked>().having((e) => e.reason, 'reason', 'grant_changed'),
        ),
      );
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('같은 grant라도 관측 근거 없는 저장 원문은 강제 enqueue하지 않는다', () async {
      await _seedRaw('R1');
      final b = backend(
        FakeBackfillSharing(
          active: true,
          mayQuery: true,
          origin: await _originWithLocal(store),
        ),
      );
      expect(await b.scope(), isNotNull);
      expect((await b.prepare('R1'))['eligible'], true);
      await expectLater(
        b.enqueue('R1', 'run-1'),
        throwsA(
          isA<BackfillBlocked>().having(
            (e) => e.reason,
            'reason',
            'no_prior_observation',
          ),
        ),
      );
      expect(await store.db.query('source_journal'), isEmpty);
    });

    test('같은 grant의 기존 보충은 그대로 된다(채택)', () async {
      await _seedRaw('R1');
      // B단계의 일반 상세 저장이 남긴 것 같은 같은 grant 관측을 둔다.
      final localId = await store.localDatasetId();
      await store.db.insert('source_journal', {
        'event_id': 'seed-R1',
        'project_namespace': u.kNs,
        'local_dataset_id': localId,
        'dataset_key': 'ds1',
        'source_report_id': 'R1',
        'report_number': 'SPP-2512-R1',
        'source_revision': 1,
        'event_type': 'completed_observation',
        'captured_at': '2026-10-01T00:00:00.000Z',
        'capture_trigger': 'realtime',
        'schema_version': 1,
        'parser_version': 'mobile-parser-5',
        'payload_json': '{}',
        'payload_sha256': 'seed',
        'eligible': 1,
        'contributor_fingerprint': _kFp,
        'connection_id': '11111111-1111-4111-8111-111111111111',
        'writer_epoch': 1,
        'consent_grant_id': _kGrant,
        'personal_save_state': 'saved',
      });
      await store.setMeta('next_revision', '2');
      final firstGate = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      final first = backend(firstGate);
      await first.scope();
      expect((await first.prepare('R1'))['eligible'], true);
      final event = await first.enqueue('R1', 'run-1');
      expect(event, isNotNull);
      // B단계의 일반 상세 저장이 달아 두는 표시 그대로 돌려놓는다.
      await store.db.update(
        'source_journal',
        {'capture_trigger': 'raw_backfill'},
        where: 'event_id=?',
        whereArgs: [event],
      );
      final gated = backend(
        FakeBackfillSharing(
          active: true,
          mayQuery: true,
          origin: await _originWithLocal(store),
        ),
      );
      await gated.scope();
      expect(await gated.enqueue('R1', 'run-2'), event);
    });

    test('연동하지 않은 폰에서는 run이 게이트 확인도 하지 않는다', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      var verified = 0;
      final marker = await RawBackfillRuntime.run(
        store: store,
        verify: () async {
          verified++;
          return true;
        },
        sharing: FakeBackfillSharing(),
      );
      expect(marker, isNull);
      expect(verified, 0, reason: '공유 판정 비활성에서는 206 게이트를 묻지 않는다');
      // 대조: 공유 활성 + 게이트 거짓이면 게이트는 exactly 1회만 묻는다.
      verified = 0;
      final blocked = await RawBackfillRuntime.run(
        store: store,
        verify: () async {
          verified++;
          return false;
        },
        sharing: FakeBackfillSharing(
          active: true,
          mayQuery: true,
          origin: await _originWithLocal(store),
        ),
      );
      expect(blocked, isNull);
      expect(verified, 1);
    });
  });

  group('no injection is fail-closed, not legacy', () {
    test('run without sharing throws and never asks the gate', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      var verified = 0;
      await expectLater(
        RawBackfillRuntime.run(
          store: store,
          verify: () async {
            verified++;
            return true;
          },
        ),
        throwsA(isA<SharingUninstalled>()),
      );
      expect(verified, 0);
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('prepare/enqueue without sharing throw', () async {
      await _seedRaw('R1');
      final b = backend();
      expect(await b.scope(), isNotNull);
      await expectLater(
        b.prepare('R1'),
        throwsA(isA<SharingUninstalled>()),
      );
      await expectLater(
        b.enqueue('R1', 'run-1'),
        throwsA(isA<SharingUninstalled>()),
      );
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('start/retry without sharing throw instead of running legacy', () async {
      await expectLater(
        RawBackfillRuntime.start(store, () async => true),
        throwsA(isA<SharingUninstalled>()),
      );
      await expectLater(
        RawBackfillRuntime.retry(),
        throwsA(isA<SharingUninstalled>()),
      );
    });

    test('bulk/single resend without sharing throw', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      await expectLater(
        resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
        ),
        throwsA(isA<SharingUninstalled>()),
      );
      await expectLater(
        refreshFineEstimateFor(
          'R1',
          store: store,
          projectNamespaceOverride: 'test',
        ),
        throwsA(isA<SharingUninstalled>()),
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });
  });

  group('wake result and static sharing lifecycle', () {
    test('fresh isolate: wake has no entry and retry has no sharing', () async {
      expect(
        await Isolate.run(() => RawBackfillRuntime.wake()),
        WakeResult.noEntry,
      );
      await expectLater(
        Isolate.run(() => RawBackfillRuntime.retry()),
        throwsA(isA<SharingUninstalled>()),
      );
    });

    test('stored entry is replaced by the explicit argument', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      var verified = 0;
      Future<bool> verify() async {
        verified++;
        return false;
      }

      await RawBackfillRuntime.run(
        store: store,
        verify: verify,
        sharing: FakeBackfillSharing(active: true, mayQuery: true),
      );
      expect(verified, 1);
      // 같은 호출에 다른 판정을 넘기면 보관된 것이 아니라 넘긴 것을 쓴다.
      await RawBackfillRuntime.run(
        store: store,
        verify: verify,
        sharing: FakeBackfillSharing(),
      );
      expect(verified, 1, reason: '비활성 판정이 보관된 활성을 덮어쓴다');
      // 인자 없으면 보관된 것(비활성)을 쓴다.
      expect(
        await RawBackfillRuntime.run(store: store, verify: verify),
        isNull,
      );
      expect(verified, 1);
      // stop 뒤에는 보관도 없어 throw다.
      RawBackfillRuntime.stop();
      await expectLater(
        RawBackfillRuntime.run(store: store, verify: verify),
        throwsA(isA<SharingUninstalled>()),
      );
    });

    test('wake after stop reports noSharing without scheduling or errors', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await RawBackfillRuntime.start(
        store,
        () async => false,
        sharing: FakeBackfillSharing(active: true, mayQuery: true),
      );
      RawBackfillRuntime.stop();
      Object? caught;
      WakeResult? result;
      await runZonedGuarded(
        () async {
          result = RawBackfillRuntime.wake();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        },
        (e, _) {
          caught = e;
        },
      );
      expect(result, WakeResult.noSharing);
      expect(caught, isNull);
    });

    test('wake schedules when an entry is stored', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await RawBackfillRuntime.start(
        store,
        () async => false,
        sharing: FakeBackfillSharing(active: true, mayQuery: true),
      );
      Object? caught;
      WakeResult? result;
      await runZonedGuarded(
        () async {
          result = RawBackfillRuntime.wake();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        },
        (e, _) {
          caught = e;
        },
      );
      expect(result, WakeResult.scheduled);
      expect(caught, isNull);
      RawBackfillRuntime.stop();
    });
  });

  group('single refresh grant check (P1)', () {
    test('다른 grant의 관측을 단건으로 재발급하지 않는다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
        grant: _kOtherGrant,
      );
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      expect(
        await refreshFineEstimateFor(
          'R1',
          store: store,
          projectNamespaceOverride: 'test',
          sharing: sharing,
        ),
        isNull,
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('같은 grant의 관측은 단건으로 그대로 갱신한다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      final cap = await refreshFineEstimateFor(
        'R1',
        store: store,
        projectNamespaceOverride: 'test',
        sharing: sharing,
      );
      expect(cap?.eventId, isNotNull);
    });

    test('교체 중(context grant 불일치)에는 bulk·단건 모두 실행하지 않는다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      // 현재 context는 새 grant, 원본은 옛 grant인 교체 중 상태.
      await store.setContext({
        'contributor_fingerprint': _kFp,
        'connection_id': '11111111-1111-4111-8111-111111111111',
        'writer_epoch': 1,
        'dataset_key': 'ds1',
        'consent_grant_id': _kOtherGrant,
        'policy_version': '2026-09-28.1',
        'consent_text_sha256': 'abc',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      });
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      expect(
        await resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
          sharing: sharing,
        ),
        0,
      );
      expect(
        await refreshFineEstimateFor(
          'R1',
          store: store,
          projectNamespaceOverride: 'test',
          sharing: sharing,
        ),
        isNull,
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });
  });

  group('B step fixes origin before fetch and rechecks before save (P2)', () {
    Future<void> writeOrigin({
      required String grant,
      String? contributor,
      int rev = 0,
    }) async {
      final origin = originFor(
        grant: grant,
        owner: 'owner-1',
        contributor: contributor ?? _kFp,
        dataset: 'ds1',
        local: await store.localDatasetId(),
      );
      await store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode(origin.toJson()),
      );
    }

    SharingStatusService liveSharing() => SharingStatusService(
      captureOriginReader: () => readLocalCaptureOriginFrom(store.db),
    );

    void armSession() {
      SyncEngine.openCommunityStoreForTest = () async => store;
      SyncEngine.projectNamespaceForTest = 'test-ns';
      SyncEngine.retryFileForTest = File(
        '${Directory.systemTemp.path}/sr-optlink-retry-${DateTime.now().microsecondsSinceEpoch}.json',
      );
    }

    Future<void> seedPersonalOnly(String id) async {
      await LocalDbService.upsertReport(
        _reportFor(id),
        'traffic',
        '자동차·교통위반-신호위반',
      );
    }

    test('받는 도중 grant가 바뀌면 공유 journal 0', () async {
      await seedPersonalOnly('R9');
      await writeOrigin(grant: _kGrant);
      armSession();
      final entered = Completer<void>();
      final release = Completer<void>();
      RawBackfillRuntimeBackend.fetchDetailForTest = (id) async {
        entered.complete();
        await release.future;
        final envelope = _envelopeFor(id);
        return (
          result: (envelope['result'] as Map).cast<String, dynamic>(),
          envelope: envelope,
        );
      };
      final b = backend(liveSharing());
      expect(await b.scope(), isNotNull);
      final future = b.prepare('R9');
      await entered.future;
      await writeOrigin(grant: _kOtherGrant);
      release.complete();
      await expectLater(
        future,
        throwsA(
          isA<BackfillBlocked>().having((e) => e.reason, 'reason', 'grant_changed'),
        ),
      );
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('같은 grant면 B단계가 새 관측을 만든다', () async {
      await seedPersonalOnly('R9');
      await writeOrigin(grant: _kGrant);
      armSession();
      final envelope = _envelopeFor('R9');
      RawBackfillRuntimeBackend.fetchDetailForTest = (id) async => (
        result: (envelope['result'] as Map).cast<String, dynamic>(),
        envelope: envelope,
      );
      final b = backend(liveSharing());
      expect(await b.scope(), isNotNull);
      final prepared = await b.prepare('R9');
      expect(prepared['eligible'], true);
      final journals = await store.db.query('source_journal');
      expect(journals.length, 1);
      expect(journals.single['consent_grant_id'], _kGrant);
    });

    test('받는 도중 원본을 읽지 못하면 공유 발급 0(origin_unavailable)', () async {
      await seedPersonalOnly('R9');
      await writeOrigin(grant: _kGrant);
      armSession();
      final entered = Completer<void>();
      final release = Completer<void>();
      RawBackfillRuntimeBackend.fetchDetailForTest = (id) async {
        entered.complete();
        await release.future;
        final envelope = _envelopeFor(id);
        return (
          result: (envelope['result'] as Map).cast<String, dynamic>(),
          envelope: envelope,
        );
      };
      final b = backend(liveSharing());
      expect(await b.scope(), isNotNull);
      final future = b.prepare('R9');
      await entered.future;
      await store.setMeta(localCaptureOriginMetaKey, '{깨진 원본}');
      release.complete();
      await expectLater(
        future,
        throwsA(
          isA<BackfillBlocked>().having((e) => e.reason, 'reason', 'origin_unavailable'),
        ),
      );
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('outbox'), isEmpty);
    });
  });

  group('real SharingStatusService gate (P3)', () {
    test('no selection and no evidence: run stops before verify', () async {
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
      });
      await _markIngestReady(store);
      var verified = 0;
      expect(
        await RawBackfillRuntime.run(
          store: store,
          verify: () async {
            verified++;
            return false;
          },
          sharing: SharingStatusService(),
        ),
        isNull,
      );
      expect(verified, 0);
    });

    test('evidence plus allowed server check: run reaches verify', () async {
      SharedPreferences.setMockInitialValues({
        'appMode': 'standalone',
      });
      await _markIngestReady(store);
      var verified = 0;
      expect(
        await RawBackfillRuntime.run(
          store: store,
          verify: () async {
            verified++;
            return false;
          },
          sharing: SharingStatusService(
            priorConsentEvidence: () async => true,
            serverCheck: () async => SharingServerDecision.allowed,
          ),
        ),
        isNull,
      );
      expect(verified, 1);
    });

    test('backend reads a real stored origin', () async {
      final origin = await _originWithLocal(store);
      await store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode(origin.toJson()),
      );
      final sharing = SharingStatusService(
        captureOriginReader: () => readLocalCaptureOriginFrom(store.db),
      );
      await _seedRaw('R1');
      final b = backend(sharing);
      expect(await b.scope(), isNotNull);
      expect((await b.prepare('R1'))['eligible'], true);
    });
  });

  group('fine_estimate_resend grant/owner filter', () {
    test('다른 grant의 journal을 현재 grant로 재발급하지 않는다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
        grant: _kOtherGrant,
      );
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      expect(
        await resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
          sharing: sharing,
        ),
        0,
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('다른 owner의 journal을 재전송하지 않는다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
        fingerprint: 'fp-other',
      );
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      expect(
        await resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
          sharing: sharing,
        ),
        0,
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('같은 grant·같은 owner는 그대로 재전송한다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      expect(
        await resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
          sharing: sharing,
        ),
        1,
      );
    });

    test('연동하지 않은 폰에서는 bulk 재전송을 실행하지 않는다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      expect(
        await resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
          sharing: FakeBackfillSharing(),
        ),
        0,
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('연동하지 않은 폰에서는 단건 추정 갱신을 실행하지 않는다', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      expect(
        await refreshFineEstimateFor(
          'R1',
          store: store,
          projectNamespaceOverride: 'test',
          sharing: FakeBackfillSharing(),
        ),
        isNull,
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
    });
  });
}
