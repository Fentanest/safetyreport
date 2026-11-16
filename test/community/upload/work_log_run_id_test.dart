import '../sharing_fixture.dart';
// D26수정: work_log run_id는 실행마다 고유 id다(native recover가 keyed 재사용의
// interrupted를 소실시키므로). uploader run·envelope는 keyed run id를 유지한다.
// lease가 선점되어 있으면 실행 자체가 시작되지 않으므로 work_log 행이 조용히
// 사라지지 않는다.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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
    SharedPreferences.setMockInitialValues({'secureStorageV11Initialized': true});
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
    WorkLog.enabledForTest = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (call) async {
      if (call.method == 'workLogBegin') {
        begins.add(Map<String, dynamic>.from(call.arguments as Map));
        final n = begins.length;
        return {
          'execution_id': '11111111-1111-4111-8111-111111111111:$n',
          'wire_run_id': '00000000-0000-4000-8000-${n.toString().padLeft(12, '0')}',
          'correlation_run_id': null,
          'stream_epoch': '22222222-2222-4222-8222-222222222222',
          'start_seq': n,
        };
      }
      return null;
    });
    dir = await Directory.systemTemp.createTemp('v3-runid-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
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

  CommunityUploader uploader() => CommunityUploader(sharing: AllowedSharing(),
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

  test('uploader run stays keyed; M4c begins a keyed work_log after preflight',
      () async {
    final keyed = await resolveUploadRunId(
        store: store, context: ctx(), owner: 'owner-1');
    final first = await uploader().requestCommunityUpload('manual');
    expect(first.result, 'cooldown');
    expect(first.runId, keyed);
    final second = await uploader().requestCommunityUpload('manual');
    expect(second.runId, keyed);
    // 실행마다 preflight(상관 없음) + keyed(K) 두 handle. 둘 다 v2 API.
    expect(begins, hasLength(4));
    expect(begins.every((b) => b['local_api_version'] == 2), isTrue);
    expect([for (final b in begins) b['correlation_run_id']],
        [null, keyed, null, keyed]);
    expect(begins.any((b) => b.containsKey('run_id')), isFalse);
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
