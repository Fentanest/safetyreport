// OPTLINK-BACKFILL-SCOPE: 옛 원문을 새 동의 grant로 올리는 보충 경로 차단.
//
// 공유 판정(SharingStatusService)은 모든 진입의 필수 인자다. 판정·읽기 실패는
// 실패로 닫는다(보충하지 않음, 연동 안 함으로 바꾸지 않음).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart' show MethodCall, PlatformException;
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/fine_estimate_resend.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/raw_backfill.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'optlink_sharing_fake.dart';
import 'uploader_test.dart' as u;

const _kGrant = '22222222-2222-4222-8222-222222222222';
const _kOtherGrant = '33333333-3333-4333-8333-333333333333';

/// 계정 지문은 제품 저장 검증과 같이 owner에서 유도한다(합성 'fp1'이 아니다).
final _kFp = fingerprintForOwner('owner-1');
const _kDb = 'optlink-db-1';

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
  await LocalDbService.upsertReport(_reportFor(id), 'traffic', '자동차·교통위반-신호위반');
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
  String? contributor,
}) async => originFor(
  grant: grant,
  owner: 'owner-1',
  contributor: contributor ?? _kFp,
  dataset: 'ds1',
  local: await store.localDatasetId(),
  dbIncarnation: _kDb,
);

