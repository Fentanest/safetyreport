// Sol 4차 §20-5: capture 의도(retry) 파일을 쓰지 못하면 개인 DB 를 바꾸지 않는다.
// SyncEngine.captureAndSaveDetail 전체 경로를 실제 개인 DB(sqflite ffi)와 실제 community.db 로 실행한다.
// 양성 대조: 같은 입력에 쓸 수 있는 retry 파일을 주면 개인 DB·journal 에 저장된다.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Map<String, dynamic> _detail() {
  final cases =
      (jsonDecode(File('contracts/parser-vectors.json').readAsStringSync())
              as Map)['cases']
          as List;
  // 신호위반·별점 없음 → 사진·만족도 조회(네트워크) 경로에 들어가지 않는다.
  return Map<String, dynamic>.from((cases[1] as Map)['detail'] as Map);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    dir = Directory.systemTemp.createTempSync('sr_capture_intent_');
    await databaseFactory.setDatabasesPath(dir.path);
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/community.db.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setContext({
      'contributor_fingerprint': normalContributor(
        '33333333-3333-4333-8333-333333333333',
      ),
      'connection_id': '11111111-1111-4111-8111-111111111111',
      'writer_epoch': 3,
      'dataset_key': 'ds1',
      'consent_grant_id': '22222222-2222-4222-8222-222222222222',
      'policy_version': '2026-09-28.1',
      'consent_text_sha256': 'abc',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await store.setMeta('db_incarnation', 'capture-intent-db');
    await store.setMeta(
      localCaptureOriginMetaKey,
      jsonEncode({
        'owner_id': '33333333-3333-4333-8333-333333333333',
        'dataset_key': 'ds1',
        'contributor_fingerprint': normalContributor(
          '33333333-3333-4333-8333-333333333333',
        ),
        'grant_id': '22222222-2222-4222-8222-222222222222',
        'local_dataset_id': await store.localDatasetId(),
        'db_incarnation': 'capture-intent-db',
        'connection_id': '11111111-1111-4111-8111-111111111111',
        'writer_epoch': 3,
        'revocation_revision': 0,
      }),
    );
  });
  tearDown(() async {
    CommunityUploadHooks.wakeUpload = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    dir.deleteSync(recursive: true);
  });

  Future<SavedDetail> run(File retry, Map<String, dynamic> detail) async =>
      SyncEngine.captureAndSaveDetail(
        cNo: detail['C_NO'] as String,
        item: const {},
        detail: detail,
        envelope: {'result': detail},
        rawFileDir: dir,
        trigger: 'realtime',
        tracker: CaptureTracker(),
        communityStore: store,
        retryFile: retry,
        projectNamespace: projectNamespace('https://example.supabase.co'),
        localDraft: await LocalCaptureDraft.beforeFetch(
          sharing: SharingStatusService(
            store: store,
            serverCheck: () async =>
                throw StateError('capture cannot query server'),
          ),
          store: store,
          projectNamespace: projectNamespace('https://example.supabase.co'),
        ),
      );

  // capture 는 공유 대상 여부와 무관하게 모든 관측을 detail_status 에 기록한다(처리중은 journal 이벤트 없음).
  Future<int> capturedRows() async =>
      (await store.db.rawQuery(
            'SELECT count(*) AS n FROM detail_status',
          )).first['n']
          as int;

  test(
    'intent file cannot be written → CaptureStoreUnavailable, personal DB and community.db unchanged',
    () async {
      final detail = _detail();
      // 부모 경로가 일반 파일이라 retry 파일을 만들 수 없다.
      final blocker = File('${dir.path}/not-a-dir')..writeAsStringSync('x');
      final retry = File('${blocker.path}/community_capture_retry.json');
      await expectLater(
        run(retry, detail),
        throwsA(isA<CaptureStoreUnavailable>()),
      );
      expect(
        await LocalDbService.getReport(detail['C_NO'] as String),
        isNull,
        reason: '개인 저장 보류',
      );
      expect(await capturedRows(), 0, reason: 'capture 도 시작하지 않는다');
    },
  );

  test(
    'positive control: a writable intent file saves the same report and removes the intent',
    () async {
      final detail = _detail();
      final retry = File('${dir.path}/community_capture_retry.json');
      final saved = await run(retry, detail);
      expect(saved.saved.isNew, isTrue);
      expect(
        await LocalDbService.getReport(detail['C_NO'] as String),
        isNotNull,
      );
      expect(await capturedRows(), 1);
      expect(
        await CaptureRetryStore.captureRetryIds(retry),
        isEmpty,
        reason: '저장 성공 뒤 의도 제거',
      );
    },
  );

  test('업로더는 개인 저장 완료 표시 뒤에 깨운다', () async {
    final detail = Map<String, dynamic>.from(
      ((jsonDecode(File('contracts/parser-vectors.json').readAsStringSync())
                      as Map)['cases']
                  as List)
              .first['detail']
          as Map,
    )..['STSFDG_SCORE'] = 0;
    Future<String?>? stateAtWake;
    CommunityUploadHooks.wakeUpload = (_) {
      stateAtWake = store.db
          .rawQuery(
            'SELECT personal_save_state FROM source_journal ORDER BY source_revision DESC LIMIT 1',
          )
          .then((rows) => rows.first['personal_save_state'] as String?);
    };

    await run(File('${dir.path}/community_capture_retry.json'), detail);
    expect(stateAtWake, isNotNull);
    expect(await stateAtWake, 'saved');
  });

  test(
    'completed supplement moves both personal and community coordinates',
    () async {
      final cases =
          (jsonDecode(File('contracts/parser-vectors.json').readAsStringSync())
                  as Map)['cases']
              as List;
      final detail = Map<String, dynamic>.from(
        (cases.first as Map)['detail'] as Map,
      );
      detail['STSFDG_SCORE'] = 0; // 별점 추가 조회를 피한다.
      detail['C_A_W'] = '37.560123456789';
      detail['C_A_E'] = '126.830123456789';
      final retry = File('${dir.path}/community_capture_retry.json');
      await run(retry, detail);

      detail['SPLMNT_CMPTN_DT'] = '2026-09-02';
      detail['SPLMNT_CMPTN_YN'] = 'Y';
      detail['SPLMNT_RN_ADRES'] = '서울특별시 강서구 마곡중앙로 2';
      detail['SPLMNT_C_A_W'] = '37.56123456789';
      detail['SPLMNT_C_A_E'] = '126.83123456789';
      await run(retry, detail);

      final row = (await (await LocalDbService.db).query(
        'reports',
        where: 'ID = ?',
        whereArgs: [detail['C_NO']],
      )).single;
      expect(
        (row['위반장소'], row['위도'], row['경도']),
        ('서울특별시 강서구 마곡중앙로 2', 37.56123456789, 126.83123456789),
      );

      final journal = await store.db.query(
        'source_journal',
        orderBy: 'source_revision DESC',
      );
      expect(journal, hasLength(2));
      expect(journal.first['event_type'], 'completed_observation');
      final payload =
          jsonDecode(journal.first['payload_json'] as String) as Map;
      expect(payload['location'], {
        'lat': '37.56123456789',
        'lng': '126.83123456789',
        'source': 'geocode',
      });
    },
  );
}
