// FLOW 배선 시험: report_provider가 계정 변경에 넘기는 scopeReader 표현식
// (CommunityWiring.sharedScopeReaderFor + OWNER readLocal + 엄격 세션)이
// 호출부에서 판정까지 이어진다.
// - 조립 없으면 닫힘(거절) — 조용히 통과하지 않는다.
// - 읽기 실패는 unavailable(거절)이지 "연동 안 함"이 아니다.
// - 미연동 폰은 서버 접촉 없이 통과 판정, 연동 폰은 공유 조회 허가 판정.
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/auth/shared_scope_types.dart';
import 'package:safetyreport/community/auth/shared_scope_wiring.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// report_provider.dart가 넘기는 것과 같은 표현식.
SharedScopeReader wiredReader(CommunityStore store) =>
    CommunityWiring.sharedScopeReaderFor(
      store,
      readLocal: LocalDbService.readLocalSharedEvidence,
    );

Future<SharedLocalEvidence> healthyLocal() async =>
    const SharedLocalEvidence(
      memberId: '910001',
      ownerRevision: 'rev-1',
      databasePath: '/personal.db',
      databaseIdentity: 'file-1',
      configurationRevision: 1,
      personalChangeState: PersonalChangeState.none,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory dir;
  late CommunityStore store;
  var serverCalls = 0;

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('scope-wiring-flow-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    serverCalls = 0;
    SharingScope.resetForTest();
  });

  tearDown(() async {
    SharingScope.resetForTest();
    await CommunityStore.closeForTest('${dir.path}/community.db');
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  SharingStatusService service() => SharingStatusService(
    serverCheck: () async {
      serverCalls++;
      return SharingServerDecision.allowed;
    },
  );

  test('no assembly closes the change instead of passing silently', () {
    expect(() => wiredReader(store), throwsA(isA<AuthFenceWait>()));
  });

  test('unselected phone proceeds without server contact', () async {
    SharingScope.install(service());
    // 직접 확인된 로컬 주인 + 공유 미선택: 개인 변경으로 정상 진행한다.
    final restoreId = LocalDbService.currentKakaoId;
    LocalDbService.currentKakaoId = () async => '910001';
    addTearDown(() => LocalDbService.currentKakaoId = restoreId);
    await LocalDbService.db;
    await LocalDbService.setMeta('kakao_member_id', '910001');
    final assessed = await wiredReader(store).assess();
    expect(serverCalls, 0);
    // 미연동이면 absent 계열 — unavailable(거절)이 아니다.
    expect(assessed.kind, isNot(SharedScopeKind.unavailable));
  });

  test('unreadable local closes as unavailable, not absent', () async {
    SharingScope.install(service());
    final reader = CommunityWiring.sharedScopeReaderFor(
      store,
      readLocal: () => throw Exception('disk'),
    );
    expect((await reader.assess()).kind, SharedScopeKind.unavailable);
    expect(serverCalls, 0);
  });

  test('selected phone gets query permission', () async {
    SharingScope.install(service());
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final reader = CommunityWiring.sharedScopeReaderFor(
      store,
      readLocal: healthyLocal,
    );
    final assessed = await reader.assess();
    expect(assessed.mayQueryServer, isTrue);
    expect(assessed.kind, isNot(SharedScopeKind.unavailable));
    expect(serverCalls, 0, reason: '판정 자체는 서버에 묻지 않는다');
  });

  test('report_provider passes scopeReader into the account change', () {
    final src = File(
      'lib/providers/report_provider.dart',
    ).readAsStringSync();
    final at = src.indexOf('prepareOfficialAccountChange(');
    expect(at, greaterThanOrEqualTo(0));
    final call = src.substring(at, at + 1500);
    expect(call, contains('scopeReader:'));
    expect(call, contains('CommunityWiring.sharedScopeReaderFor'));
    expect(call, contains('LocalDbService.readLocalSharedEvidence'));
  });

}
