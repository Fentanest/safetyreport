// hotfix-2.7.6 의 '연결 끊기 실패 시 상태 보존' 시나리오를 폐기된 initial_official_binding
// 표시(marker) 설계 없이 현재 dev 계약으로 고정한다.
// KakaoLogout.run 은 자료를 지운 뒤(또는 지우지 않는 로그아웃에서) 세션 연결을 끊는다.
// 연결 끊기가 실패하면 다시 시도할 수 있어야 하고, 그 사이 개인 자료·주인·로그인 상태를
// 잃거나 다른 계정 자료로 바꿔 읽어서는 안 된다.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/kakao_logout.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';
import '../support/kakao_owner.dart';

class _FlakyDisconnectAuth extends StubAuthService {
  bool fail = true;
  int disconnects = 0;

  @override
  Future<CommunityDisconnectResult> disconnect() async {
    disconnects++;
    if (fail) throw StateError('synthetic disconnect interruption');
    return super.disconnect();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();

  test(
    'a failed disconnect keeps the session, data and owner, and a retry completes the logout',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      SharedPreferences.setMockInitialValues({});
      setUpSecureStorage();
      final dir = await Directory.systemTemp.createTemp('logout-disconnect-');
      await databaseFactory.setDatabasesPath(dir.path);
      final auth = _FlakyDisconnectAuth()
        ..setPhase(CommunityAccountPhase.connected);
      try {
        final personal = await LocalDbService.db;
        await stampOwner(personal);
        await personal.insert('reports', {'ID': 'synthetic-keep'});

        final failed = await KakaoLogout.run(
          gate: null,
          auth: auth,
          wipes: false,
        );
        expect(failed, contains('카카오 로그인 정보를 지우지 못했어요'));
        expect(auth.disconnects, 1);
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        expect(await personal.query('reports'), hasLength(1));
        expect(await LocalDbService.dbOwner(), testKakaoId);

        auth.fail = false;
        expect(
          await KakaoLogout.run(gate: null, auth: auth, wipes: false),
          isNull,
        );
        expect(auth.disconnects, 2);
        expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
        expect(await personal.query('reports'), hasLength(1));
        expect(await LocalDbService.dbOwner(), testKakaoId);
      } finally {
        await LocalDbService.closeDb();
        await dir.delete(recursive: true);
      }
    },
  );
}
