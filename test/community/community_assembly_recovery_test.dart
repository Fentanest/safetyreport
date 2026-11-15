// 검수 3회차 P2: 앱 시작 때 공용 저장소(community.db)를 열지 못해도 앱 안에서 회복한다.
// 시작과 회복은 같은 조립 함수(CommunityAssembly)를 쓴다. 실제 저장소(ffi)·실제 게이트로 본다.
// - 시작 실패 → 회복: 게이트에 저장소가 붙고, 공유 판정이 설치되고, 공유 작업 시작이 1회.
// - 계속 실패: 회복하지 못했다는 typed 결과, 원래 오류 종류 진단, 아무것도 설치하지 않음.
// - 동시에 두 번: 진행 중 회복을 함께 기다려 열기·조립·작업 시작이 1회.
// - 이미 저장소가 붙은 게이트: 덮어 조립하지 않고 typed 결과로 드러낸다.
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
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// 실제 게이트(저장소 없이 시작), 서버 확인만 대신한다.
class _Gate extends CommunityGate {
  _Gate({super.store}) : super(configStatus: () => 'ok');
  int refreshes = 0;

  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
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
      GateStoreAttach.alreadyAttached,
    );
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

  test('a gate that already has a store is not re-assembled over', () async {
    final gate = _Gate(store: await CommunityStore.open());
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
}
