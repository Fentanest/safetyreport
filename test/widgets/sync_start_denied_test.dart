import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/crawl_screen.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/db_optimize_state.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/maintenance_service.dart'
    show PhotoBackfillResult;
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:safetyreport/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/kakao_owner.dart';
import '../support/pump_until.dart';

class _Provider extends ReportProvider {
  @override
  AppMode get appMode => AppMode.standalone;
  @override
  Future<void> refreshAll() async {}
}

class _Gate extends ChangeNotifier implements CommunityGate {
  int refreshes = 0;
  Completer<void>? pending;
  @override
  Future<GateState> refreshNow({bool silent = false}) async {
    refreshes++;
    await pending?.future;
    return const GateState(state: 'login_required', canEnter: false);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Reader implements auth.AuthSessionReader {
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() async =>
      const auth.AuthSessionIdentity(owner: 'B', loginInstance: 'B-login');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  useTestKakaoAccount();
  late Directory dir;
  late CommunityStore store;
  late _Provider provider;
  late _Gate gate;
  late List<SyncEvent> events;
  late StreamSubscription<SyncEvent> subscription;
  late GlobalKey<CrawlScreenState> key;
  SyncRunResult? result;
  bool finished = false;
  int listCalls = 0;
  bool? lastReadAllFinished;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
    dir = await Directory.systemTemp.createTemp('sync-start-denied-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      scopeRoot: '${dir.path}/community.db.scope',
      factory: databaseFactoryFfi,
    );
    await stampOwner(await LocalDbService.db);
    SyncEngine.openCommunityStoreForTest = () async => store;
    SyncEngine.projectNamespaceForTest = 'denied-fixture';
    SyncEngine.retryFileForTest = File('${dir.path}/retry.json');
    SyncEngine.backfillForTest = () async => const PhotoBackfillResult();
    SyncEngine.localAccessAllowed = null;
    SyncEngine.rebuildBlocks = null;
    SyncEngine.beginOperation();
    DbOptimize.resetForTest();
    key = GlobalKey<CrawlScreenState>();
    provider = _Provider();
    gate = _Gate();
    result = null;
    finished = false;
    listCalls = 0;
    lastReadAllFinished = null;
    events = [];
    subscription = SyncEngine.events.listen(events.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          (_) async => true,
        );
    StandaloneApiService.listForTest = (_, _) async {
      listCalls++;
      return {'totalCnt': 0, 'result': []};
    };
  });

  tearDown(() async {
    await subscription.cancel();
    provider.dispose();
    gate.dispose();
    SyncEngine.localAccessAllowed = null;
    SyncEngine.rebuildBlocks = null;
    SyncEngine.openCommunityStoreForTest = null;
    SyncEngine.projectNamespaceForTest = null;
    SyncEngine.retryFileForTest = null;
    SyncEngine.backfillForTest = null;
    SyncOperationAdmission.ownershipSessionsForTest = null;
    StandaloneApiService.listForTest = null;
    SyncEngine.setRunningForTest(false);
    DbOptimize.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.fentanest.mysafetyreport/permissions'),
          null,
        );
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Future<void> mount(
    WidgetTester tester, {
    Future<SyncRunResult> Function()? start,
  }) async {
    await tester.binding.setSurfaceSize(const Size(500, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider<ReportProvider>.value(value: provider),
          ChangeNotifierProvider<CommunityGate>.value(value: gate),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: CrawlScreen(
            key: key,
            startSync: ({
              required fullSync,
              required sharing,
              bool readAllFinished = false,
            }) async {
              lastReadAllFinished = readAllFinished;
              try {
                result =
                    await (start?.call() ??
                        SyncEngine.start(
                          fullSync: fullSync,
                          sharing: sharing,
                          readAllFinished: readAllFinished,
                        ));
                return result!;
              } finally {
                finished = true;
              }
            },
          ),
        ),
      ),
    );
    await pumpUntil(
      tester,
      () =>
          key.currentState!.infoLoadsIdleForTest &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
      reason: 'initial screen loaded',
    );
  }

