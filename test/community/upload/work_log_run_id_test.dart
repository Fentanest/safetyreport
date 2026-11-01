// P1-2: 한 업로드 실행의 work_log 행·uploader run이 같은 keyed run_id를 갖는다.
// (envelope 쪽은 V3Upload이 받은 runId를 그대로 싣는다 — upload_test 참조.)
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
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

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    begins.clear();
    WorkLog.enabledForTest = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
      if (call.method == 'workLogBegin') {
        begins.add(Map<String, dynamic>.from(call.arguments as Map));
      }
      return null;
    });
    dir = await Directory.systemTemp.createTemp('v3-runid-');
    store = await CommunityStore.open(
        path: '${dir.path}/community.db',
        factory: databaseFactoryFfi);
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': 'd1',
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    CommunityUploader.stagingBranchForTest = true;
    addTearDown(() {
      CommunityUploader.stagingBranchForTest = null;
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

  test('work_log row and uploader run share one run id', () async {
    final uploader = CommunityUploader(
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
    // v3 lane은 테스트 환경에서 attestation 설정 없이 실패한다.
    // 그래도 work_log 시작과 run 기록은 같은 run_id를 써야 한다.
    final result = await uploader.requestCommunityUpload('manual');
    expect(result.result, 'cooldown');
    expect(begins, hasLength(1));
    final loggedId = begins.single['run_id'] as String?;
    expect(loggedId, isNotNull);
    // uploader run id와 work_log 행이 같은 keyed run_id다.
    expect(result.runId, loggedId);
    expect(
      RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$')
          .hasMatch(result.runId),
      isTrue,
    );
    // work_log category는 업로드 실행이다.
    expect(begins.single['category'], 'upload');
  });
}
