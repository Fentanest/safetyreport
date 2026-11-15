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
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _ns = 'test-namespace';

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
}