/// fine 재전송용: 추정 없는 옛 journal + report_latest (grant·owner 지정 가능).
Future<void> _seedOldJournal(
  CommunityStore store,
  String id, {
  required int revision,
  required String fineInfo,
  required String entryValue,
  String grant = _kGrant,
  String? fingerprint,
}) async {
  fingerprint ??= _kFp;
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
    // 재전송과 같은 이름공간(발급 트랜잭션이 이것까지 대조한다).
    'project_namespace': 'test',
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

/// 고정 때는 같은 grant, 발급 트랜잭션 안의 재대조에서는 철회(none)인 판정.
class _RevokedOnRecheck extends FakeBackfillSharing {
  _RevokedOnRecheck({required super.origin})
    : super(active: true, mayQuery: true);
  @override
  Future<LocalCaptureOrigin> recheckLocalCaptureOrigin(
    LocalCaptureOrigin original, {
    DatabaseExecutor? executor,
  }) async => const LocalCaptureOrigin.none();
}

/// 같은 grant의 기존 관측 근거 한 행.
Future<void> seedSameGrantEvidence(CommunityStore store, String id) async {
  await store.db.insert('source_journal', {
    'event_id': 'seed-$id',
    'project_namespace': u.kNs,
    'local_dataset_id': await store.localDatasetId(),
    'dataset_key': 'ds1',
    'source_report_id': id,
    'report_number': 'SPP-2512-$id',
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
}

/// 앱 화면 게이트의 확인 결과와 이미 준비된 writer를 제공한다.
class _FreshGate implements CommunityGate {
  _FreshGate(this.onFresh);
  final GateState Function() onFresh;
  @override
  Future<GateState> requireFresh({Duration maxAge = Duration.zero}) async =>
      onFresh();
  @override
  Future<GateState> requireFreshSharing() => requireFresh();
  @override
  bool get writerSuperseded => false;
  @override
  String? get writerConnectionBlockCode => null;
  @override
  bool get writerConnectionDelayed => false;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected_gate_call: ${invocation.memberName}');
}

/// 공유 job 서비스 자리(이 시험은 원문 보충만 본다). 쓰이면 실패로 드러낸다.
class _NoJobs implements ShareUploadService {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected_job_call: ${invocation.memberName}');
}

/// mayQueryServer 읽기가 실패하는 판정.
class _UnreadableSharing extends SharingStatusService {
  @override
  Future<bool> mayQueryServer() async => throw StateError('prefs broken');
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
    // 제품 저장 검증과 맞는 계정 지문·DB incarnation(합성값이 아닌 실제 형태).
    final seeded = (await store.activeContext())!;
    await store.setContext({
      for (final k in contextFields)
        if (seeded.containsKey(k)) k: seeded[k],
      'contributor_fingerprint': _kFp,
    });
    await store.setMeta('db_incarnation', _kDb);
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

  RawBackfillRuntimeBackend backend(SharingStatusService sharing) =>
      RawBackfillRuntimeBackend(
        store,
        () => true,
        projectNamespaceOverride: u.kNs,
        slice: const Duration(minutes: 5),
        sharing: sharing,
      );

  List<MethodCall> mockNativeUploadWake() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
      expect(call.method, 'scheduleWork');
      calls.add(call);
      return {'registered': true};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null));
    return calls;
  }

  group('raw_backfill grant gate', () {
    test('headless raw backfill reserves its own upload wake without the app hook', () async {
      final calls = mockNativeUploadWake();
      final previous = CommunityUploadHooks.wakeUpload;
      var foregroundWakes = 0;
      CommunityUploadHooks.wakeUpload = (_) => foregroundWakes++;
      addTearDown(() => CommunityUploadHooks.wakeUpload = previous);
      final worker = RawBackfillRuntimeBackend(
        store,
        () => true,
        slice: const Duration(minutes: 5),
        background: true,
        sharing: FakeBackfillSharing(active: true, mayQuery: true),
      );
      await worker.wakeUpload();
      expect(foregroundWakes, 0);
      expect(calls.single.method, 'scheduleWork');
      expect(calls.single.arguments['unique'], 'community-upload-wake-v3');
    });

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
          isA<BackfillBlocked>().having(
            (e) => e.reason,
            'reason',
            'grant_changed',
          ),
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

  group('제품 진입 run()이 받은 판정으로 실제로 보충한다', () {
    // 원인(3X): run()이 백엔드를 만들 때 판정을 넘기지 않아 제품에서는 항목마다
    // 보충이 막혔다. 백엔드를 직접 만드는 시험은 이를 보지 못했으므로, 여기서는
    // 제품 진입 run()에서 시작해 실제 발급까지 값으로 본다.
    Future<void> seedEvidence(String id) async {
      await store.db.insert('source_journal', {
        'event_id': 'seed-$id',
        'project_namespace': u.kNs,
        'local_dataset_id': await store.localDatasetId(),
        'dataset_key': 'ds1',
        'source_report_id': id,
        'report_number': 'SPP-2512-$id',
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
    }

    test('같은 grant의 저장 원문을 run() 한 번으로 원문 보충 이벤트까지 만든다', () async {
      final uploadWake = mockNativeUploadWake();
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await _seedRaw('R1');
      await seedEvidence('R1');
      RawBackfillRuntimeBackend.totalCountForTest = () async => 1;
      // 공식 목록 한 쪽(답변 완료 신고 R1). 네트워크는 쓰지 않는다.
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 1,
        'result': [
          {'C_NO': 'R1', 'STTEMNT_NO': 'SPP-2512-R1', 'C_NOW': 10},
        ],
      };
      addTearDown(() => StandaloneApiService.listForTest = null);
      // 빌드에 설정된 서버 이름공간(시험 빌드에는 없다) — 시드 관측과 같은 값.
      RawBackfillRuntimeBackend.projectNamespaceForTest = u.kNs;
      addTearDown(
        () => RawBackfillRuntimeBackend.projectNamespaceForTest = null,
      );
      RawBackfillRuntimeBackend.satisfactionForTest = (_) async =>
          (score: null, cause: '', confirmed: true, exists: false);
      // DB 최적화는 끝난 폰(보충은 최적화 뒤에만 돈다).
      await DbOptimize.writeMeta({
        'target': mobileParserVersion,
        'cursor': '',
        'done': true,
      });
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      var verified = 0;
      Map<String, dynamic>? marker;
      // 목록 → 채우기 → 보내기 단계를 제품 진입 run()으로만 넘긴다.
      for (var i = 0; i < 5; i++) {
        marker = await RawBackfillRuntime.run(
          store: store,
          verify: () async {
            verified++;
            return true;
          },
          background: true,
          sharing: sharing,
        );
        final queued = await store.db.query(
          'raw_backfill_items',
          where: "report_id='R1' AND state='queued'",
        );
        if (queued.isNotEmpty) break;
      }
      expect(verified, greaterThan(0));
      expect(marker, isNotNull);
      final items = await store.db.query('raw_backfill_items');
      final r1 = items.singleWhere((r) => r['report_id'] == 'R1');
      final detail = (jsonDecode(r1['detail_json'] as String) as Map)
          .cast<String, Object?>();
      expect(detail['error'], isNull, reason: '판정이 백엔드까지 전달돼야 한다');
      expect(r1['state'], 'queued');
      expect(r1['event_id'], isNotNull);
      final issued = await store.db.query(
        'source_journal',
        where: "source_report_id='R1' AND capture_trigger LIKE 'raw_backfill%'",
      );
      expect(issued, hasLength(1));
      expect(issued.single['consent_grant_id'], _kGrant);
      expect(issued.single['raw_event_json'], isNotNull);
      final box = await store.db.query(
        'outbox',
        where: 'event_id=?',
        whereArgs: [issued.single['event_id']],
      );
      expect(box, hasLength(1));
      expect(uploadWake.single.arguments['unique'], 'community-upload-wake-v3');
    });

    test('run()은 예외를 삼키지 않는다(끊긴 run은 완료로 표시하지 않고 호출자에게 낸다)', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await _seedRaw('R1');
      await seedEvidence('R1');
      await store.setMeta('raw_backfill', jsonEncode({'state': 'filling'}));
      final before = await store.meta('raw_backfill');
      RawBackfillRuntimeBackend.totalCountForTest = () async => 1;
      // 진행 표시 저장이 실패하는 상황(디스크·DB 오류).
      await store.db.execute(
        "CREATE TRIGGER fail_marker BEFORE UPDATE ON meta WHEN NEW.key='raw_backfill' "
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      await store.db.execute(
        "CREATE TRIGGER fail_marker_insert BEFORE INSERT ON meta WHEN NEW.key='raw_backfill' "
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      await expectLater(
        RawBackfillRuntime.run(
          store: store,
          verify: () async => true,
          background: true,
          sharing: FakeBackfillSharing(
            active: true,
            mayQuery: true,
            origin: await _originWithLocal(store),
          ),
        ),
        throwsA(isA<DatabaseException>()),
      );
      await store.db.execute('DROP TRIGGER fail_marker');
      await store.db.execute('DROP TRIGGER fail_marker_insert');
      expect(await store.meta('raw_backfill'), before, reason: '완료로 표시하지 않는다');
      // lease는 풀려 다음 run이 들어올 수 있다.
      expect(
        await store.acquireLease(
          'raw_backfill',
          'probe',
          const Duration(seconds: 5),
        ),
        isTrue,
      );
    });

    // P3(검수 1회차): 보류만 남은 run의 깨우기 예약이 실패하면 삼키지 않는다.
    // 원래 오류를 진단 기록(닫힌 오류 종류)에 남기고 run의 실패로 호출자에게 낸다.
    // 대조: 예약이 되면 같은 상태에서 run은 'holds'를 돌려주고 예약은 정확히 1회.
    test('보류 깨우기 예약 실패는 기록하고 run의 예외로 낸다', () async {
      mockNativeUploadWake();
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await _seedRaw('R1');
      await seedEvidence('R1');
      RawBackfillRuntimeBackend.totalCountForTest = () async => 1;
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 1,
        'result': [
          {'C_NO': 'R1', 'STTEMNT_NO': 'SPP-2512-R1', 'C_NOW': 10},
        ],
      };
      addTearDown(() => StandaloneApiService.listForTest = null);
      RawBackfillRuntimeBackend.projectNamespaceForTest = u.kNs;
      addTearDown(
        () => RawBackfillRuntimeBackend.projectNamespaceForTest = null,
      );
      RawBackfillRuntimeBackend.satisfactionForTest = (_) async =>
          (score: null, cause: '', confirmed: true, exists: false);
      await DbOptimize.writeMeta({
        'target': mobileParserVersion,
        'cursor': '',
        'done': true,
      });
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      final wakes = <Duration>[];
      Object? wakeError;
      RawBackfillRuntime.scheduleWakeForTest = (delay) async {
        wakes.add(delay);
        final e = wakeError;
        if (e != null) throw e;
      };
      addTearDown(() => RawBackfillRuntime.scheduleWakeForTest = null);
      Future<Map<String, dynamic>?> runOnce() => RawBackfillRuntime.run(
        store: store,
        verify: () async => true,
        background: true,
        sharing: sharing,
      );
      for (var i = 0; i < 5; i++) {
        await runOnce();
        final queued = await store.db.query(
          'raw_backfill_items',
          where: "report_id='R1' AND state='queued'",
        );
        if (queued.isNotEmpty) break;
      }
      // R1을 먼 시각까지 보류로 둔다(보류만 남은 run).
      // (보류 시각은 항목 세부 기록(detail_json)에 있다.)
      Future<void> holdR1() async {
        final row = (await store.db.query(
          'raw_backfill_items',
          where: "report_id='R1'",
        )).single;
        final detail = (jsonDecode(row['detail_json'] as String) as Map)
            .cast<String, Object?>();
        detail['next_attempt_at'] =
            DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
        detail['hold_count'] = 1;
        await store.db.update('raw_backfill_items', {
          'state': 'hold',
          'detail_json': jsonEncode(detail),
        }, where: "report_id='R1'");
      }

      await holdR1();
      wakes.clear();
      final held = await runOnce();
      expect(held?['state'], 'holds');
      expect(wakes, hasLength(1), reason: '대조: 보류만 남으면 깨우기를 한 번 예약한다');

      final lines = <String>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = lines.add;
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      wakeError = PlatformException(code: 'work_manager_down');
      wakes.clear();
      await holdR1();
      await expectLater(
        runOnce(),
        throwsA(
          isA<PlatformException>().having(
            (e) => e.code,
            'code',
            'work_manager_down',
          ),
        ),
        reason: '예약 실패를 삼키지 않는다',
      );
      expect(wakes, hasLength(1));
      final failed = lines.where((l) => l.contains('"stage":"error"')).toList();
      expect(failed, hasLength(1), reason: '예약 실패를 진단에 한 번 남긴다');
      expect(failed.single, contains('"error":"platform"'));
      expect(
        failed.single,
        contains('"code":"raw_backfill_wake_schedule_failed"'),
      );
      expect(
        failed.single,
        isNot(contains('"code_ref"')),
        reason: '허용 목록의 이름으로 남는다',
      );
      // lease는 풀려 다음 run이 들어올 수 있다.
      expect(
        await store.acquireLease(
          'raw_backfill',
          'probe',
          const Duration(seconds: 5),
        ),
        isTrue,
      );
    });

    test('판정을 읽지 못하면 비활성으로 바꾸지 않고 예외로 낸다', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      var verified = 0;
      await expectLater(
        RawBackfillRuntime.run(
          store: store,
          verify: () async {
            verified++;
            return true;
          },
          sharing: _UnreadableSharing(),
        ),
        throwsA(isA<StateError>()),
      );
      expect(verified, 0);
      expect(await store.db.query('outbox'), isEmpty);
    });

    test('동의 근거를 읽지 못하면 재전송 2종은 조용한 0/null이 아니라 예외다(D225)', () async {
      await _seedOldJournal(
        store,
        'R1',
        revision: 1,
        fineInfo: '과태료',
        entryValue: '불법주정차신고-장애인 전용구역 불법주차',
      );
      final unreadable = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: const LocalCaptureOrigin.unavailable(),
      );
      await expectLater(
        resendFineEstimateIfNeeded(
          store: store,
          projectNamespaceOverride: 'test',
          sharing: unreadable,
        ),
        throwsA(isA<SharingOriginUnavailable>()),
      );
      await expectLater(
        refreshFineEstimateFor(
          'R1',
          store: store,
          projectNamespaceOverride: 'test',
          sharing: unreadable,
        ),
        throwsA(isA<SharingOriginUnavailable>()),
      );
      expect((await store.db.query('source_journal')).length, 1);
      expect(await store.db.query('outbox'), isEmpty);
      expect(await store.meta('fine_estimate_resend_done'), isNull);
    });
  });

  group('wake result and held entry lifecycle', () {
    test('fresh isolate: wake has no entry', () async {
      expect(
        await Isolate.run(() => RawBackfillRuntime.wake()),
        WakeResult.noEntry,
      );
    });

    test(
      'wake after stop reports noEntry without scheduling or errors',
      () async {
        SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
        var verified = 0;
        final verifiedOnce = Completer<void>();
        await RawBackfillRuntime.start(store, () async {
          verified++;
          if (!verifiedOnce.isCompleted) verifiedOnce.complete();
          return false;
        }, sharing: FakeBackfillSharing(active: true, mayQuery: true));
        // verify() runs only after the stored entry passes its gate check.
        await verifiedOnce.future;
        final afterStart = verified;
        RawBackfillRuntime.stop();
        Object? caught;
        WakeResult? result;
        await runZonedGuarded(
          () async {
            // stop() cleared the held entry: wake() is a synchronous noEntry and launches nothing.
            result = RawBackfillRuntime.wake();
          },
          (e, _) {
            caught = e;
          },
        );
        expect(result, WakeResult.noEntry);
        expect(caught, isNull);
        expect(verified, afterStart, reason: 'stop 뒤 wake는 run을 띄우지 않는다');
      },
    );

    test(
      'wake uses the sharing held by start (inactive stays inactive)',
      () async {
        SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
        var verified = 0;
        var checks = 0;
        final firstCheck = Completer<void>();
        final secondCheck = Completer<void>();
        await RawBackfillRuntime.start(
          store,
          () async {
            verified++;
            return false;
          },
          sharing: FakeBackfillSharing(
            onSharingActiveCheck: () {
              checks++;
              if (checks == 1 && !firstCheck.isCompleted) firstCheck.complete();
              if (checks == 2 && !secondCheck.isCompleted) secondCheck.complete();
            },
          ),
        );
        // The stored inactive entry makes the run stop at the gate check.
        await firstCheck.future;
        // Let that run clear its in-flight flag before waking it again.
        await Future<void>.delayed(Duration.zero);
        expect(RawBackfillRuntime.wake(), WakeResult.scheduled);
        await secondCheck.future;
        expect(verified, 0, reason: '보관된 비활성 판정이 그대로 쓰여 게이트를 묻지 않는다');
        RawBackfillRuntime.stop();
      },
    );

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
        dbIncarnation: _kDb,
      );
      await store.setMeta(
        localCaptureOriginMetaKey,
        jsonEncode(origin.toJson()),
      );
    }

    // 원문 보충은 연동 중인 폰에서만 돈다: 연동을 고른 폰의 실제 판정 서비스.
    SharingStatusService liveSharing() {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.sharingSelected: true,
      });
      return SharingStatusService(
        captureOriginReader: () => readLocalCaptureOriginFrom(store.db),
      );
    }

    void armSession() {
      SyncEngine.openCommunityStoreForTest = () async => store;
      SyncEngine.projectNamespaceForTest = 'test-ns';
      // 재시도 파일 형제 `.events-v1` 폴더까지 시험 전용 임시 폴더 안에 두어
      // TMPDIR 바로 아래에 `sr-optlink-retry-*` 잔여를 남기지 않는다.
      final retryDir = Directory.systemTemp.createTempSync(
        'sr_optlink_retry_',
      );
      addTearDown(() {
        if (retryDir.existsSync()) retryDir.deleteSync(recursive: true);
      });
      SyncEngine.retryFileForTest = File(
        '${retryDir.path}/community_capture_retry.json',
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
          isA<BackfillBlocked>().having(
            (e) => e.reason,
            'reason',
            'grant_changed',
          ),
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
      // 상세 저장은 개인 저장만 한다 — 공유 이벤트는 enqueue가 고정 grant로 한 번 만든다.
      expect(await store.db.query('source_journal'), isEmpty);
      final event = await b.enqueue('R9', 'run-1');
      expect(event, isNotNull);
      final journals = await store.db.query('source_journal');
      expect(journals.length, 1);
      expect(journals.single['consent_grant_id'], _kGrant);
      expect(journals.single['event_id'], event);
    });

    test('같은 grant라도 이번 run에서 새로 받지 않은 저장 원문은 근거가 아니다', () async {
      // 새 백엔드(다른 run)는 앞 run이 받은 것을 근거로 쓰지 않는다 — 옛 원문 차단과 같은 규칙.
      await seedPersonalOnly('R9');
      await writeOrigin(grant: _kGrant);
      armSession();
      final envelope = _envelopeFor('R9');
      RawBackfillRuntimeBackend.fetchDetailForTest = (id) async => (
        result: (envelope['result'] as Map).cast<String, dynamic>(),
        envelope: envelope,
      );
      final first = backend(liveSharing());
      await first.scope();
      await first.prepare('R9');
      final second = backend(liveSharing());
      await second.scope();
      await expectLater(
        second.enqueue('R9', 'run-2'),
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

    test('앞 grant에서 새로 받은 근거는 다른 grant 범위로 바뀐 뒤 쓰이지 않는다', () async {
      await seedPersonalOnly('R9');
      await writeOrigin(grant: _kGrant);
      armSession();
      final envelope = _envelopeFor('R9');
      RawBackfillRuntimeBackend.fetchDetailForTest = (id) async => (
        result: (envelope['result'] as Map).cast<String, dynamic>(),
        envelope: envelope,
      );
      final b = backend(liveSharing());
      await b.scope();
      await b.prepare('R9'); // G1으로 새로 받음.
      // 같은 백엔드에서 문맥·원본이 다른 grant(G2)로 바뀌고 범위를 다시 잡았다.
      final ctx = (await store.activeContext())!;
      await store.setContext({
        for (final k in contextFields)
          if (ctx.containsKey(k)) k: ctx[k],
        'consent_grant_id': _kOtherGrant,
      });
      await _markIngestReady(store);
      await writeOrigin(grant: _kOtherGrant);
      expect(await b.scope(), isNotNull);
      await expectLater(
        b.enqueue('R9', 'run-2'),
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

    test('고정 뒤 철회가 기록되면 발급 트랜잭션 안에서 막혀 아무것도 쓰지 않는다', () async {
      await _seedRaw('R1');
      await seedSameGrantEvidence(store, 'R1');
      final journalsBefore = (await store.db.query('source_journal')).length;
      // 고정할 때는 같은 grant, 발급 트랜잭션 안에서 다시 읽으면 철회(none).
      final b = backend(
        _RevokedOnRecheck(origin: await _originWithLocal(store)),
      );
      await b.scope();
      await expectLater(
        b.enqueue('R1', 'run-1'),
        throwsA(
          isA<BackfillBlocked>().having(
            (e) => e.reason,
            'reason',
            'grant_changed',
          ),
        ),
      );
      expect((await store.db.query('source_journal')).length, journalsBefore);
      expect(await store.db.query('outbox'), isEmpty);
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
          isA<BackfillBlocked>().having(
            (e) => e.reason,
            'reason',
            'origin_unavailable',
          ),
        ),
      );
      expect(await store.db.query('source_journal'), isEmpty);
      expect(await store.db.query('outbox'), isEmpty);
    });
  });

  group('real SharingStatusService gate (P3)', () {
    test('no selection and no evidence: run stops before verify', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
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
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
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

  group('앱 화면 진입(registerBackgroundJobs)이 같은 grant 원문 보충을 실제로 시작한다', () {
    Future<void> armRun() async {
      RawBackfillRuntimeBackend.totalCountForTest = () async => 1;
      StandaloneApiService.listForTest = (_, _) async => {
        'totalCnt': 1,
        'result': [
          {'C_NO': 'R1', 'STTEMNT_NO': 'SPP-2512-R1', 'C_NOW': 10},
        ],
      };
      RawBackfillRuntimeBackend.satisfactionForTest = (_) async =>
          (score: null, cause: '', confirmed: true, exists: false);
      RawBackfillRuntimeBackend.projectNamespaceForTest = u.kNs;
      await DbOptimize.writeMeta({
        'target': mobileParserVersion,
        'cursor': '',
        'done': true,
      });
    }

    setUp(() {
      SharingScope.resetForTest();
    });
    tearDown(() {
      RawBackfillRuntime.stop();
      CommunityUploadController.instance.stop();
      AuthControlSharing.unbind();
      SharingScope.resetForTest();
      StandaloneApiService.listForTest = null;
      RawBackfillRuntimeBackend.projectNamespaceForTest = null;
    });

    Future<void> wire(
      SharingStatusService sharing,
      void Function() onGate,
    ) async {
      CommunityWiring.wire(
        communityGate: _FreshGate(() {
          onGate();
          return const GateState(state: 'ok', canEnter: true);
        }),
        store: store,
        assembledSharingStatus: sharing,
        shareUploadService: _NoJobs(),
        recoverPendingSharing: () async {},
      );
    }

    Future<List<Map<String, Object?>>> waitQueued() async {
      for (var i = 0; i < 200; i++) {
        final rows = await store.db.query(
          'raw_backfill_items',
          where: "report_id='R1' AND state='queued'",
        );
        if (rows.isNotEmpty) return rows;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return const [];
    }

    test('연동 중인 폰: 진입이 같은 실제 서비스로 보충하고, 다시 시도는 등록된 게이트로 돈다', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await _seedRaw('R1');
      await seedSameGrantEvidence(store, 'R1');
      await armRun();
      var gateChecks = 0;
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      await wire(sharing, () => gateChecks++);
      await CommunityUploadHooks.registerBackgroundJobs!();
      final queued = await waitQueued();
      expect(queued, hasLength(1), reason: '앱 화면 진입에서 원문 보충이 실제로 돈다');
      final issued = await store.db.query(
        'source_journal',
        where: "source_report_id='R1' AND capture_trigger LIKE 'raw_backfill%'",
      );
      expect(issued, hasLength(1));
      expect(issued.single['consent_grant_id'], _kGrant);
      expect(gateChecks, greaterThan(0));
      // 앞 run이 lease를 놓을 때까지 기다린다(돌고 있는 run과 겹치지 않게).
      // acquireLease 성공 = 앞 run이 finally에서 lease를 놓아 끝났다는 완료 신호다.
      for (var i = 0; i < 200; i++) {
        if (await store.acquireLease(
          'raw_backfill',
          'probe',
          const Duration(seconds: 1),
        )) {
          await store.releaseLease('raw_backfill', 'probe');
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      // '다시 시도'는 이 진입이 등록한 게이트 확인으로 돈다(표시만 남지 않는다).
      final before = gateChecks;
      await RawBackfillRuntime.retry(sharing: sharing);
      expect(gateChecks, greaterThan(before));
      expect(await store.meta('raw_backfill_retry'), isNull);
    });

    test('같은 서비스가 비활성(판정 불가 포함)이면 진입해도 보충·게이트 확인 0', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      await _seedRaw('R1');
      await seedSameGrantEvidence(store, 'R1');
      await armRun();
      var gateChecks = 0;
      // 선택은 했지만 서버 판정이 활성이 아님(모름 포함) — 활성으로 추정하지 않는다.
      final sharing = FakeBackfillSharing(
        active: false,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      await wire(sharing, () => gateChecks++);
      await CommunityUploadHooks.registerBackgroundJobs!();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(await store.db.query('raw_backfill_items'), isEmpty);
      expect(gateChecks, 0);
    });

    test('철회·취소(cancelBackgroundJobs)는 보관된 진입을 비워 깨우기가 실행 0이다', () async {
      SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
      final sharing = FakeBackfillSharing(
        active: true,
        mayQuery: true,
        origin: await _originWithLocal(store),
      );
      await wire(sharing, () {});
      await CommunityUploadHooks.registerBackgroundJobs!();
      await CommunityUploadHooks.cancelBackgroundJobs!();
      expect(RawBackfillRuntime.wake(), WakeResult.noEntry);
    });
  });
}
