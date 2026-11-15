// 검수 3회차 P2: 앱 시작 때 공용 저장소(community.db)를 열지 못해도 앱 안에서 회복한다.
// 시작과 회복은 같은 조립 함수(CommunityAssembly)를 쓴다. 실제 저장소(ffi)·실제 게이트로 본다.
// - 시작 실패 → 회복: 게이트에 저장소가 붙고, 공유 판정이 설치되고, 공유 작업 시작이 1회.
// - 계속 실패: 회복하지 못했다는 typed 결과, 원래 오류 종류 진단, 아무것도 설치하지 않음.
// - 동시에 두 번: 진행 중 회복을 함께 기다려 열기·조립·작업 시작이 1회.
// - 다른 저장소가 붙은 게이트: 덮어 조립하지 않고 typed 결과로 드러낸다.
// - 중간 단계가 던지면(검수 4회차 P2): 예외가 호출자에게 가고, 다음 회복이 남은 단계를 이어
//   끝낸다(같은 저장소가 붙은 게이트는 모순이 아니다).
// - 붙인 뒤 확인은 진행 중 확인(저장소 없이 시작)에 합류하지 않는 새 확인이고, 업로드 일시정지
//   기록과 서버 대기 알림도 회복이 다시 잇는다(검수 4회차 P3).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_assembly.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/community/upload_hooks.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 실제 게이트(저장소 없이 시작), 서버 확인만 대신한다.
class _Gate extends CommunityGate {
  _Gate({super.store}) : super(configStatus: () => 'ok');
  int refreshes = 0;