  Future<void> request(WidgetTester tester) async {
    await tester.runAsync(
      () => key.currentState!.handleQuickAction('quick_sync'),
    );
    await pumpUntil(
      tester,
      () => finished && key.currentState!.infoLoadsIdleForTest,
      reason: 'engine returned and info reloaded',
    );
    if (result?.busy == true && !SyncEngine.isRunning) {
      await pumpUntil(
        tester,
        () => find.textContaining('[안내]').evaluate().isNotEmpty,
        reason: 'busy duration read and guidance displayed',
      );
    }
  }

  void expectIdle(WidgetTester tester, String message) {
    expect(find.text('실행 중'), findsNothing);
    expect(find.byTooltip('동기화 중지'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '동기화'))
          .onPressed,
      isNotNull,
    );
    expect(find.text('[안내] $message'), findsOneWidget);
    expect(SyncEngine.isRunning, isFalse);
    expect(provider.isSyncing, isFalse);
  }

  /// 거절 없이 끝난 경우: 진행 표시가 풀리고 안내가 뜨지 않는다.
  void expectIdleQuietly(WidgetTester tester) {
    expect(find.text('실행 중'), findsNothing);
    expect(find.byTooltip('동기화 중지'), findsNothing);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '동기화'))
          .onPressed,
      isNotNull,
    );
    expect(find.textContaining('[안내]'), findsNothing);
    expect(SyncEngine.isRunning, isFalse);
    expect(provider.isSyncing, isFalse);
  }

  void expectNoTerminalEvent() => expect(
    events.where(
      (e) => e.type == SyncEventType.done || e.type == SyncEventType.error,
    ),
    isEmpty,
  );

  testWidgets(
    'sharing-only denial lets personal sync finish and clears UI',
    (tester) async {
      // 통합(D220·공유 선택): 공유 전용 거절(needs_foreground 등)은 개인 진입을
      // 막지 않는다. 화면이 "실행 중"에 고착되지 않고 정상 완료로 풀리는지 본다.
      await tester.runAsync(
        () => store.setMeta('access_explicit_denial_v1', 'needs_foreground'),
      );
      gate.pending = Completer<void>();
      await mount(tester);
      await request(tester);
      expect(result!.started, isTrue);
      expect(result!.admissionReason, isNull);
      expect(result!.failed, isFalse);
      expect(
        events.where((e) => e.type == SyncEventType.done),
        hasLength(1),
      );
      expect(
        events.where((e) => e.type == SyncEventType.error),
        isEmpty,
      );
      expect(await result!.startNotice(), isNull);
      expectIdleQuietly(tester);
      expect(gate.refreshes, 0);
      expect(listCalls, 1);
      gate.pending!.complete();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'real local account rejection clears UI and requests account check',
    (tester) async {
      SyncEngine.localAccessAllowed = () async => false;
      await mount(tester);
      await request(tester);
      expect(result!.errorMessage, 'local_account_unverified');
      expect(result!.started, isFalse);
      expectIdle(tester, SyncStartNotice.account.message);
      expect(gate.refreshes, 1);
      expect(listCalls, 0);
      expectNoTerminalEvent();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('real store open failure clears UI and gives storage action', (
    tester,
  ) async {
    SyncEngine.openCommunityStoreForTest = () async =>
        throw const FileSystemException('synthetic storage failure');
    await mount(tester);
    await request(tester);
    expect(result!.errorMessage, startsWith('community_store_unavailable'));
    expect(result!.started, isFalse);
    expectIdle(
      tester,
      '휴대폰 저장소를 확인하지 못해 동기화를 시작하지 못했어요. 휴대폰의 여유 공간을 확인한 뒤 다시 눌러 주세요.',
    );
    expect(gate.refreshes, 0);
    expect(listCalls, 0);
    expectNoTerminalEvent();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('ownership block lets personal sync finish and clears UI', (
    tester,
  ) async {
    // 통합(D220): 소유권 보류는 공유 진입만 막고 개인 수동 동기화는 돈다.
    // 화면이 "실행 중"에 고착되지 않고 정상 완료로 풀리는지 본다.
    // 거절 안내 문구 자체는 아래 합성 결과 시험에서 단언한다.
    await tester.runAsync(() async {
      await store.setMeta('db_incarnation', 'db-sync');
      await store.db.execute(AuthCommitFence.schema);
      await store.db.insert('auth_authority', {
        'id': 1,
        'format_version': 1,
        'db_incarnation': 'db-sync',
        'auth_generation': 1,
        'phase': 'stable',
        'owner_id': 'B',
        'login_instance': 'B-login',
      });
      SyncOperationAdmission.ownershipSessionsForTest = _Reader();
      await store.setMeta(
        ownershipUploadKey('db-sync', 'B'),
        jsonEncode({
          'state': 'blocked',
          'reason': 'ownership_conflict',
          'revision': '7',
          'inquiry_id': 'OB1-ABCDEFGHIJKLMNOPQRSTUVWXYZ',
          'blocked_at': '2026-11-03T08:00:00Z',
        }),
      );
    });
    await mount(tester);
    await request(tester);
    expect(result!.started, isTrue);
    expect(result!.admissionReason, isNull);
    expect(result!.failed, isFalse);
    expect(
      events.where((e) => e.type == SyncEventType.done),
      hasLength(1),
    );
    expectIdleQuietly(tester);
    expect(gate.refreshes, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('real competing lease shows remaining time and releases UI', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await store.acquireLease(
        'personal_sync',
        'another-worker',
        const Duration(minutes: 3),
      );
    });
    await mount(tester);
    await request(tester);
    expect(result!.busy, isTrue);
    expectIdle(
      tester,
      SyncOperationAdmission.busyMessage(const Duration(minutes: 3)),
    );
    expect(gate.refreshes, 0);
    expectNoTerminalEvent();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'real optimization deferral releases UI and keeps pending request',
    (tester) async {
      DbOptimizeState.update(
        state: 'running',
        stage: 'running',
        total: 2,
        done: 0,
      );
      await mount(tester);
      await request(tester);
      expect(result!.started, isFalse);
      expect(result!.errorMessage, 'db_optimize_running');
      expect(result!.busy, isTrue);
      expectIdle(tester, '저장된 신고를 정리하고 있어요. 정리가 끝나면 동기화를 자동으로 시작해요.');
      final pending = await tester.runAsync(DbOptimize.peekManualSync);
      expect(pending, isNotNull);
      expect(pending!['fullSync'], isFalse);
      expectNoTerminalEvent();
      expect(gate.refreshes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('real rebuild race gives guidance and releases UI', (
    tester,
  ) async {
    SyncEngine.rebuildBlocks = () async => true;
    await mount(tester);
    await request(tester);
    expect(result!.started, isFalse);
    expectIdle(tester, SyncEngine.rebuildBlockedMessage);
    expect(events.where((e) => e.type == SyncEventType.error), hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('real stop at admission gives guidance and releases UI', (
    tester,
  ) async {
    SyncEngine.rebuildBlocks = () async {
      SyncEngine.stop();
      return false;
    };
    await mount(tester);
    await request(tester);
    expect(result!.cancelled, isTrue);
    expect(result!.started, isFalse);
    expectIdle(tester, '중지 요청으로 동기화를 시작하지 않았어요. 다시 하려면 동기화를 눌러 주세요.');
    await tester.pumpWidget(const SizedBox());
  });

  for (final entry in <String, (SyncRunResult, String)>{
    'ownership block shows operator guidance': (
      const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        admissionReason: SyncAdmissionReason.ownershipBlocked,
      ),
      SyncAdmissionDenied.ownershipMessage,
    ),
    'new unrecognized rejection': (
      const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        errorMessage: 'new_internal_rejection',
      ),
      SyncStartNotice.unexpected.message,
    ),
    'busy without known duration': (
      const SyncRunResult(done: 0, errors: 0, failed: true, busy: true),
      SyncOperationAdmission.busyMessage(null),
    ),
  }.entries) {
    testWidgets('${entry.key} clears UI and never leaks internal code', (
      tester,
    ) async {
      await mount(tester, start: () async => entry.value.$1);
      await request(tester);
      expectIdle(tester, entry.value.$2);
      expect(gate.refreshes, 0);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('start exception clears UI, guides user and reports error', (
    tester,
  ) async {
    final error = StateError('synthetic start exception');
    await mount(tester, start: () async => throw error);
    await request(tester);
    expect(tester.takeException(), same(error));
    expect(find.text('실행 중'), findsNothing);
    expect(find.byTooltip('동기화 중지'), findsNothing);
    expect(
      find.text('[오류] ${SyncStartNotice.unexpected.message}'),
      findsOneWidget,
    );
    expect(gate.refreshes, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('account refresh failure remains idle and reports the failure', (
    tester,
  ) async {
    await mount(
      tester,
      start: () async => const SyncRunResult(
        done: 0,
        errors: 0,
        failed: true,
        admissionReason: SyncAdmissionReason.communityBlocked,
      ),
    );
    gate.pending = Completer<void>();
    await request(tester);
    expectIdle(tester, SyncStartNotice.account.message);
    final error = StateError('synthetic account refresh failure');
    gate.pending!.completeError(error);
    await tester.pump();
    expect(tester.takeException(), same(error));
    expectIdle(tester, SyncStartNotice.account.message);
    expect(
      find.text('[오류] ${SyncStartNotice.unexpected.message}'),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('start exception after screen disposal is still reported', (
    tester,
  ) async {
    final pending = Completer<SyncRunResult>();
    // 화면이 시작 호출 전에 판정을 기다리는 동안 오류가 먼저 완료돼도
    // 미처리 비동기로 보고되지 않게 미리 관찰만 한다. 오류는 화면의
    // await에 그대로 전달되고, 아래 takeException 단언은 그대로다.
    pending.future.ignore();
    var startCalled = false;
    await mount(
      tester,
      start: () {
        startCalled = true;
        return pending.future;
      },
    );
    await tester.runAsync(
      () => key.currentState!.handleQuickAction('quick_sync'),
    );
    await tester.pumpWidget(const SizedBox());
    // 판정 I/O가 끝나고 주입된 시작이 대기 중일 때만 오류를 낸다.
    await pumpUntil(
      tester,
      () => startCalled,
      reason: 'start awaited after judge',
    );
    final error = StateError('synthetic late start exception');
    pending.completeError(error);
    await tester.pump();
    await tester.pump();
    expect(tester.takeException(), same(error));
  });

  testWidgets('busy with live engine retains progress until real state stops', (
    tester,
  ) async {
    await mount(
      tester,
      start: () async {
        SyncEngine.setRunningForTest(true);
        return const SyncRunResult(
          done: 0,
          errors: 0,
          failed: true,
          busy: true,
        );
      },
    );
    await request(tester);
    expect(find.text('실행 중'), findsOneWidget);
    expect(find.byTooltip('동기화 중지'), findsOneWidget);
    expect(find.textContaining('[안내]'), findsNothing);
    SyncEngine.setRunningForTest(false);
    await tester.pump();
    expect(find.text('실행 중'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'read-all-finished option starts unchecked, is passed, and resets next time',
    (tester) async {
      await mount(tester);
      final option = find.byKey(const Key('crawl-read-all-finished'));
      expect(tester.widget<CheckboxListTile>(option).value, isFalse);
      expect(find.text('처리 중인 신고가 더 없으면 거기서 멈춰요.'), findsOneWidget);

      await tester.tap(find.text('끝난 신고까지 모두 확인'));
      await tester.pump();
      expect(tester.widget<CheckboxListTile>(option).value, isTrue);
      expect(
        find.text('답변이 끝난 신고까지 목록 끝까지 다시 확인해요. 시간이 오래 걸릴 수 있어요.'),
        findsOneWidget,
      );

      lastReadAllFinished = null;
      await tester.tap(find.widgetWithText(FilledButton, '동기화'));
      await pumpUntil(tester, () => finished, reason: 'injected sync returned');
      expect(lastReadAllFinished, isTrue);

      // 화면을 다시 열면(새 State) 체크는 꺼진 채로 시작한다 — 저장하지 않는다.
      await tester.pumpWidget(const SizedBox());
      await mount(tester);
      expect(
        tester
            .widget<CheckboxListTile>(
              find.byKey(const Key('crawl-read-all-finished')),
            )
            .value,
        isFalse,
      );
      expect(find.text('처리 중인 신고가 더 없으면 거기서 멈춰요.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'real successful start keeps event completion and produces no rejection notice',
    (tester) async {
      await mount(tester);
      await request(tester);
      expect(result!.failed, isFalse);
      expect(result!.started, isTrue);
      expect(events.where((e) => e.type == SyncEventType.done), hasLength(1));
      expect(find.text('실행 중'), findsNothing);
      expect(find.byTooltip('동기화 중지'), findsNothing);
      expect(find.textContaining('[안내]'), findsNothing);
      expect(await result!.startNotice(), isNull);
      expect(gate.refreshes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
