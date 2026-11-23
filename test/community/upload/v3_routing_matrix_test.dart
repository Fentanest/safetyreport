import '../sharing_fixture.dart';
// M1b/V2-B1 라우팅 매트릭스: 정식에서 v3 활성 이력이 없는 scope만 [2]에서 v2 유지.
// 활성 scope는 [2]/광고 없음에서 v3 중단·재시도, legacy 0·봉인 불변. staging은 D24 고정 v3.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
  var legacyCalls = 0;
  final fetchScript = <Map<String, Object?>?>[];
  var fetchCalls = 0;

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
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(WorkLog.channel, (_) async => null);
    dir = await Directory.systemTemp.createTemp('v3-routing-matrix-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
        path: '${dir.path}/community.db', factory: databaseFactoryFfi);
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
    await store.setMeta('local_dataset_id', 'local-1');
    legacyCalls = 0;
    fetchCalls = 0;
    fetchScript.clear();
    CommunityUploader.stagingBranchForTest = null;
    CommunityUploader.fetchV3AdvertisementForTest = (_) async {
      fetchCalls++;
      return fetchScript.removeAt(0);
    };
    addTearDown(() {
      CommunityUploader.stagingBranchForTest = null;
      CommunityUploader.fetchV3AdvertisementForTest = null;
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
        httpClient: MockClient((_) async {
          legacyCalls++;
          return http.Response('{}', 500);
        }),
        openStore: () async => store,
        random: Random(1),
      );

  // P3-A: 각 분기에 적재된 legacy 행을 깔고 행·상태·오류코드 불변 + HTTP 횟수를
  // 직접 연결한다. namespace·귀속은 실제 전송 조건을 갖춘 값으로 둔다.
  // - 미활성 v2 분기: 적재행이 legacy HTTP로 전송된다 (라우팅 증명).
  // - 활성 v3 유지 분기: 적재행 불변 + legacy HTTP 0 (봉인).
  Future<void> seedLegacy(int n) async {
    final ns = projectNamespace('https://example.supabase.co');
    for (var i = 0; i < n; i++) {
      final id = 'legacy-$i';
      await store.db.insert('source_journal', {
        'event_id': id,
        'project_namespace': ns,
        'local_dataset_id': 'local-1',
        'dataset_key': 'd1',
        'source_report_id': 'r-$id',
        'source_revision': i + 1,
        'event_type': 'completed_observation',
        'captured_at': '2026-10-20T00:00:00Z',
        'capture_trigger': 'manual',
        'schema_version': 1,
        'parser_version': 'v1',
        'payload_json': '{}',
        'payload_sha256': 'x',
        'eligible': 1,
        'contributor_fingerprint': 'fp1',
        'connection_id': 'c1',
        'writer_epoch': 7,
        'consent_grant_id': 'g1',
      });
      await store.db.insert('outbox', {
        'event_id': id,
        'state': 'pending',
        'next_retry_at': '2026-01-01T00:00:00Z',
        'enqueued_trigger': 'manual',
        'enqueued_at': '2026-10-20T00:00:00Z',
      });
    }
  }

  Future<List<Map<String, Object?>>> outboxSnapshot() =>
      store.db.query('outbox', orderBy: 'event_id');

  test('미활성 scope + [2]는 v2를 유지한다 (활성화 없음)', () async {
    await seedLegacy(2);
    final callsBefore = legacyCalls;
    fetchScript.addAll([
      {
        'ingest': {
          'contracts': [2]
        }
      },
    ]);
    final r = await uploader().requestCommunityUpload('manual');
    // v2 lane 유지: v3 활성화 없음 + legacy HTTP 시도 있음 (v3 분기는 legacy 0).
    // legacy mock이 500을 돌려주므로 결과는 legacy 경로의 cooldown이다.
    expect(await store.meta('v3_activation:owner-1/d1'), isNull);
    expect(legacyCalls, greaterThan(callsBefore),
        reason: 'inactive scope sends stocked rows via legacy');
    expect(r.errorCode, isNot('attestation_configuration_error'));
    expect(r.errorCode, isNot('capability_unavailable'));
  });

  test('활성 scope + [2]는 v3에 남는다 (legacy 0·봉인 유지)', () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {
        'ingest': {
          'contracts': [3]
        }
      },
      {
        'ingest': {
          'contracts': [2]
        }
      },
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    expect(await store.meta('v3_activation:owner-1/d1'), isNotNull);
    final before = await outboxSnapshot();
    final callsBefore = legacyCalls;
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, 'cooldown');
    expect(r.errorCode, 'attestation_configuration_error');
    expect(legacyCalls, callsBefore, reason: 'v3 retained: no legacy HTTP');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before));
  });

  test('활성 scope + 광고 없음은 capability_unavailable (legacy 0)', () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {
        'ingest': {
          'contracts': [3]
        }
      },
      null,
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    final before = await outboxSnapshot();
    final callsBefore = legacyCalls;
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, 'cooldown');
    expect(r.errorCode, 'capability_unavailable');
    expect(legacyCalls, callsBefore, reason: 'retry, not legacy');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before));
  });

  test('활성 scope + 형식 오류는 capability_unavailable (M1b 오형식 경계)',
      () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {
        'ingest': {
          'contracts': [3]
        }
      },
      {
        'ingest': {
          'contracts': ['3']
        }
      },
      {
        'ingest': {'contracts': 'not-a-list'}
      },
      {'no-ingest': true},
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    final before = await outboxSnapshot();
    final callsBefore = legacyCalls;
    for (var i = 0; i < 3; i++) {
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'cooldown', reason: 'malformed #$i');
      expect(r.errorCode, 'capability_unavailable', reason: 'malformed #$i');
    }
    expect(legacyCalls, callsBefore, reason: 'malformed: retry, not legacy');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before));
  });

  test('활성 scope + [1]은 capability_unavailable (legacy 0)', () async {
    await seedLegacy(2);
    fetchScript.addAll([
      {
        'ingest': {
          'contracts': [3]
        }
      },
      {
        'ingest': {
          'contracts': [1]
        }
      },
    ]);
    expect((await uploader().requestCommunityUpload('manual')).result,
        'cooldown');
    final before = await outboxSnapshot();
    final callsBefore = legacyCalls;
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.errorCode, 'capability_unavailable');
    expect(legacyCalls, callsBefore, reason: 'auth-fallback: retry, not legacy');
    expect(jsonEncode(await outboxSnapshot()), jsonEncode(before));
  });

  test('staging 분기는 광고와 무관하게 v3다 (D24)', () async {
    CommunityUploader.stagingBranchForTest = true;
    CommunityUploader.fetchV3AdvertisementForTest = (_) async {
      fetchCalls++;
      throw StateError('must not fetch in staging');
    };
    final r = await uploader().requestCommunityUpload('manual');
    // staging v3 lane 진입: attestation 설정 부재로 cooldown에서 멈춘다.
    expect(r.result, 'cooldown');
    expect(fetchCalls, 0);
  });
}
