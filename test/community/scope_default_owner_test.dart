// P1-3 변이 사살(실행 가능 부분): 실제 세션 값으로 owner가 서버 사용자 UUID이고
// 지문이 아님을 단언한다. 호출부 기본 배선(confirm의 주입 없음 경로)은
// recovery_default_owner_test.dart가 맡는다(통합 뒤 실행).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': 'user-uuid-9',
        'login_instance': 'login-9',
        'access_token': 'synthetic',
        'refresh_token': 'synthetic',
        'expires_at': 9999999999,
        'connected_at': '2026-11-14T00:00:00Z',
      }),
    });
    dir = await Directory.systemTemp.createTemp('scope-default-');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('real session values: owner is the server user id, not the fingerprint', () async {
    final auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: const FlutterSecureStorage(),
    );
    final fingerprint = await auth.sessionFingerprint();
    expect(fingerprint, isNotNull);
    expect(fingerprint, isNot('user-uuid-9'));
    final store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final scope = await buildShareUploadScope(
      store: store,
      projectNamespace: 'ns-test',
      sessionOwnerId: () => auth.sessionUserId(),
      datasetKey: 'dataset-1',
      consentGrantId: () => 'grant-1',
      localDatasetId: 'local-1',
    );
    expect(scope, isNotNull);
    expect(scope!.ownerId, 'user-uuid-9');
  });
}
