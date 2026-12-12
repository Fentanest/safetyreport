import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart'
    show
        LocalCaptureJudge,
        PersonalOnlyCapture,
        PersonalOnlyReason,
        localCaptureOriginMetaKey;
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/official_api_error.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/capture_judge.dart';
import '../support/kakao_owner.dart';
import '../community/optlink_sharing_fake.dart';

const _fgsChannel = MethodChannel(
  'com.fentanest.mysafetyreport/permissions',
);

Map<String, dynamic> _item(
  String id, {
  String title = '(자동차·교통위반) 합성 신고',
  String number = 'SPP-2612-0000001',
}) => {
  'C_NO': id,
  'STTEMNT_NO': number,
  'C_A_TITLE': title,
  'C_NOW': 10,
  'C_DATE': '2026-12-01',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  late Directory dir;
  late CommunityStore store;
  late File retryFile;
  late List<Map<String, dynamic>> serverItems;
  late List<String> pageCalls;
  late List<String> detailCalls;
  late Set<String> failingDetails;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('sr_sync_helpers_');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    retryFile = File('${dir.path}/retry.json');
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'sync-helpers-fixture';
    SyncEngine.retryFileForTest = retryFile;
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    SyncEngine.beginOperation();
    await stampOwner(await LocalDbService.db);
    serverItems = [];
    pageCalls = [];
    detailCalls = [];
    failingDetails = {};
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fgsChannel, (call) async {
          if (call.method == 'startSyncFgs') return true;
          return null;
        });
    StandaloneApiService.listForTest = (start, end) async {
      // 첫 호출은 fetchTotalCount 의 건수 확인(1,1)이다.
      if (start == 1 && end == 1) {
        return {
          'totalCnt': serverItems.length,
          'result': serverItems.isEmpty ? <dynamic>[] : [serverItems.first],
        };
      }
      pageCalls.add('$start-$end');
      return {
        'totalCnt': serverItems.length,
        'result': serverItems.sublist(
          start - 1,
          end > serverItems.length ? serverItems.length : end,
        ),
      };
    };
    StandaloneApiService.detailForTest = (id) async {
      detailCalls.add(id);
      if (failingDetails.contains(id)) {
        throw const FormatException('synthetic detail failure');
      }
      final item = serverItems.firstWhere((i) => i['C_NO'] == id);
      final detail = {
        'C_NO': item['C_NO'],
        'STTEMNT_NO': item['STTEMNT_NO'],
        'C_A_TITLE': item['C_A_TITLE'],
        'C_NOW': item['C_NOW'],
        'C_DATE': item['C_DATE'],
        'C_A_CONTENTS': '합성 신고 내용',
      };
      return (result: detail, envelope: {'result': detail});
    };
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fgsChannel, null);
    for (var i = 0; i < 4; i++) {
      await SyncEngine.releaseFgs();
    }
    SyncEngine.beginOperation();
    StandaloneApiService.listForTest = null;
    StandaloneApiService.detailForTest = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await deleteDatabase(store.path);
    dir.deleteSync(recursive: true);
  });

  Future<SyncRunResult> sync({
    bool fullSync = false,
    LocalCaptureJudge? sharing,
  }) => SyncEngine.start(
    fullSync: fullSync,
    sharing: sharing ?? personalOnlyInTest,
    backgroundWorker: true,
  );

  Future<void> seedReport(String id) async {
    final db = await LocalDbService.db;
    await db.insert('reports', {
      'ID': id,
      '상태': '답변완료',
      '신고번호': 'SPP-2612-0000001',
      '신고명': '옛 신고명',
      '신고일': '2026-12-01',
      '처리상태': '답변완료',
      '종결여부': 'Y',
      '보완_미응답': 'N',
      '만족도조사여부': '참여 가능',
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<Map<String, dynamic>>> retryEvents() async {
    final folder = Directory('${retryFile.path}.events-v1');
    if (!await folder.exists()) return [];
    return [
      for (final entry in folder.listSync().whereType<File>())
        if (entry.path.endsWith('.json'))
          Map<String, dynamic>.from(
            jsonDecode(entry.readAsStringSync()) as Map,
          ),
    ];
  }

  group('전체 재동기화 사본 회전 판단', () {
    Future<LocalCaptureJudge> rotate({
      required bool fullSync,
      required bool isRebuild,
      required bool preserveDataset,
    }) => SyncEngine.maybeRotateFullResyncDatasetForTest(
      fullSync: fullSync,
      isRebuild: isRebuild,
      preserveDataset: preserveDataset,
      collectionSharing: personalOnlyInTest,
      store: store,
      projectNamespace: 'sync-helpers-fixture',
    );

    Future<LocalCaptureJudge> prepareKnownGrant({
      required bool originRow,
    }) async {
      var local = await store.localDatasetId();
      if (local.isEmpty) {
        local = 'helpers-dataset';
        await store.setMeta('local_dataset_id', local);
      }
      const incarnation = 'helpers-incarnation';
      await store.setMeta('db_incarnation', incarnation);
      final origin = originFor(
        grant: 'grant-1',
        owner: 'owner-1',
        contributor: fingerprintForOwner('owner-1'),
        dataset: 'dataset-1',
        local: local,
        dbIncarnation: incarnation,
      );
      if (originRow) {
        await store.setMeta(
          localCaptureOriginMetaKey,
          jsonEncode(origin.toJson()),
        );
      }
      return FakeBackfillSharing(mayQuery: true, origin: origin);
    }

    test('증분 실행은 판정을 그대로 둔다', () async {
      final result = await rotate(
        fullSync: false,
        isRebuild: false,
        preserveDataset: false,
      );
      expect(identical(result, personalOnlyInTest), isTrue);
      expect(await store.meta('offline_capture'), isNull);
    });

    test('다시 불러오기·원본 보존 실행은 판정을 그대로 둔다', () async {
      for (final flags in [
        (isRebuild: true, preserveDataset: false),
        (isRebuild: false, preserveDataset: true),
      ]) {
        final result = await rotate(
          fullSync: true,
          isRebuild: flags.isRebuild,
          preserveDataset: flags.preserveDataset,
        );
        expect(identical(result, personalOnlyInTest), isTrue);
      }
      expect(await store.meta('offline_capture'), isNull);
      expect(await store.meta('capture_preparation_failure_v1'), isNull);
    });

    test('공유 판정이 없으면 전체 재동기화도 사본을 돌리지 않는다', () async {
      final result = await rotate(
        fullSync: true,
        isRebuild: false,
        preserveDataset: false,
      );
      expect(identical(result, personalOnlyInTest), isTrue);
      expect(await store.meta('offline_capture'), isNull);
      expect(await store.meta('capture_preparation_failure_v1'), isNull);
    });

    test('공유 판정이 있으면 사본을 새로 만들고 판정을 유지한다', () async {
      final judge = await prepareKnownGrant(originRow: true);
      final before = await store.localDatasetId();
      final logs = <String>[];
      final sub = SyncEngine.events.listen((event) => logs.add(event.message));
      addTearDown(sub.cancel);

      final result = await SyncEngine.maybeRotateFullResyncDatasetForTest(
        fullSync: true,
        isRebuild: false,
        preserveDataset: false,
        collectionSharing: judge,
        store: store,
        projectNamespace: 'sync-helpers-fixture',
      );

      expect(identical(result, judge), isTrue);
      expect(await store.localDatasetId(), isNot(before));
      expect(
        logs,
        contains(
          '공유할 사본을 새로 만들어요. 이전에 보낸 기록과 서버에 공유한 자료는 그대로 남아 있어요.',
        ),
      );
      expect(await store.meta('capture_preparation_failure_v1'), isNull);
    });

    test('사본 회전이 실패하면 이번 실행만 개인 저장으로 낮춘다', () async {
      final judge = await prepareKnownGrant(originRow: false);
      final before = await store.localDatasetId();
      final logs = <String>[];
      final sub = SyncEngine.events.listen((event) => logs.add(event.message));
      addTearDown(sub.cancel);

      final result = await SyncEngine.maybeRotateFullResyncDatasetForTest(
        fullSync: true,
        isRebuild: false,
        preserveDataset: false,
        collectionSharing: judge,
        store: store,
        projectNamespace: 'sync-helpers-fixture',
      );

      expect(result, isA<PersonalOnlyCapture>());
      expect(
        (result as PersonalOnlyCapture).reason,
        PersonalOnlyReason.datasetRotationFailed,
      );
      expect(await store.localDatasetId(), before);
      expect(await store.meta('capture_preparation_failure_v1'), isNotNull);
      expect(
        logs,
        contains(
          '공유할 사본을 새로 만들지 못했어요. 이번에는 내 신고만 저장하고, 공유는 다음에 다시 해요.',
        ),
      );
    });
  });

  test('빈 목록은 목록 페이지를 받지 않고 완료로 끝난다', () async {
    final result = await sync();

    expect(result.started, isTrue);
    expect(result.failed, isFalse, reason: result.errorMessage);
    expect(result.listComplete, isTrue);
    expect(result.done, 0);
    expect(result.errors, 0);
    expect(pageCalls, isEmpty);
    expect(detailCalls, isEmpty);
  });

  test('목록을 받는 도중 멈추면 상세를 시작하지 않고 취소로 끝난다', () async {
    serverItems = [
      for (var i = 0; i < 60; i++) _item('STOP${i.toString().padLeft(4, '0')}'),
    ];
    final originalList = StandaloneApiService.listForTest!;
    StandaloneApiService.listForTest = (start, end) async {
      if (start != 1 || end != 1) SyncEngine.stop();
      return originalList(start, end);
    };

    final result = await sync();

    expect(result.cancelled, isTrue);
    expect(result.done, 0);
    expect(pageCalls, ['1-50']);
    expect(detailCalls, isEmpty);
  });

  test('상세 403이 세 번 이어지면 남은 신고를 받지 않고 재로그인 안내로 멈춘다', () async {
    serverItems = [
      for (var i = 0; i < 5; i++) _item('DENY${i.toString().padLeft(4, '0')}'),
    ];
    StandaloneApiService.detailForTest = (id) async {
      detailCalls.add(id);
      throw const OfficialApiException(
        operation: OfficialApiOperation.detail,
        httpStatus: 403,
      );
    };

    final result = await sync();

    expect(result.failed, isTrue);
    expect(result.errorMessage, contains('설정 > 재로그인'));
    expect(detailCalls, hasLength(3));
    expect(result.done, 0);
  });

  test('바뀌었지만 저장하지 못한 신고는 보완 재캡처 의도를 남긴다', () async {
    serverItems = [
      _item(
        'CHG0001',
        title: '(자동차·교통위반) 새 신고명',
        number: 'SPP-2612-0000001',
      ),
    ];
    await seedReport('CHG0001');
    failingDetails.add('CHG0001');

    final result = await sync(fullSync: true);

    expect(result.done, 0);
    expect(result.errors, 1);
    expect(detailCalls, ['CHG0001']);
    final events = await retryEvents();
    expect(
      events,
      contains(
        predicate<Map<String, dynamic>>(
          (event) =>
              event['kind'] == 'add' &&
              event['source_report_id'] == 'CHG0001' &&
              event['reason'] == 'supplement_updated',
        ),
      ),
    );
  });
}
