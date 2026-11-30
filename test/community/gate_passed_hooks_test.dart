// F18: 게이트 전 BackgroundLoginCheck.schedule·drain 미호출, 통과 뒤 1회 호출.
//
// 위젯 테스트와 같은 프로세스에서 돌리면 LocalDbService 정적 캐시(_initFuture)가
// FakeAsync zone 에서 만들어져 영원히 대기하므로 별도 파일로 분리한다.
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/standalone_auth_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<ReportProvider> _providerWith(Map<String, Object> prefs) async {
  SharedPreferences.setMockInitialValues(prefs);
  final provider = ReportProvider();
  await provider.init();
  return provider;
}

/// 로컬 선택 기록 읽기가 실패하는 판정.
class _UnreadableSharing extends SharingStatusService {
  @override
  Future<bool> mayQueryServer() async => throw StateError('prefs broken');
}

void main() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  tearDown(() {
    ReportProvider.scheduleLoginCheckHook = null;
    ReportProvider.drainAndRefreshHook = null;
    ReportProvider.startWsServiceHook = null;
    StandaloneAuthService.stopKeepAlive();
  });

  test('F18: init calls no schedule/drain; onGatePassed calls them once',
      () async {
    var scheduleCalls = 0;
    var drainCalls = 0;
    var wsCalls = 0;
    ReportProvider.scheduleLoginCheckHook = () async {
      scheduleCalls++;
    };
    ReportProvider.drainAndRefreshHook = (_) async {
      drainCalls++;
    };
    ReportProvider.startWsServiceHook = () async {
      wsCalls++;
      return true;
    };
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    expect(scheduleCalls, 0);
    expect(drainCalls, 0);
    expect(wsCalls, 0);
    await provider.onGatePassed();
    expect(scheduleCalls, 1);
    expect(drainCalls, 1);
    await provider.onGatePassed();
    expect(scheduleCalls, 1, reason: '게이트 통과 훅은 1회만');
    expect(drainCalls, 1);
  });

  test('sharing readiness resumes the queue without restarting personal services', () async {
    SyncSharingStartupBlock? startup = SyncSharingStartupBlock.waiting;
    final original = SyncEngine.readSharingStartupBlock;
    SyncEngine.readSharingStartupBlock = () => startup;
    addTearDown(() => SyncEngine.readSharingStartupBlock = original);
    SharingScope.resetForTest();
    SharingScope.install(SharingStatusService());
    addTearDown(SharingScope.resetForTest);

    var schedules = 0;
    final captures = <PersonalOnlyCapture?>[];
    ReportProvider.scheduleLoginCheckHook = () async => schedules++;
    ReportProvider.drainAndRefreshHook = (capture) async => captures.add(capture);
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    await provider.onPersonalGatePassed();
    expect(captures.single?.reason, PersonalOnlyReason.sharingStartupWaiting);

    startup = null;
    await provider.onSharingStartupReady();
    await provider.onSharingStartupReady();
    expect(captures, hasLength(2));
    expect(captures.last, isNull);
    expect(schedules, 1);
  });

  test('F18: server mode starts WsService on gate pass, not before', () async {
    var wsCalls = 0;
    ReportProvider.startWsServiceHook = () async {
      wsCalls++;
      return true;
    };
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'server',
      AppPrefsKeys.baseUrl: 'http://127.0.0.1:9',
      AppPrefsKeys.apiKey: 'k',
    });
    expect(wsCalls, 0);
    await provider.onGatePassed();
    expect(wsCalls, 1);
  });

  test('M9: unselected phone registers no upload jobs', () async {
    // 변이 M9(onGatePassed의 isSharingActive 조건을 true로)를 죽인다.
    // 선택하지 않은 폰은 예약하지 않고 오히려 취소한다.
    var registerCalls = 0;
    var cancelCalls = 0;
    CommunityUploadHooks.registerBackgroundJobs = () async {
      registerCalls++;
    };
    CommunityUploadHooks.cancelBackgroundJobs = () async {
      cancelCalls++;
    };
    addTearDown(() {
      CommunityUploadHooks.registerBackgroundJobs = null;
      CommunityUploadHooks.cancelBackgroundJobs = null;
    });
    SharingScope.resetForTest();
    SharingScope.install(SharingStatusService());
    addTearDown(SharingScope.resetForTest);
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    await provider.onGatePassed();
    expect(registerCalls, 0, reason: '미선택 폰은 업로드 예약 0');
    expect(cancelCalls, 1);
  });

  test('P2-16: unreadable sharing record does not fail the personal start', () async {
    var registerCalls = 0;
    var cancelCalls = 0;
    CommunityUploadHooks.registerBackgroundJobs = () async {
      registerCalls++;
    };
    CommunityUploadHooks.cancelBackgroundJobs = () async {
      cancelCalls++;
    };
    addTearDown(() {
      CommunityUploadHooks.registerBackgroundJobs = null;
      CommunityUploadHooks.cancelBackgroundJobs = null;
    });
    SharingScope.resetForTest();
    SharingScope.install(_UnreadableSharing());
    addTearDown(SharingScope.resetForTest);
    // 개인 시작의 다른 단계(동기화 예약·대기열 처리)는 이 시험 밖이라 훅으로 둔다.
    ReportProvider.scheduleLoginCheckHook = () async {};
    ReportProvider.drainAndRefreshHook = (_) async {};
    final diagnostics = <String>[];
    RuntimeDiagnostics.sink = diagnostics.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    final provider = await _providerWith({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'user1',
    });
    await provider.onGatePassed();
    // (이 시험 환경은 개인 DB가 없어 목록 새로 고침이 따로 DB 오류를 남길 수 있다 —
    // 여기서 보는 것은 공유 판정 실패가 개인 시작 실패 안내로 번지지 않는 것이다.)
    expect(
      provider.errorMessage ?? '',
      isNot(contains('앱을 시작하지 못했어요')),
      reason: '공유 판정을 읽지 못한 것은 개인 시작 실패가 아니다',
    );
    expect(registerCalls, 0, reason: '모름이면 예약하지 않는다');
    expect(cancelCalls, 0, reason: '모름은 비활성이 아니라 취소도 하지 않는다');
    expect(
      diagnostics.where(
        (l) =>
            l.contains('"event":"channel"') && l.contains('"stage":"error"'),
      ),
      hasLength(1),
      reason: '원 오류는 진단에 남는다(삼키지 않는다)',
    );
  });
}
