// 서버↔모바일 DB 왕복 하네스 (PROJECT_RULES §3-1). 서버 레포 scripts/dev/db_roundtrip_check.py 가 환경변수로 호출한다.
// 환경변수가 없으면 건너뛴다(일반 flutter test 에는 영향 없음).
//   SR_RT_MODE=import  SR_RT_SERVER_DB=<서버 DB>  SR_RT_MOBILE_OUT=<가져온 모바일 DB 저장 경로>
//   SR_RT_KAKAO_ID=<로그인한 것으로 둘 카카오 회원번호> — 가져오기는 주인이 같은 DB 만 받는다(2026-09-27).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';

void main() {
  final env = Platform.environment;
  final mode = env['SR_RT_MODE'];
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'server db -> mobile import (roundtrip harness)',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      final dir = Directory.systemTemp.createTempSync('sr_roundtrip_');
      await databaseFactory.setDatabasesPath(dir.path);
      SharedPreferences.setMockInitialValues({});
      final kakaoId = env['SR_RT_KAKAO_ID'];
      LocalDbService.currentKakaoId = () async => kakaoId;
      await noteFreshVerifyForTest(kakaoId ?? testKakaoId);

      try {
        final imported = await importFreshDb(
          env['SR_RT_SERVER_DB']!,
          kakaoId ?? testKakaoId,
        );
        expect(imported, greaterThan(0));
        await LocalDbService.closeDb();
        File(
          '${dir.path}/standalone_reports.db',
        ).copySync(env['SR_RT_MOBILE_OUT']!);
      } finally {
        // 운영 사본으로 돌릴 때도 있으므로 임시 DB 를 남기지 않는다(결정 D-8: 로컬 임시 폴더에서만, 끝나면 삭제).
        await LocalDbService.closeDb();
        dir.deleteSync(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 30)),
    skip: mode == 'import'
        ? false
        : 'roundtrip harness: SR_RT_MODE=import 일 때만 실행',
  );
}
