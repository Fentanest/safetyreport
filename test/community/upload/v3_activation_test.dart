import '../sharing_fixture.dart';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';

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

// A1-2: v3로 결정된 실행은 실패해도 legacy(v2) 경로로 몰래 내려가지 않는다.
// stagingBranchForTest로 v3 분기를 강제하면 V3AppRuntime.open()이 테스트
// 환경(Play 무결성 번호 없음)에서 실패하고, 실행은 cooldown으로 끝나며
// legacy outbox와 legacy HTTP는 손대지 않는다.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  var legacyCalls = 0;

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('v3-nofallback-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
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
    legacyCalls = 0;
    CommunityUploader.stagingBranchForTest = true;
    addTearDown(() {
      CommunityUploader.stagingBranchForTest = null;
    });
  });

  tearDown(() async {
    final path = store.path;
    await store.db.close();
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  test('v3 decided never falls back to the legacy v2 lane', () async {
    final uploader = CommunityUploader(sharing: AllowedSharing(),
      gate: _Gate(),
      tokens: _Tokens(),
      appMode: () async => AppMode.standalone,
      supabaseUrl: 'https://example.supabase.co',
      publishableKey: 'k',
      clientVersion: '2.7.0',
      httpClient: MockClient((_) async {
        legacyCalls++;
        throw StateError('legacy lane must not run');
      }),
      openStore: () async => store,
      random: Random(1),
    );
    final result = await uploader.requestCommunityUpload('manual');
    // v3 분기가 attestation 설정 부족으로 실패하면 cooldown으로 끝난다.
    expect(result.result, 'cooldown');
    // legacy outbox에 손대지 않았고 legacy HTTP도 나가지 않았다.
    final outbox = await store.db.query('outbox');
    expect(outbox, isEmpty);
    expect(legacyCalls, 0);
  });
}
