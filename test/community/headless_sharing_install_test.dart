import 'package:flutter_secure_storage/flutter_secure_storage.dart';
// worker isolate 진입용 공유 service 설치 단일 접점.
// 순서: mayQuery(로컬만) → 될 때만 headless gate 서버 판정 → 실제 service 설치.
// 미연동은 첫 단계에서 끝나 206 요청 0. 판정 실패·서버 장애는 비활성이 아니라
// failed로 구분한다. 개인 작업은 이것과 무관하다.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/gate_state.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'dart:io';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    SharingScope.resetForTest();
    dir = await Directory.systemTemp.createTemp('headless-sharing-');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  tearDown(() async {
    SharingScope.resetForTest();
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Future<CommunityStore> openStore() => CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
    path: '${dir.path}/community.db',
    factory: databaseFactoryFfi,
  );

  test('unselected phone ends at mayQuery with zero server checks', () async {
    var checks = 0;
    final store = await openStore();
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final outcome = await installSharingScopeForBackground(
      store: store,
      requireFreshSharing: () async {
        checks++;
        return const GateState(state: 'ok', canEnter: true);
      },
    );
    expect(outcome, HeadlessSharingOutcome.notSelected);
    expect(checks, 0, reason: '미연동 폰의 206 요청 0');
    expect(SharingScope.service, isNull);
  });

  test('selected phone with server allow installs the active service', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    var checks = 0;
    final store = await openStore();
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final outcome = await installSharingScopeForBackground(
      store: store,
      requireFreshSharing: () async {
        checks++;
        return const GateState(state: 'ok', canEnter: true);
      },
    );
    expect(outcome, HeadlessSharingOutcome.installedActive);
    expect(checks, 1);
    expect(SharingScope.service, isNotNull);
    expect(await SharingScope.service!.isSharingActive(), isTrue);
  });

  test('server denial installs the service as inactive, not unknown', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final store = await openStore();
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final outcome = await installSharingScopeForBackground(
      store: store,
      requireFreshSharing: () async =>
          const GateState(state: 'consent_required', canEnter: false),
    );
    expect(outcome, HeadlessSharingOutcome.installedInactive);
    expect(await SharingScope.service!.isSharingActive(), isFalse);
  });

  test('server failure at install is distinguished from inactive', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final store = await openStore();
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final outcome = await installSharingScopeForBackground(
      store: store,
      requireFreshSharing: () async => throw StateError('server down'),
    );
    expect(outcome, HeadlessSharingOutcome.failed);
    expect(SharingScope.service, isNull);
  });

  test('an inconclusive headless verdict leaves the scope uninstalled', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    final store = await openStore();
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final outcome = await installSharingScopeForBackground(
      store: store,
      requireFreshSharing: () async =>
          const GateState(state: 'cloud_unavailable', canEnter: false),
    );
    expect(outcome, HeadlessSharingOutcome.failed);
    expect(SharingScope.service, isNull);
  });

  test('installed service reports unknown, not denied, on server failure', () async {
    // D225: 모름과 비활성은 다르다. 서버 장애 뒤에도 check()는 unknown이다.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(AppPrefsKeys.sharingSelected, true);
    var calls = 0;
    final store = await openStore();
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/community.db'));
    final outcome = await installSharingScopeForBackground(
      store: store,
      requireFreshSharing: () async {
        calls++;
        if (calls == 1) {
          return const GateState(state: 'ok', canEnter: true);
        }
        throw StateError('server down');
      },
    );
    expect(outcome, HeadlessSharingOutcome.installedActive);
    // 설치 직후 첫 확인은 설치 판정 그대로다.
    expect((await SharingScope.service!.check()).server, SharingServerDecision.allowed);
    // 그 뒤 서버 장애: unknown이지 denied가 아니다. 전송 허가는 닫힌다.
    final status = await SharingScope.service!.check();
    expect(status.server, SharingServerDecision.unknown);
    expect(status.isSharingActive, isFalse);
  });
}
