// 세션 없는 폰의 공식 계정 변경이 206 없이 끝까지 되는지 검증한다 (D213).
//
// 게이트는 로컬 주인(직접 번호 + DB 표식)으로 판정하고, 실행 모드는 주입된
// SharedScopeReader 판정이 정한다. run()의 나머지 단계는 206 세션·원격 해제
// 없이 로컬 revocation 뒤 완결된다. 이 파일에서는 206 세션을 만들지 않고
// (HTTP도 차단), 커뮤니티 잔재도 주지 않으므로 provenAbsent가 나온다.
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

import '../support/kakao_owner.dart';

import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import '../support/scope_reader_fake.dart';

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
    // 커뮤니티 잔재(이전 시험의 fence 기록)를 치워 시험마다 격리한다.
    final community = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    try {
      await community.db.execute('DROP TABLE IF EXISTS auth_authority');
      await community.db.delete(
        'meta',
        where: 'key = ?',
        whereArgs: const [sharedScopeChangeRecordKey],
      );
    } finally {
      await CommunityStore.closeForTest(community.path);
    }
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
      final done = await LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
        scopeReader: fakeScopeReader(),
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
      LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
        scopeReader: fakeScopeReader(),
      ),
      throwsA(isA<ForeignDatabaseException>()),
    );
    expect(await LocalDbService.dbOwner(), '910002');
  });

  test('도중에 세션이 생기면 경로가 바뀌므로 버린다', () async {
    // 게이트 판정 때는 세션 없음, 그 다음 판정부터 다른 주인의 usable 세션이
    // 보인다. 판정 종류가 바뀌었으므로 버린다. assess()가 판정마다 내부를 두 번
    // 읽으므로 쌍 단위로 같은 값을 낸다(다르면 그 자체로 source_changed다).
    final sessions = FakeStrictSessionReader();
    var calls = 0;
    sessions.handler = () async {
      calls++;
      if (calls <= 2) {
        return SharedSessionInspection(
          kind: SharedSessionKind.absent,
          sourceStamp: 'appear-before',
        );
      }
      return usableInspection(
        sourceStamp: 'appear-after',
        ownerId: 'legacy-user',
        loginInstance: 'legacy-instance',
        kakaoMemberId: '910002',
      );
    };
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
        scopeReader: fakeScopeReader(sessions: sessions),
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  });

  test('도중에 세션이 사라지면 경로가 바뀌므로 버린다', () async {
    // 게이트 판정 때는 usable 세션이 있다가 없어진다. 종류가 바뀌었으므로 버린다.
    // assess()가 판정마다 내부를 두 번 읽으므로 쌍 단위로 같은 값을 낸다.
    final sessions = FakeStrictSessionReader();
    var calls = 0;
    sessions.handler = () async {
      calls++;
      if (calls <= 2) {
        return usableInspection(
          sourceStamp: 'disappear-before',
          ownerId: '910001',
          loginInstance: 'local-instance',
        );
      }
      return SharedSessionInspection(
        kind: SharedSessionKind.absent,
        sourceStamp: 'disappear-after',
      );
    };
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
        scopeReader: fakeScopeReader(sessions: sessions),
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  });

  test('도중에 A→B→A로 다녀와도 버린다(스냅샷 순번)', () async {
    // 읽기 경계를 넘나들며 값이 바뀌는 상황을 스텁 안에서 직접 만든다.
    // 게이트 스냅샷(A) 뒤, 판정 readLocal 때 B로 재검증(순번 증가)하고 A로
    // 돌아온다. 번호는 같아도 순번이 달라졌으므로 refresh가 버린다.
    var kakao = '910001';
    var reads = 0;
    LocalDbService.currentKakaoId = () async {
      if (++reads == 2) {
        kakao = '910002';
        final backend = FakeDirectKakaoBackend(memberId: 910002);
        final owner = DirectKakaoOwner(
          backend: backend,
          nativeAppKey: 'test-key',
        );
        for (final member in [910002, 910001]) {
          backend.memberId = member;
          final candidate = await owner.verify(
            interaction: acceptTestOwner,
            current: () => true,
          ) as LocalOwnerVerified;
          expect(
            await owner.accept(candidate, current: () async => true),
            isTrue,
          );
        }
        kakao = '910001';
      }
      return kakao;
    };
    addTearDown(() => LocalDbService.currentKakaoId = realKakao);
    await expectLater(
      LocalDbService.prepareOfficialAccountChange(scopeRoot: '${dir.path}/scope', 
        resetRequired: false,
        targetUsername: 'account-local',
        scopeReader: fakeScopeReader(),
      ),
      throwsA(isA<AccountChangeFailure>()),
    );
    expect(await LocalDbService.dbOwner(), isNull);
  });
}
