// D26: work_log begin은 lease 뒤에 keyed run id로 한다(B2 join).
// keyed begin이 거부되면 실행 고유 id로 대체하고 결과 코드에 남긴다.
// lease가 선점되어 있으면 실행 자체가 시작되지 않으므로 work_log 행이
// 조용히 사라지지 않는다.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/work_log.dart';

class _Gate implements CommunityGateCheck {
  @override
  Future<bool> requireFresh() async => true;
  @override
  String? get blockedState => null;
  @override
  void invalidate(String reason) {}
}

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'tok');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  final begins = <Map<String, dynamic>>[];
  // D26 fallback 시험용: 이 run_id의 다음 begin 1회를 거부한다.
  String? rejectOnceRunId;

  Map<String, Object?> ctx() => {
        'contributor_fingerprint': 'fp1',
        'connection_id': 'c1',
        'writer_epoch': 7,
        'dataset_key': 'd1',
        'consent_grant_id': 'g1',
        'policy_version': 'p1',
        'consent_text_sha256': 's1',
        'source_app': 'safetyreport-mobile',
        'source_mode': 'standalone',
      };

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'community_session_v1': jsonEncode({
        'v': 1,
        'access_token': 't',
        'refresh_token': 'r',
        'expires_at':
            (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
        'user_id': 'owner-1',
        'display_name': 't',
        'has_email': false,
        'connected_at': null,
        'state': 'active',
      }),
    });
    begins.clear();
    rejectOnceRunId = null;
    WorkLog.enabledForTest = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
      if (call.method == 'workLogBegin') {
        final args = Map<String, dynamic>.from(call.arguments as Map);
        if (rejectOnceRunId != null && args['run_id'] == rejectOnceRunId) {
          // native 활성 키 충돌 재현: keyed begin 1회 거부(행 없음).
          rejectOnceRunId = null;
          throw PlatformException(code: 'work_log_begin_rejected');
        }
        begins.add(args);
      }
      return null;
    });
    dir = await Directory.systemTemp.createTemp('v3-runid-');
    store = await CommunityStore.open(
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
    await store.setContext(ctx());
    await store.setMeta('local_dataset_id', 'local-1');
    CommunityUploader.stagingBranchForTest = true;
    addTearDown(() {
      CommunityUploader.stagingBranchForTest = null;
    });
    addTearDown(() {
      WorkLog.enabledForTest = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(WorkLog.channel, null);
    });
  });

  tearDown(() async {
    final path = store.path;
    await store.db.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  CommunityUploader uploader() => CommunityUploader(
        gate: _Gate(),
        tokens: _Tokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '2.7.0',
        httpClient: null,
        openStore: () async => store,
        random: Random(1),
      );

  test('D26: work_log begin uses the keyed run id (B2 join key)', () async {
    final keyed = await resolveUploadRunId(
        store: store, context: ctx(), owner: 'owner-1');
    final first = await uploader().requestCommunityUpload('manual');
    expect(first.result, 'cooldown');
    expect(first.runId, keyed);
    expect(first.errorCode, isNot(contains('work_log_run_id_fallback')));
    final second = await uploader().requestCommunityUpload('manual');
    expect(second.runId, keyed);
    // work_log 행도 같은 keyed id로 시작한다(lease 직렬화 뒤 순차 실행이라
    // native 활성 충돌이 나지 않는다).
    expect(begins, hasLength(2));
    expect(begins[0]['run_id'], keyed);
    expect(begins[1]['run_id'], keyed);
  });

  test('D26 fallback: keyed begin refused -> unique id + marker code',
      () async {
    final keyed = await resolveUploadRunId(
        store: store, context: ctx(), owner: 'owner-1');
    rejectOnceRunId = keyed;
    final result = await uploader().requestCommunityUpload('manual');
    expect(result.result, 'cooldown');
    expect(result.runId, keyed);
    // 대체 사실을 결과 코드에 남긴다(조용한 누락 금지). 기존 코드는 유지한다.
    expect(result.errorCode, contains('work_log_run_id_fallback'));
    // keyed 행은 시작되지 않았고, 실행 고유 id 행 1건만 있다.
    expect(begins, hasLength(1));
    expect(begins.single['run_id'], isNot(keyed));
  });

  test('pre-acquired lease blocks the run before any work_log row', () async {
    // 다른 isolate가 같은 keyed id의 lease를 쥐고 있는 상황 재현.
    final keyed = await resolveUploadRunId(
        store: store, context: ctx(), owner: 'owner-1');
    expect(
        await store.acquireLease(
            'upload', 'run:$keyed:recovery', const Duration(minutes: 5)),
        isTrue);
    final result = await uploader().requestCommunityUpload('recovery');
    expect(result.result, 'busy_other_run');
    // 진단 행이 조용히 사라지지 않는다: work_log begin 자체가 일어나지 않았다.
    expect(begins, isEmpty);
    expect(await store.db.query('upload_runs'), isEmpty);
  });
}
