// DbOptimize 사용자 노출 글의 D123 점검: 화면·상태·영속 로그에 영문 클래스 이름이
// 없고 쉬운 말이 나오는지, 원 오류 종류는 runtime_diagnostics 닫힌 분류로 남는지.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/official_api_error.dart';
import 'package:safetyreport/services/raw_detail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ns = 'test-namespace';

/// 일반 동기화의 목록 API 한 항목(상세 `result`는 별도).
Map<String, dynamic> _envelopeFor(
  String id, {
  String seed = '',
  int cNow = 10,
}) => {
  'resultCode': '0000',
  'result': {
    'C_NO': id,
    'C_NAME': '홍길동$seed',
    'C_EMAIL': 'a@b.c',
    'C_PHONE': '01012345678',
    'C_PHONE2': '010-1234-5678',
    'C_ID': 'fixtureid1',
    'C_NOW': cNow,
    'C_A_CONTENTS':
        '본 신고는 안전신문고 앱의 자동차·교통위반 메뉴로 접수된 신고입니다\n'
        '* 차량번호 : 12가3456\n* 발생일자 : 2026-09-01\n* 발생시각 : 08:00\n신고합니다$seed',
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

Future<void> _insertRaw(String id, Map<String, dynamic> envelope) async {
  final prepared = prepareRawDetail(envelope);
  final d = await LocalDbService.db;
  await d.insert('report_detail_raw', {
    'ID': id,
    'raw_zlib': compressRawDetail(prepared.canonical),
    'raw_sha256': prepared.sha256,
    'raw_size': prepared.canonical.length,
    'fetched_at': '2026-10-17T00:00:00.000Z',
    'source': 'crawl',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
}

Report _reportFor(String id) => Report(
  id: id,
  reportNumber: 'SPP-2512-$id',
  name: '(자동차·교통위반) 신호위반',
  date: '2025-12-30',
  responseDate: '',
  agency: '',
  manager: '',
  status: '처리중',
  result: '진행',
  fineInfo: '',
  penaltyPoints: '',
  carNumber: '',
  law: '',
  location: '',
  occurrenceDate: '',
  occurrenceTime: '',
  reportContent: '',
  processContent: '',
  attachedPhotos: '',
);

/// 화면 글에 영문 클래스 이름이 있으면 안 된다(릴리스 난독화 대상·D123).
/// 신고 ID(R-1·SPP-… 등)는 허용하고, 예외 클래스명만 잡는다.
bool _hasCodeName(String line) =>
    RegExp(r'[A-Za-z_][A-Za-z0-9_]*Exception\b|[A-Za-z_][A-Za-z0-9_]*Error\b').hasMatch(line);

List<String> _logs() {
  final job = DbOptimizeState.jobForStatus();
  return [for (final line in (job?['log'] as List? ?? const [])) '$line'];
}

List<Map<String, Object?>> _diags(List<String> sink) => sink
    .map(
      (line) => jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
          as Map<String, Object?>,
    )
    .where(
      (row) =>
          row['event'] == 'backgroundCheck' && row['stage'] == 'error',
    )
    .toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late SharingStatusService sharing;
  late List<String> diagLines;
  late bool diagEnabled;
  late void Function(String)? diagSink;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    dir = Directory.systemTemp.createTempSync('sr_dboptimize_text_');
    await databaseFactory.setDatabasesPath(dir.path);
    DbOptimizeState.resetForTest();
    DbOptimize.resetForTest();
    DbOptimize.requestInterval = Duration.zero;
    DbOptimize.waitInterval = const Duration(milliseconds: 1);
    DbOptimize.loginRetryInterval = const Duration(milliseconds: 1);
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    const owner = '33333333-3333-4333-8333-333333333333';
    await store.setMeta('db_incarnation', 'text-fixture-db');
    final context = {
      'dataset_key': 'a' * 64,
      'contributor_fingerprint': normalContributor(owner),
      'consent_grant_id': '66666666-6666-4666-8666-666666666666',
      'connection_id': '55555555-5555-4555-555555555555',
      'writer_epoch': 7,
    };
    await store.setContext(context);
    await recordLocalCaptureOrigin(
      store: store,
      scope: ShareUploadScope(
        projectNamespace: _ns,
        ownerId: owner,
        datasetKey: 'a' * 64,
        localDatasetId: await store.localDatasetId(),
        consentGrantId: context['consent_grant_id'] as String,
      ),
      contributorFingerprint: normalContributor(owner),
      connectionId: context['connection_id'] as String,
      writerEpoch: 7,
    );
    sharing = SharingStatusService(
      store: store,
      serverCheck: () async => SharingServerDecision.allowed,
    );
    DbOptimize.openStoreForTest = () async => store;
    DbOptimize.namespaceForTest = _ns;
    diagLines = [];
    diagEnabled = RuntimeDiagnostics.enabled;
    diagSink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = diagLines.add;
  });

  tearDown(() async {
    RuntimeDiagnostics.enabled = diagEnabled;
    RuntimeDiagnostics.sink = diagSink;
    DbOptimize.resetForTest();
    DbOptimizeState.resetForTest();
    await LocalDbService.closeDb();
    try {
      await CommunityStore.closeForTest(store.path);
    } catch (_) {}
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<String> seedReport(String id) async {
    await LocalDbService.upsertReport(_reportFor(id), 'traffic', '자동차');
    final base = await LocalDbService.readReparseBase(id);
    expect(base, isNotNull);
    return id;
  }

  test('파싱 실패 로그는 쉬운 말로, 종류는 진단에만 남는다', () async {
    final report = DbOptimize.parseStoredResult('R-1', {
      'C_NO': 1,
      'answers': [
        [1],
      ],
    });
    expect(report, isNull);
    final line = _logs().last;
    expect(line, contains('건너뛰었어요'));
    expect(_hasCodeName(line), isFalse);
    final diags = _diags(diagLines);
    expect(diags, hasLength(1));
    expect(diags.single['code'], 'skipped');
    expect(
      ['state', 'format', 'argument', 'sqlite', 'other'],
      contains(diags.single['error']),
    );
  });

  test('재파싱 저장 실패 로그·원인은 쉬운 말로, 종류는 진단에만 남는다', () async {
    const id = '91000001';
    await seedReport(id);
    final base = await LocalDbService.readReparseBase(id);
    final report = DbOptimize.parseStoredResult('R-x', {
      'C_NO': int.parse(id),
      'C_NAME': '홍길동',
      'C_NOW': 10,
      'C_A_CONTENTS': '내용',
      'RN_ADRES': '서울',
      'answers': [],
    });
    expect(report, isNotNull);
    SaveTransient? thrown;
    try {
      await DbOptimize.saveReparsed(
        Report(
          id: id,
          reportNumber: 'SPP-2512-$id',
          name: 'n',
          date: 'd',
          responseDate: '',
          agency: '',
          manager: '',
          status: '처리중',
          result: '진행',
          fineInfo: '',
          penaltyPoints: '',
          carNumber: '',
          law: '',
          location: '',
          occurrenceDate: '',
          occurrenceTime: '',
          reportContent: '',
          processContent: '',
          attachedPhotos: '',
        ),
        '',
        '기타',
        openStore: () async => store,
        preRead: base!,
        sharing: sharing,
        captureFn: (adapterInput, rid) async {
          throw StateError('boom');
        },
      );
    } on SaveTransient catch (e) {
      thrown = e;
    }
    expect(thrown, isNotNull);
    // :844 — 안정된 닫힌 token만 남기고 난독화되는 종류 접미사를 뺀다.
    // (recordTransient가 이 note를 로그 시트에 싣는다 — 잔여 영문 token은 status에 별도 기록)
    expect(thrown!.note, 'local_reparse_record_failed');
    final line = _logs().last;
    expect(line, contains('다음에 다시 시도해요'));
    expect(_hasCodeName(line), isFalse);
    final diags = _diags(diagLines);
    expect(diags, hasLength(1));
    expect(diags.single['code'], 'failed');
    expect(diags.single['error'], 'state');
  });

  test('공유 확인 실패 로그는 쉬운 말로, 종류는 진단에만 남는다', () async {
    const id = '91000002';
    await seedReport(id);
    final base = await LocalDbService.readReparseBase(id);
    SaveTransient? thrown;
    try {
      await DbOptimize.saveReparsed(
        _reportFor(id),
        '',
        '기타',
        openStore: () async => store,
        preRead: base!,
        sharing: sharing,
        captureFn: (adapterInput, rid) async {
          await store.db.execute('DROP TABLE source_journal');
          return const CaptureResult(
            eventId: 'event-x',
            eventType: 'completed_observation',
            eligible: true,
            payloadSha256: 'p',
            sourceRevision: 1,
          );
        },
      );
    } on SaveTransient catch (e) {
      thrown = e;
    }
    expect(thrown, isNotNull);
    expect(thrown!.personalSaved, isTrue);
    expect(thrown.note, 'personal_saved_sharing_mark_pending');
    final line = _logs().last;
    expect(line, contains('개인 내용은 저장했어요'));
    expect(_hasCodeName(line), isFalse);
    final diags = _diags(diagLines);
    expect(diags, hasLength(1));
    expect(diags.single['code'], 'pending');
    expect(diags.single['error'], 'sqlite');
  });

  test('보류 삭제 실패 로그는 쉬운 말로, 종류는 진단에만 남는다', () async {
    await DbOptimize.deferManualSync(
      fullSync: true,
      preserveDataset: true,
      backgroundWorker: true,
    );
    DbOptimize.manualStarter = () async => true;
    DbOptimize.deleteMetaForTest = (_) async {
      throw StateError('boom');
    };
    await DbOptimize.runDeferredStarters();
    final line = _logs().last;
    expect(line, contains('다음에 다시 시작할 수 있어요'));
    expect(_hasCodeName(line), isFalse);
    final diags = _diags(diagLines);
    expect(diags, hasLength(1));
    expect(diags.single['code'], 'deferred');
    expect(diags.single['error'], 'state');
  });

  test('실행 중단의 화면·영속 글은 쉬운 말로, 종류는 진단에만 남는다', () async {
    await seedReport('91000003');
    await DbOptimize.maybeStart(
      isSyncing: () {
        throw StateError('boom');
      },
      fetchFn: (_) async => throw StateError('must not fetch'),
      wait: true,
    );
    final job = DbOptimizeState.jobForStatus();
    expect(job?['state'], 'error');
    final logLine = _logs().last;
    expect(logLine, contains('다음에 다시 시도해요'));
    expect(_hasCodeName(logLine), isFalse);
    final message = '${job?['message'] ?? ''}';
    expect(message, contains('다음에 다시 시도해요'));
    expect(_hasCodeName(message), isFalse);
    final raw = await LocalDbService.getMeta(DbOptimize.lastErrorKey);
    expect(raw, isNotNull);
    final persisted = jsonDecode(raw!) as Map;
    expect('${persisted['message']}', contains('다음에 다시 시도해요'));
    expect(_hasCodeName('${persisted['message']}'), isFalse);
    final diags = _diags(diagLines);
    expect(diags, hasLength(1));
    expect(diags.single['code'], 'failed');
    expect(diags.single['error'], 'state');
    // 다음 실행 복원도 같은 쉬운 말을 보인다.
    DbOptimizeState.resetForTest();
    expect(await DbOptimize.restorePersistedError(), isTrue);
    final restored = DbOptimizeState.jobForStatus();
    expect('${restored?['message']}', contains('다음에 다시 시도해요'));
    expect(_hasCodeName('${restored?['message']}'), isFalse);
  });

  test('철회된 관측의 건너뜀은 쉬운 말로, 종류는 진단에만 남는다', () async {
    const id = '92000001';
    await seedReport(id);
    final base = await LocalDbService.readReparseBase(id);
    await (await LocalDbService.db).delete('reports', where: 'ID = ?',
        whereArgs: [id]);
    Object? thrown;
    try {
      await DbOptimize.saveReparsed(
        _reportFor(id),
        '',
        '기타',
        openStore: () async => store,
        preRead: base!,
        sharing: sharing,
      );
    } catch (e) {
      thrown = e;
    }
    expect(thrown, isA<ReparseSkipped>());
    final line = _logs().last;
    expect(line, contains('건너뛰었어요'));
    expect(_hasCodeName(line), isFalse);
    final diags = _diags(diagLines);
    expect(diags, hasLength(1));
    expect(diags.single['code'], 'skipped');
  });

  test('lease 경합의 화면 줄은 쉬운 말로, 종류는 진단에만 남는다', () async {
    // lease 경합은 저장 대기로 기록된 뒤 :834에서 일시 실패로 전환된다(서버와 같음).
    // 화면에는 저장 대기 + 저장 실패 두 줄이 남고, lease token 자체는 나오지 않는다.
    const id = '92000002';
    await seedReport(id);
    await _insertRaw(id, _envelopeFor(id));
    DbOptimize.leaseWaitTimeout = Duration.zero;
    DbOptimize.leaseWaitPollInterval = Duration.zero;
    await store.acquireLease(
      'personal_sync',
      'text-test-holder',
      const Duration(minutes: 5),
    );
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => throw StateError('must not fetch'),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('다른 작업이 처리 중이라 다음에 다시 시도해요')),
      isTrue,
    );
    expect(
      lines.any((line) => line.contains('저장을 못 했어요')),
      isTrue,
    );
    expect(
      lines.any((line) => line.contains('일시 실패(재파싱 기록을 못 했어요)')),
      isTrue,
    );
    for (final line in lines.where(
      (l) => l.contains('다른 작업') || l.contains('저장을 못 했어요'),
    )) {
      expect(_hasCodeName(line), isFalse);
    }
    final diags = _diags(diagLines);
    expect(diags, isNotEmpty);
    expect(diags.every((d) => d['code'] == 'failed'), isTrue);
  });

  test('공유 저장소 실패의 화면 줄은 쉬운 말로, note에 예외문이 없다', () async {
    const id = '92000003';
    await seedReport(id);
    await _insertRaw(id, _envelopeFor(id));
    DbOptimize.openStoreForTest = () async => throw StateError('boom');
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => throw StateError('must not fetch'),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('공유 저장소를 열지 못했어요')),
      isTrue,
    );
    for (final line in lines.where((l) => l.contains('공유 저장소'))) {
      expect(_hasCodeName(line), isFalse);
    }
    final diags = _diags(diagLines);
    expect(
      diags.any(
        (d) => d['code'] == 'store_unavailable' && d['error'] == 'state',
      ),
      isTrue,
    );
  });

  test('동시 저장의 건너뜀은 쉬운 말로, 종류는 진단에만 남는다', () async {
    const id = '92000004';
    await seedReport(id);
    await _insertRaw(id, _envelopeFor(id));
    DbOptimize.captureForTest = (adapterInput, rid) async {
      final d = await LocalDbService.db;
      await d.update(
        'reports',
        {'답변일': '바뀜'},
        where: 'ID = ?',
        whereArgs: [rid],
      );
      return const CaptureResult(
        eventId: null,
        eventType: null,
        eligible: true,
        payloadSha256: 'p',
        sourceRevision: null,
      );
    };
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => throw StateError('must not fetch'),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('다른 곳에서 먼저 저장해')),
      isTrue,
    );
    for (final line in lines.where((l) => l.contains('다른 곳에서 먼저'))) {
      expect(_hasCodeName(line), isFalse);
    }
    final diags = _diags(diagLines);
    expect(diags.any((d) => d['code'] == 'Stale'), isTrue);
  });

  test('다시 받아오기 실패의 화면 줄은 쉬운 말로, 진단은 backed-off로 남는다',
      () async {
    const id = '92000005';
    await seedReport(id);
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => throw StateError('boom'),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('다시 받아오지 못했어요')),
      isTrue,
    );
    for (final line in lines.where((l) => l.contains('다시 받아오지'))) {
      expect(_hasCodeName(line), isFalse);
    }
    final diags = _diags(diagLines);
    expect(diags.any((d) => d['code'] == 'backoff'), isTrue);
  });

  test('서버에 없는 신고의 건너뜀은 쉬운 말로 남는다', () async {
    const id = '92000006';
    await seedReport(id);
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => throw const OfficialApiException(
        operation: OfficialApiOperation.detail,
        httpStatus: 404,
        reportUnavailable: true,
      ),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('서버에서 찾을 수 없어 건너뛰었어요')),
      isTrue,
    );
    for (final line in lines.where((l) => l.contains('서버에서 찾을 수 없어'))) {
      expect(_hasCodeName(line), isFalse);
    }
  });

  test('내용 없는 신고의 건너뜀은 쉬운 말로 남는다', () async {
    const id = '92000007';
    await seedReport(id);
    await _insertRaw(id, {'result': 'x'});
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => throw StateError('must not fetch'),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('받은 내용이 없어 건너뛰었어요')),
      isTrue,
    );
  });

  test('서버 한글 안내는 화면에 그대로 살린다', () async {
    const id = '92000008';
    await seedReport(id);
    await DbOptimize.processAll(
      sharing: sharing,
      fetchFn: (_) async => (
        result: <String, dynamic>{},
        envelope: <String, dynamic>{'error': '서버 점검 중이에요'},
      ),
      interval: Duration.zero,
      isSyncing: () => false,
      rebuildPending: () async => false,
    );
    final lines = _logs();
    expect(
      lines.any((line) => line.contains('서버 점검 중이에요')),
      isTrue,
    );
  });
}
