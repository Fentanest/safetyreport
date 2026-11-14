// D217: 다시 불러오기 화면은 개인 완료와 공유 진행을 따로 보인다.
// 연동하지 않은 폰: 공유 줄 없음·206 요청 0. 연동한 폰: 공유 줄 별도.
// core가 아직 옛 동작이라 실제 공유 진행·차단은 단언하지 않는다(NOT_RUN).
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/manifest_result.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';
import 'package:safetyreport/community/rebuild/rebuild_contract.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_status.dart';
import 'package:safetyreport/screens/community_rebuild_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../community/fake_account.dart';

class _MemoryRebuild extends CommunityRebuild {
  _MemoryRebuild(
    CommunityStore store, {
    SharingStatusService? sharing,
    this.phase = RebuildSharingPhase.unknown,
    this.done = false,
  }) : super(
         store: store,
         localDatasetId: () async => 'local-1',
         sourceNamespace: () async => 'ns',
         gateFresh: () async => true,
         sharing: sharing,
       );

  RebuildSharingPhase phase;
  bool done;

  @override
  String get state => done ? RebuildStates.completed : RebuildStates.required;

  @override
  RebuildSharingProgress get sharingProgress =>
      RebuildSharingProgress(phase);

  @override
  RebuildResult get result => RebuildResult(
    personal: done
        ? RebuildPersonalOutcome.completed
        : RebuildPersonalOutcome.incomplete,
    sharing: sharingProgress,
  );

  @override
  Map<String, int> counts() => const {
    'fetched': 0,
    'failed_permanent': 0,
    'orphan_preserved': 0,
  };

  @override
  Future<void> load() async {}

  @override
  Future<void> refresh() async {}

  @override
  Future<bool> required() async => !done;

  @override
  Future<bool> start({required String confirmedBy}) async => true;

  @override
  Future<void> resume() async {}

  @override
  Future<void> acceptGaps() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    SharingScope.resetForTest();
  });

  tearDown(SharingScope.resetForTest);

  late Directory dir;
  late CommunityStore store;

  // 실제 open/close 만 하고 질의는 하지 않는다(위젯 테스트 종료 보장).
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('rebuild-d217-screen-');
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
  });

  tearDownAll(() async {
    await CommunityStore.closeForTest('${dir.path}/community.db');
    await dir.delete(recursive: true);
  });

  Future<CommunityRebuild> pump(
    WidgetTester tester, {
    SharingStatusService? sharing,
    RebuildSharingPhase phase = RebuildSharingPhase.unknown,
    bool done = false,
  }) async {
    final rebuild = _MemoryRebuild(
      store,
      sharing: sharing,
      phase: phase,
      done: done,
    );
    addTearDown(rebuild.dispose);
    await tester.pumpWidget(
      MaterialApp(home: CommunityRebuildScreen(rebuild: rebuild)),
    );
    await tester.pump(const Duration(seconds: 1));
    return rebuild;
  }

  testWidgets('unselected phone shows no sharing line', (tester) async {
    await pump(tester, done: false);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('개인 다시 불러오는 중이에요.'), findsOneWidget);
    expect(find.text('개인 다시 불러오기가 끝났어요.'), findsNothing);
    // 공유 줄 없음(안내 카드의 "공유 대기 자료" 문구는 대상이 아니다).
    expect(find.text('공유 상태를 확인하는 중이에요.'), findsNothing);
    expect(find.text('공유를 준비하고 있어요.'), findsNothing);
    expect(find.text('공유도 확인됐어요.'), findsNothing);
    expect(find.textContaining('공유가 막혀 있어요'), findsNothing);
  });

  testWidgets('selected phone shows personal done and sharing line separately', (
    tester,
  ) async {
    SharingScope.install(SharingStatusService());
    await SharingScope.service!.markSharingSelected();
    await pump(tester, sharing: SharingScope.service, done: true);
    await tester.pump(const Duration(seconds: 1));
    // 공유가 대기여도 개인은 "끝났어요"다. 공유 성공을 꾸미지 않는다.
    expect(find.text('개인 다시 불러오기가 끝났어요.'), findsOneWidget);
    expect(find.text('공유 상태를 확인하는 중이에요.'), findsOneWidget);
    expect(find.text('공유도 확인됐어요.'), findsNothing);
  });

  testWidgets('blocked sharing is shown without touching personal done', (
    tester,
  ) async {
    SharingScope.install(SharingStatusService());
    await SharingScope.service!.markSharingSelected();
    await pump(
      tester,
      sharing: SharingScope.service,
      phase: RebuildSharingPhase.blocked,
      done: true,
    );
    expect(find.text('개인 다시 불러오기가 끝났어요.'), findsOneWidget);
    expect(find.textContaining('공유가 막혀 있어요'), findsOneWidget);
    expect(find.text('공유도 확인됐어요.'), findsNothing);
  });
}
