// 세션 없는 폰의 공식 계정 변경이 206 없이 끝까지 되는지 검증한다.
//
// 게이트는 로컬 주인(직접 번호 + DB 표식)으로 판정하고, run()의 나머지 단계는
// 206 세션·원격 해제 없이 로컬로 완결된다. 이 파일에서는 206 세션을 만들지
// 않고(HTTP도 차단), 공유 의무도 주지 않는다.
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart' show FakeDirectKakaoBackend;

/// 이 파일 안의 직접 HTTP는 전부 막는다. 206 요청 0의 guard.
class _DenyHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('blocked: no network in local change test');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final realKakao = LocalDbService.currentKakaoId;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = Directory.systemTemp.createTempSync('sr_local_change_test_');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    HttpOverrides.global = null;
    HttpOverrides.global = _DenyHttp();
    LocalDbService.currentKakaoId = () async => '910001';
    await LocalDbService.closeDb();
    await deleteDatabase(await LocalDbService.getDbPath());
  });

  tearDown(() async {
    LocalDbService.accountChangeHeartbeatInterval = const Duration(minutes: 1);
    LocalDbService.currentKakaoId = realKakao;
    await LocalDbService.closeDb();
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    dir.deleteSync(recursive: true);
  });

  test('세션 없는 폰의 계정 변경이 로컬로 완결되고 206 요청 0', () async {
    await HttpOverrides.runZoned(() async {
      final done = await LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-local',
      );
      // 초기화 동기화만 하고 끝나는 변경이라 재시작 요청은 없다.
      expect(done, isFalse);
      expect(await LocalDbService.dbOwner(), '910001');
    }, createHttpClient: (_) => throw const SocketException('blocked'));
    // native 설치가 돌지 않았다(공유 세션 전환 없음).
    expect(AuthCommitFenceBindings.sessionTransitions, isNull);
  });

  test('세션 없는 폰에서 주인 표식이 다르면 거절하고 바꾸지 않는다', () async {
    await (await LocalDbService.db).insert('sync_meta', {
      'key': LocalDbService.kakaoMemberMetaKey,
      'value': '910002',
    });
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-local',
      ),
      throwsA(isA<ForeignDatabaseException>()),
    );
    expect(await LocalDbService.dbOwner(), '910002');
  });

  test('도중에 세션이 생기면 경로가 바뀌므로 버린다', () async {
    var calls = 0;
    final realIdentity = LocalDbService.accountChangeIdentity;
    addTearDown(() => LocalDbService.accountChangeIdentity = realIdentity);
    LocalDbService.accountChangeIdentity = () async {
      calls++;
      if (calls == 1) return null;
      return (
        kakaoId: '910001',
        fingerprint: 'appeared',
        connectedAt: 'appeared',
      );
    };
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-local',
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  });

  test('도중에 세션이 사라지면 경로가 바뀌므로 버린다', () async {
    const session = (
      kakaoId: '910001',
      fingerprint: 'present',
      connectedAt: 'present',
    );
    var calls = 0;
    final realIdentity = LocalDbService.accountChangeIdentity;
    addTearDown(() => LocalDbService.accountChangeIdentity = realIdentity);
    LocalDbService.accountChangeIdentity = () async =>
        ++calls <= 1 ? session : null;
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-local',
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  });

  test('도중에 A→B→A로 다녀와도 버린다(스냅샷 순번)', () async {
    // 읽기 경계를 넘나들며 값이 바뀌는 상황을 스텁 안에서 직접 만든다.
    // 게이트 호출(1회차) 뒤, refresh 확인 때 A→B→A 전체를 수행한다.
    var kakao = '910001';
    LocalDbService.currentKakaoId = () async => kakao;
    addTearDown(() => LocalDbService.currentKakaoId = realKakao);
    final probe = File('${dir.path}/probe.db');
    await probe.writeAsString('probe');
    var reads = 0;
    final realIdentity = LocalDbService.accountChangeIdentity;
    addTearDown(() => LocalDbService.accountChangeIdentity = realIdentity);
    LocalDbService.accountChangeIdentity = () async {
      if (++reads == 2) {
        kakao = '910002';
        await DirectKakaoOwner(
          backend: FakeDirectKakaoBackend(memberId: 910002),
          nativeAppKey: 'test-key',
        ).verifyForImport(
          purpose: ImportPurpose.serverImport,
          sourcePath: probe.path,
        );
        kakao = '910001';
      }
      return null;
    };
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(
        resetRequired: false,
        targetUsername: 'account-local',
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  });
}