  /// 다음 확인을 한 번 실패시킨다(붙인 뒤 확인이 던지는 경우).
  bool failNextRefresh = false;

  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
    if (failNextRefresh) {
      failNextRefresh = false;
      throw StateError('gate check broke');
    }
    return const GateState(state: 'ok', canEnter: true);
  }

  @override
  void startPolling() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late List<String> lines;
  late String storePath;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('assembly-recovery-');
    await databaseFactory.setDatabasesPath(dir.path);
    storePath = '${dir.path}/$communityStoreFileName';
    lines = [];
    RuntimeDiagnostics.sink = lines.add;
    SharingScope.resetForTest();
    CommunityAssembly.resetForTest();
    CloudAvailability.shared = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (call) async => null,
        );
  });

  tearDown(() async {
    // 조립(wire)이 띄운 백그라운드 확인이 끝난 뒤에 판정 연결을 푼다.
    await pumpEventQueue();
    RuntimeDiagnostics.sink = null;
    RawBackfillRuntime.stop();
    CommunityUploadController.instance.stop();
    AuthControlSharing.unbind();
    SharingScope.resetForTest();
    CloudAvailability.shared = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    try {
      await CommunityStore.closeForTest(storePath);
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Iterable<String> errorsWithCode(String code) => lines.where(
    (l) => l.contains('"stage":"error"') && l.contains('"code":"$code"'),
  );

  Future<CommunityStore> broken() async =>
      throw const FileSystemException('disk fixture');

  test('start-up open failure recovers in the app: store attached, judge '
      'installed, sharing work started once', () async {
    // 시작: 열기 실패 → null, 원래 오류 종류 진단, 시작 실패 표시.
    expect(await CommunityAssembly.openStore(open: broken), isNull);
    expect(errorsWithCode('community_db_open_failed'), hasLength(1));
    final prefs = await SharedPreferences.getInstance();
    await Future<void>.delayed(Duration.zero);
    expect(
      prefs.getString(CommunityAssembly.bootstrapFailureKey),
      'community_db_open_failed',
    );
    final gate = _Gate();
    addTearDown(gate.dispose);
    expect(gate.hasStore, isFalse);
    expect(SharingScope.service, isNull);

    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
    );
    expect(result, isA<CommunityRecovered>());
    expect(gate.hasStore, isTrue, reason: '게이트에 저장소가 붙었다');
    expect(gate.refreshes, 1, reason: '붙인 뒤 조용히 다시 확인한다');
    expect(SharingScope.service, isNotNull, reason: '공유 판정이 설치됐다');
    expect(CloudAvailability.shared, isNotNull);
    expect(works, 1, reason: '공유 작업 시작 1회');
    await Future<void>.delayed(Duration.zero);
    expect(prefs.getString(CommunityAssembly.bootstrapFailureKey), isNull);

    // 이미 회복됐으면 다시 조립하지 않는다.
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      isA<CommunityRecovered>(),
    );
    expect(works, 1);
    // 두 번째 붙이기는 조용히 넘어가지 않고 typed 결과로 드러난다.
    expect(
      await gate.attachStore(await CommunityStore.open()),
      GateStoreAttach.sameStore,
    );
    final other = await CommunityStore.open(path: '${dir.path}/other.db');
    addTearDown(() => CommunityStore.closeForTest('${dir.path}/other.db'));
    expect(await gate.attachStore(other), GateStoreAttach.otherStore);
  });

  test('a store that still cannot be opened returns a typed result and '
      'records the original error kind; nothing is installed', () async {
    final gate = _Gate();
    addTearDown(gate.dispose);
    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: broken,
    );
    expect(result, isA<CommunityStoreStillUnavailable>());
    final failed = errorsWithCode('community_db_open_failed').toList();
    expect(failed, hasLength(1));
    expect(failed.single, contains('"error":"other"'));
    expect(gate.hasStore, isFalse);
    expect(SharingScope.service, isNull);
    expect(works, 0);
  });

  test('two recoveries at once share one: opened, assembled and started '
      'once', () async {
    final gate = _Gate();
    addTearDown(gate.dispose);
    var opens = 0;
    var works = 0;
    Future<CommunityStore> countingOpen() async {
      opens++;
      return CommunityStore.open();
    }

    final first = CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: countingOpen,
    );
    final second = CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
      open: countingOpen,
    );
    expect(identical(first, second), isTrue, reason: '진행 중 회복을 함께 기다린다');
    expect(await first, isA<CommunityRecovered>());
    expect(await second, isA<CommunityRecovered>());
    expect(opens, 1);
    expect(works, 1);
    expect(gate.refreshes, 1);
  });

  test('a gate that has another store is not re-assembled over', () async {
    final otherPath = '${dir.path}/other.db';
    addTearDown(() => CommunityStore.closeForTest(otherPath));
    final gate = _Gate(store: await CommunityStore.open(path: otherPath));
    addTearDown(gate.dispose);
    var works = 0;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => works++,
    );
    expect(result, isA<CommunityRecoveryGateStorePresent>());
    expect(
      errorsWithCode('community_recovery_gate_store_present'),
      hasLength(1),
    );
    expect(SharingScope.service, isNull);
    expect(works, 0);
  });

  test('a step that throws reaches the caller; the next recovery finishes '
      'the remaining steps (gate check after attach)', () async {
    final gate = _Gate()..failNextRefresh = true;
    addTearDown(gate.dispose);
    var works = 0;
    await expectLater(
      CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      throwsA(isA<StateError>()),
    );
    expect(gate.hasStore, isTrue, reason: '붙인 저장소는 맞는 값이라 남는다');
    expect(SharingScope.service, isNull);
    expect(works, 0);
    // 다음 누름: 같은 저장소는 모순이 아니라 멈춘 회복 — 남은 단계를 잇는다.
    expect(
      await CommunityAssembly.recoverInApp(
        gate: gate,
        startSharingWork: () async => works++,
      ),
      isA<CommunityRecovered>(),
    );
    expect(SharingScope.service, isNotNull);
    expect(works, 1);
    expect(errorsWithCode('community_recovery_gate_store_present'), isEmpty);
  });

  test('a failing sharing-work start reaches the caller; the next recovery '
      'starts it without assembling twice', () async {
    final gate = _Gate();
    addTearDown(gate.dispose);
    var works = 0;
    var failWork = true;
    Future<void> work() async {
      if (failWork) {
        failWork = false;
        throw StateError('work start broke');
      }
      works++;
    }

    await expectLater(
      CommunityAssembly.recoverInApp(gate: gate, startSharingWork: work),
      throwsA(isA<StateError>()),
    );
    final installed = SharingScope.service;
    expect(installed, isNotNull, reason: '조립은 끝났다');
    expect(works, 0);
    expect(
      await CommunityAssembly.recoverInApp(gate: gate, startSharingWork: work),
      isA<CommunityRecovered>(),
    );
    expect(works, 1, reason: '다음 회복이 작업 시작을 잇는다');
    expect(
      identical(SharingScope.service, installed),
      isTrue,
      reason: '조립을 다시 하지 않는다',
    );
  });

  test('recovery reads the stored upload pause before starting work and '
      'lets cloud waits wake the gate', () async {
    final store = await CommunityStore.open();
    await store.setMeta(
      UploadPause.metaKey,
      jsonEncode({'paused': true, 'source': 'status'}),
    );
    final gate = _Gate();
    addTearDown(gate.dispose);
    UploadPause? pauseAtWork;
    final result = await CommunityAssembly.recoverInApp(
      gate: gate,
      startSharingWork: () async => pauseAtWork = UploadPause.current.value,
    );
    expect(result, isA<CommunityRecovered>());
    expect(pauseAtWork?.paused, isTrue, reason: '저장된 일시정지를 읽었다');
    final before = gate.refreshes;
    await CloudAvailability.shared!.failed(statusCode: 503);
    expect(gate.refreshes, before + 1, reason: '서버 대기 변화가 붙인 게이트의 확인을 깨운다');
  });

  test('the check after attach is a new check that sees the store, not the '
      'one already running without it', () async {
    // 저장소를 시작 시점에 한 번 읽는 게이트 확인은, 서버 상태를 받은 뒤 그 저장소에 상태
    // 기록(ingest_status)을 남긴다. 저장소 없이 시작한 확인은 남기지 못한다.
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    auth.connectedAt = DateTime.now().toUtc().toIso8601String();
    final server = FakeAccountServer(status: () => statusJson());
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      accountClient: CommunityAccountClient(
        supabaseUrl: 'https://proj.supabase.test',
        publishableKey: 'sb_publishable_test',
        client: server.client,
        statusReads: StatusReadCache(),
      ),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(gate.dispose);
    final store = await CommunityStore.open();
    // 저장소 없이 시작한 확인이 진행 중일 때(기다림 없이 바로) 붙인다.
    final running = gate.refreshNow(silent: true);
    final attached = gate.attachStore(store);
    await running;
    expect(await attached, GateStoreAttach.attached);
    expect(
      await store.meta('ingest_status'),
      isNotNull,
      reason: '붙인 뒤의 새 확인이 저장소에 서버 상태를 남겼다',
    );
  });

  // 통합 보고(재전송 미연결 throw 누수): 공유 작업 시작(startSharingWork)은 판정이 활성일 때만
  // 재전송을 부른다. 판정 설치와 재전송 연결이 한 동기 구간이면 "판정은 보이는데 재전송은
  // 미연결"인 순간이 없다 — 미연결 throw(resend_fine_estimate_unwired)가 날 순서가 없다.
  test('the sharing judge becomes visible only together with the resend '
      'wiring (no unwired window)', () async {
    final store = await CommunityStore.open();
    final gate = _Gate(store: store);
    addTearDown(gate.dispose);
    CommunityUploadHooks.resendFineEstimate = null;
    addTearDown(() => CommunityUploadHooks.resendFineEstimate = null);
    final assembling = CommunityAssembly.assembleSharing(
      store: store,
      gate: gate,
    );
    // 조립의 동기 구간이 끝난 지점(다른 작업이 끼어들 수 있는 첫 지점).
    expect(SharingScope.service, isNotNull);
    expect(
      CommunityUploadHooks.resendFineEstimate,
      isNotNull,
      reason: '판정이 보이는 순간 재전송도 연결돼 있다',
    );
    await assembling;
  });
}
