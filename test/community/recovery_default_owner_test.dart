// P1-3 변이 사살(호출부 기본 배선): 복구 confirm()을 주입 없이 호출했을 때
// 생산 기본값(CommunityAuthService.instance.sessionUserId)이 들어가
// ownerId가 서버 사용자 UUID가 된다. 세션 지문으로 되돌리면 떨어진다.
// NOTE: 이 파일은 통합 뒤 실행한다 — gate import 체인이 CONTROL/UPLOAD
// 소유의 옛 ConsentCatchup 참조 때문에 지금은 컴파일되지 않는다(상태 파일).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_recovery.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

class _Gate extends CommunityGate {
  _Gate() : super(config: testAuthConfig(), configStatus: () => 'ok');

  bool enter = true;

  @override
  bool get canEnter => enter;

  @override
  CommunityAccountStatus? get lastStatus =>
      CommunityAccountStatus.parse(statusJson());

  @override
  Future<bool> refreshAfterChange() async => true;

  @override
  void startPolling() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late _Gate gate;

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
    dir = await Directory.systemTemp.createTemp('scope-default-wiring-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    gate = _Gate();
    addTearDown(gate.dispose);
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  test('confirm without injection uses the server user id as owner', () async {
    final fingerprint =
        await CommunityAuthService.instance.sessionFingerprint();
    expect(fingerprint, isNotNull);
    expect(fingerprint, isNot('user-uuid-9'));

    ShareUploadScope? started;
    // sessionFingerprint/sessionOwnerId를 주입하지 않는다 — 생산 기본값 그대로.
    final outcome = await SharingRecovery.confirm(
      gate: gate,
      store: store,
      officialUsername: 'user1',
      starter: (scope, {required reason}) async {
        started = scope;
        return ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.collecting,
          checkedReports: 1,
          completedReports: 0,
          pendingReports: 1,
          collectionComplete: false,
          updatedAt: DateTime.utc(2026, 11, 14),
        );
      },
      localDatasetId: 'local-1',
      recordConsent: (_) async {},
    );
    expect(outcome, SharingRecoveryOutcome.started);
    expect(started, isNotNull);
    expect(started!.ownerId, 'user-uuid-9');
  });
}
