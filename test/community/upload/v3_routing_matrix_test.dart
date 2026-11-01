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
    store = await CommunityStore.open(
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

  CommunityUploader uploader() => CommunityUploader(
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

  test('미활성 scope + [2]는 v2를 유지한다 (활성화 없음)', () async {
    fetchScript.addAll([
      {
        'ingest': {
          'contracts': [2]
        }
      },
    ]);
    final r = await uploader().requestCommunityUpload('manual');
    // v3 lane 진입 코드가 아니면 legacy lane이다.
    expect(r.result, isNot('cooldown'));
    expect(await store.meta('v3_activation:owner-1/d1'), isNull);
  });

  test('활성 scope + [2]는 v3에 남는다 (legacy 0·봉인 유지)', () async {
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
    final before = await store.db.query('outbox');
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, 'cooldown');
    expect(r.errorCode, 'attestation_configuration_error');
    expect(legacyCalls, 0);
    expect(jsonEncode(await store.db.query('outbox')), jsonEncode(before));
  });

  test('활성 scope + 광고 없음은 capability_unavailable (legacy 0)', () async {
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
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.result, 'cooldown');
    expect(r.errorCode, 'capability_unavailable');
    expect(legacyCalls, 0);
  });

  test('활성 scope + 형식 오류는 capability_unavailable (M1b 오형식 경계)',
      () async {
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
    for (var i = 0; i < 3; i++) {
      final r = await uploader().requestCommunityUpload('manual');
      expect(r.result, 'cooldown', reason: 'malformed #$i');
      expect(r.errorCode, 'capability_unavailable', reason: 'malformed #$i');
    }
    expect(legacyCalls, 0);
  });

  test('활성 scope + [1]은 capability_unavailable (legacy 0)', () async {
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
    final r = await uploader().requestCommunityUpload('manual');
    expect(r.errorCode, 'capability_unavailable');
    expect(legacyCalls, 0);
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
