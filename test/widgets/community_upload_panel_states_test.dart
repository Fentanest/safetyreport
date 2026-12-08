// 이슈 130·83·73: 지도 공유 상태 카드의 초기 로딩·접근성·단일 조회,
// 일반 전송/저장 확인/원문 보충 구분, 활성·일시 대기·오래 멈춤 합성.
// 제품 위젯 경로(CommunityUploadPanelHost/CommunityUploadPanel)로 검증한다.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/attestation/attestation_issue.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/raw_backfill_runtime.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/widgets/community_upload_panel.dart';

import '../community/fake_account.dart';
import '../community/uploader_test.dart' as u;
import '../community/v3/normal_source_fixture.dart';

class _Gate extends CommunityGate {
  _Gate() : super(config: testAuthConfig(), auth: StubAuthService());
}

String _isoFromNow(Duration offset) =>
    DateTime.now().toUtc().add(offset).toIso8601String();

Future<void> _pumpPanel(
  WidgetTester tester,
  CommunityPanelData data, {
  DateTime Function()? now,
  VoidCallback? onOpenSync,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CommunityUploadPanel(
            data: data,
            now: now,
            onUploadNow: () {},
            onOpenSync: onOpenSync,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _expand(WidgetTester tester) async {
  await tester.tap(find.byType(ExpansionTile).first);
  await tester.pumpAndSettle();
}

SemanticsHandle _enableSemantics(WidgetTester tester) =>
    tester.ensureSemantics();

Future<void> _pumpHost(
  WidgetTester tester, {
  Future<CommunityPanelData> Function({
    CommunityServerUploadClient? serverClient,
  })?
  loader,
  Future<CommunityPanelData> Function({
    CommunityServerUploadClient? serverClient,
    bool Function()? isCancelled,
  })?
  cancellableLoader,
  Widget Function(Widget child)? wrap,
}) async {
  final host = CommunityUploadPanelHost(
    sharing: const UploadPanelSharingUnavailable(),
    loader:
        loader ??
        ({serverClient}) async => const CommunityPanelData(clientMode: false),
    cancellableLoader: cancellableLoader,
  );
  final child = SingleChildScrollView(child: host);
  await tester.pumpWidget(
    MaterialApp(home: Scaffold(body: wrap == null ? child : wrap(child))),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    SyncEngine.setRunningForTest(false);
  });

  tearDown(() => SyncEngine.setRunningForTest(false));

  group('130 initial loading, accessibility and single-flight', () {
    testWidgets(
      'the card and its labels exist before the first load finishes',
      (tester) async {
        final semantics = _enableSemantics(tester);
        final gate = Completer<CommunityPanelData>();
        var calls = 0;
        addTearDown(() {
          if (!gate.isCompleted) {
            gate.complete(const CommunityPanelData(clientMode: false));
          }
        });
        await _pumpHost(
          tester,
          loader: ({serverClient}) async {
            calls++;
            return gate.future;
          },
        );
        await tester.pump();
        expect(calls, 1);
        // 옛 코드는 SizedBox.shrink만 그려 카드가 통째로 없었다.
        expect(find.text('공유 상태'), findsOneWidget);
        expect(find.text('공유 상태를 확인하고 있어요'), findsNWidgets(2));
        expect(find.bySemanticsLabel('공유 상태'), findsWidgets);
        expect(find.bySemanticsLabel(RegExp('공유 상세 상태')), findsOneWidget);
        gate.complete(const CommunityPanelData(clientMode: false));
        await tester.pumpAndSettle();
        expect(find.text('보내기 대기 없음'), findsOneWidget);
        semantics.dispose();
      },
    );

    testWidgets('rotation and app resume keep the card and its labels', (
      tester,
    ) async {
      final semantics = _enableSemantics(tester);
      var calls = 0;
      await _pumpHost(
        tester,
        loader: ({serverClient}) async {
          calls++;
          return const CommunityPanelData(clientMode: false);
        },
      );
      await tester.pumpAndSettle();
      expect(find.text('보내기 대기 없음'), findsOneWidget);
      await _expand(tester);
      expect(find.bySemanticsLabel(RegExp('공유 상세 상태')), findsOneWidget);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('공유 상태'), findsWidgets);
      expect(find.bySemanticsLabel(RegExp('공유 상세 상태')), findsOneWidget);

      tester.view.physicalSize = const Size(844, 390);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('공유 상태'), findsWidgets);
      expect(find.bySemanticsLabel(RegExp('공유 상세 상태')), findsOneWidget);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      // 돌아와도 읽은 내용을 지우지 않고 유지한 채 다시 읽는다.
      expect(find.text('공유 상태'), findsWidgets);
      expect(find.bySemanticsLabel(RegExp('공유 상세 상태')), findsOneWidget);
      expect(find.text('보내기 대기 없음'), findsOneWidget);
      expect(calls, 2);
      semantics.dispose();
    });

    testWidgets(
      'backfill signals during a load start no overlapping load and reload once',
      (tester) async {
        final gate = Completer<CommunityPanelData>();
        var calls = 0;
        addTearDown(() {
          if (!gate.isCompleted) {
            gate.complete(const CommunityPanelData(clientMode: false));
          }
        });
        await _pumpHost(
          tester,
          cancellableLoader: ({serverClient, isCancelled}) {
            calls++;
            return gate.future;
          },
        );
        await tester.pump();
        expect(calls, 1);
        RawBackfillRuntime.changed.value++;
        await tester.pump();
        RawBackfillRuntime.changed.value++;
        await tester.pump();
        RawBackfillRuntime.changed.value++;
        await tester.pump();
        // 옛 코드는 겹쳐 조회가 늘어났다.
        expect(calls, 1);
        gate.complete(const CommunityPanelData(clientMode: false));
        await tester.pumpAndSettle();
        expect(calls, 1);
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(calls, 2);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        expect(calls, 2);
      },
    );

    testWidgets('upload controller changes refresh once without overlap', (
      tester,
    ) async {
      var calls = 0;
      await _pumpHost(
        tester,
        loader: ({serverClient}) async {
          calls++;
          return const CommunityPanelData(clientMode: false);
        },
      );
      await tester.pumpAndSettle();
      expect(calls, 1);
      CommunityUploadController.instance.stop();
      CommunityUploadController.instance.stop();
      await tester.pump();
      // 겹침 없이 한 번만 예약된다.
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(calls, 2);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(calls, 2);
    });

    test(
      'a cancelled panel load throws instead of returning error data',
      () async {
        await expectLater(
          loadCommunityPanelData(isCancelled: () => true),
          throwsA(isA<PanelLoadCancelled>()),
        );
      },
    );

    testWidgets('a hidden host cancels its in-flight load', (tester) async {
      final gate = Completer<CommunityPanelData>();
      bool Function()? seenCancel;
      addTearDown(() {
        if (!gate.isCompleted) {
          gate.complete(const CommunityPanelData(clientMode: false));
        }
      });
      final visible = ValueNotifier(true);
      addTearDown(visible.dispose);
      var calls = 0;
      await _pumpHost(
        tester,
        cancellableLoader: ({serverClient, isCancelled}) {
          calls++;
          seenCancel = isCancelled;
          return gate.future;
        },
        wrap: (child) => ValueListenableBuilder(
          valueListenable: visible,
          child: child,
          builder: (_, enabled, child) =>
              TickerMode(enabled: enabled, child: child!),
        ),
      );
      await tester.pump();
      final first = seenCancel!;
      expect(calls, 1);
      expect(first(), isFalse);
      visible.value = false;
      await tester.pump();
      expect(first(), isTrue);
      expect(find.text('공유 상태를 확인하고 있어요'), findsWidgets);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(calls, 1);
      gate.complete(const CommunityPanelData(clientMode: false));
      await tester.pumpAndSettle();
      expect(find.text('공유 상태를 확인하고 있어요'), findsWidgets);
      visible.value = true;
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(seenCancel!(), isFalse);
      expect(find.text('보내기 대기 없음'), findsOneWidget);
    });

    testWidgets('a hidden host ignores backfill signals', (tester) async {
      var calls = 0;
      await _pumpHost(
        tester,
        loader: ({serverClient}) async {
          calls++;
          return const CommunityPanelData(clientMode: false);
        },
        wrap: (child) => TickerMode(enabled: false, child: child),
      );
      await tester.pumpAndSettle();
      expect(calls, 0);
      RawBackfillRuntime.changed.value++;
      await tester.pump();
      CommunityUploadController.instance.stop();
      await tester.pump();
      // 옛 코드는 숨김 중에도 1초 뒤 조회를 시작했다.
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(calls, 0);
    });

    testWidgets('disposing the host cancels its in-flight load', (
      tester,
    ) async {
      final gate = Completer<CommunityPanelData>();
      bool Function()? seenCancel;
      addTearDown(() {
        if (!gate.isCompleted) {
          gate.complete(const CommunityPanelData(clientMode: false));
        }
      });
      await _pumpHost(
        tester,
        cancellableLoader: ({serverClient, isCancelled}) {
          seenCancel = isCancelled;
          return gate.future;
        },
      );
      await tester.pump();
      expect(seenCancel, isNotNull);
      expect(seenCancel!(), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(seenCancel!(), isTrue);
      gate.complete(const CommunityPanelData(clientMode: false));
      await tester.pumpAndSettle();
    });
  });

  group('83 normal upload, receipt wait and backfill are separated', () {
    testWidgets(
      'server processing is separate from unsent and backfill reports',
      (tester) async {
        await _pumpPanel(
          tester,
          CommunityPanelData(
            clientMode: false,
            isV3: true,
            pending: 0,
            serverProcessing: 2,
            normalUploadRunning: true,
            normalNextRetryAt: _isoFromNow(const Duration(minutes: 15)),
            rawBackfill: const {
              'state': 'uploading',
              'stats': {'sent': 3004, 'available': 3005},
            },
          ),
        );
        expect(find.text('서버에서 처리하고 있어요'), findsOneWidget);
        await _expand(tester);
        expect(find.text('보내기 대기 0건'), findsOneWidget);
        expect(find.text('서버에서 처리하는 중 2건'), findsOneWidget);
        expect(find.text('신고를 보내고 있어요'), findsNothing);
        expect(find.textContaining('다음 보내기 예정:'), findsNothing);
        expect(
          find.text('이전 신고 내용 확인: 신고 내용 보내는 중 3004/3005건'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'sending wins over a backfill pause and the receipt time is separate',
      (tester) async {
        await _pumpPanel(
          tester,
          CommunityPanelData(
            clientMode: false,
            isV3: true,
            pending: 5,
            normalUploadRunning: true,
            receiptCheckAt: _isoFromNow(const Duration(hours: 1)),
            rawBackfill: const {'state': 'paused', 'reason': 'sync_busy'},
          ),
        );
        // 옛 부제목은 원문 보충 문구('신고 내용 확인을 잠시 멈췄어요')가 전송을 덮었다.
        expect(find.text('신고를 보내고 있어요'), findsOneWidget);
        await _expand(tester);
        expect(find.text('신고를 보내고 있어요'), findsNWidgets(2));
        expect(find.textContaining('이미 보낸 신고 저장 확인 예정:'), findsOneWidget);
        expect(find.text('이전 신고 내용 확인: 신고 내용 확인을 잠시 멈췄어요'), findsOneWidget);
        expect(find.textContaining('다음 시도:'), findsNothing);
      },
    );

    testWidgets('sending with optimize wait keeps the two lines apart', (
      tester,
    ) async {
      await _pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          isV3: true,
          pending: 2,
          normalUploadRunning: true,
          rawBackfill: {'state': 'waiting_optimize'},
        ),
      );
      expect(find.text('신고를 보내고 있어요'), findsOneWidget);
      await _expand(tester);
      expect(find.text('이전 신고 내용 확인: 휴대폰의 자료 정리가 끝나면 이어서 보내요'), findsOneWidget);
      expect(find.textContaining('다음 시도:'), findsNothing);
    });

    testWidgets('cooling down, offline and login causes keep their guidance', (
      tester,
    ) async {
      await _pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          pending: 3,
          controlState: 'cooling_down',
        ),
      );
      expect(find.text('서버가 잠시 요청을 받지 못해 기다려요'), findsOneWidget);

      await _pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          pending: 3,
          lastResult: 'offline',
        ),
      );
      expect(find.text('네트워크에 연결되면 보내요'), findsOneWidget);

      await _pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          pending: 2,
          lastResult: 'needs_auth',
        ),
      );
      expect(find.text('카카오 계정 로그인이 필요해요'), findsOneWidget);
    });

    testWidgets('backfill-only wait still shows the backfill notice', (
      tester,
    ) async {
      await _pumpPanel(
        tester,
        const CommunityPanelData(
          clientMode: false,
          rawBackfill: {'state': 'paused', 'reason': 'sync_busy'},
        ),
      );
      expect(find.text('신고 내용 확인을 잠시 멈췄어요'), findsOneWidget);
      await _expand(tester);
      expect(find.text('신고 내용 확인을 잠시 멈췄어요'), findsNWidgets(2));
    });
  });

  group('73 active, transient wait and stalled polling', () {
    testWidgets(
      'an active upload shows progress and reloads after 10 seconds',
      (tester) async {
        var calls = 0;
        await _pumpHost(
          tester,
          loader: ({serverClient}) async {
            calls++;
            return const CommunityPanelData(
              clientMode: false,
              pending: 10,
              normalUploadRunning: true,
            );
          },
        );
        await tester.pumpAndSettle();
        expect(calls, 1);
        expect(find.text('신고를 보내고 있어요'), findsOneWidget);
        await tester.pump(const Duration(seconds: 10));
        await tester.pumpAndSettle();
        expect(calls, 2);
      },
    );

    testWidgets('a transient wait is not progress and does not poll at 10s', (
      tester,
    ) async {
      var calls = 0;
      final data = CommunityPanelData(
        clientMode: false,
        pending: 10,
        controlState: 'cooling_down',
        controlUntil: _isoFromNow(const Duration(seconds: 45)),
      );
      await _pumpHost(
        tester,
        loader: ({serverClient}) async {
          calls++;
          return data;
        },
      );
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(find.text('서버가 잠시 요청을 받지 못해 기다려요'), findsOneWidget);
      expect(find.text('신고를 보내고 있어요'), findsNothing);
      await _expand(tester);
      expect(find.textContaining('다시 보내는 때:'), findsOneWidget);
      // 옛 코드는 보낼 신고가 있으면 10초마다 다시 읽었다.
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(calls, 1);
    });

    testWidgets('a future retry waits for its time instead of sending', (
      tester,
    ) async {
      var calls = 0;
      final data = CommunityPanelData(
        clientMode: false,
        isV3: true,
        pending: 10,
        normalNextRetryAt: _isoFromNow(const Duration(seconds: 45)),
        lastResult: 'not_due',
      );
      await _pumpHost(
        tester,
        loader: ({serverClient}) async {
          calls++;
          return data;
        },
      );
      await tester.pumpAndSettle();
      expect(find.text('보내기 대기 10건'), findsWidgets);
      expect(find.text('신고를 보내고 있어요'), findsNothing);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(calls, 1);
    });

    testWidgets('a stopped upload shows its cause and never auto reloads', (
      tester,
    ) async {
      var calls = 0;
      await _pumpHost(
        tester,
        loader: ({serverClient}) async {
          calls++;
          return const CommunityPanelData(
            clientMode: false,
            pending: 10,
            lastResult: 'writer_superseded',
          );
        },
      );
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(find.text('다른 휴대폰에서 공유 중이라 멈췄어요'), findsOneWidget);
      // 옛 코드는 멈춘 상태에서도 10초마다 다시 읽었다.
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(calls, 1);
    });

    testWidgets('no progress for 15 minutes stops auto reload with guidance', (
      tester,
    ) async {
      var calls = 0;
      final fixedNow = DateTime.now().toUtc();
      final data = CommunityPanelData(
        clientMode: false,
        pending: 10,
        oldestUnsentAt: fixedNow
            .subtract(const Duration(minutes: 30))
            .toIso8601String(),
      );
      Future<CommunityPanelData> load({
        CommunityServerUploadClient? serverClient,
      }) async {
        calls++;
        return data;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CommunityUploadPanel(
                data: data,
                now: () => fixedNow,
                onUploadNow: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('신고 보내기가 멈춰 있어요'), findsOneWidget);
      await _expand(tester);
      expect(
        find.text('신고 보내기가 오래 멈춰 있어요. 지금 공유를 눌러 다시 시도해 주세요.'),
        findsOneWidget,
      );

      calls = 0;
      await _pumpHost(tester, loader: load);
      await tester.pumpAndSettle();
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 30));
      await tester.pumpAndSettle();
      expect(calls, 1);
    });
  });

  group('157/165 gate install and first sync guidance', () {
    testWidgets(
      'a panel mounted before the gate installs reloads its attestation issue (이슈 165)',
      (tester) async {
        final previous = CommunityWiring.gate;
        CommunityWiring.gate = null;
        final gate = _Gate();
        addTearDown(() {
          CommunityWiring.gate = previous;
          gate.dispose();
        });
        var calls = 0;
        const issue = AttestationIssue(
          code: 'device_integrity_failed',
          reason: 'device_integrity_failed',
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: CommunityUploadPanelHost(
                sharing: const UploadPanelSharingUnavailable(),
                showAttestationIssue: true,
                loader: ({serverClient}) async {
                  calls++;
                  return CommunityPanelData(
                    clientMode: false,
                    pending: 1,
                    attestationIssue: calls >= 2 ? issue : null,
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(calls, 1);
        // 시작 때 게이트가 없었어도, 설치되는 순간 구독하고 다시 읽는다.
        CommunityWiring.gate = gate;
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(calls, greaterThanOrEqualTo(2));
        // 설치된 게이트에 리스너가 실제로 붙었는지 직접 알림으로 확인한다.
        gate.notifyListeners();
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(calls, greaterThanOrEqualTo(3));
        await _expand(tester);
        expect(find.text(issue.message), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    testWidgets(
      'a real fresh install without report counts shows the first sync guidance '
      '(이슈 35)',
      (tester) async {
        await _pumpPanel(
          tester,
          const CommunityPanelData(
            clientMode: false,
            countsAreReports: false,
            hasSyncHistory: false,
          ),
          onOpenSync: () {},
        );
        expect(find.text('아직 동기화 기록이 없어요'), findsOneWidget);
        // 동기화 전에는 보낼 신고 건수 안내가 앞서지 않는다.
        expect(find.text('공유할 신고는 보낼 때 확인해요'), findsNothing);
        await _expand(tester);
        expect(
          find.text('동기화 화면에서 신고를 먼저 불러오면 공유할 신고가 준비돼요.'),
          findsOneWidget,
        );
        expect(find.text('동기화 화면으로 이동'), findsOneWidget);
      },
    );

    testWidgets(
      'a fresh install shows the first sync guidance without starting sync (이슈 35)',
      (tester) async {
        var opened = 0;
        SyncEngine.setRunningForTest(false);
        await _pumpPanel(
          tester,
          const CommunityPanelData(clientMode: false, hasSyncHistory: false),
          onOpenSync: () => opened++,
        );
        expect(find.text('아직 동기화 기록이 없어요'), findsOneWidget);
        // 렌더링만으로 동기화가 자동 시작되면 안 된다.
        expect(SyncEngine.isRunning, isFalse);
        await _expand(tester);
        expect(
          find.text('동기화 화면에서 신고를 먼저 불러오면 공유할 신고가 준비돼요.'),
          findsOneWidget,
        );
        expect(find.text('동기화 화면으로 이동'), findsOneWidget);
        await tester.tap(find.text('동기화 화면으로 이동'));
        await tester.pumpAndSettle();
        expect(opened, 1);
        expect(SyncEngine.isRunning, isFalse);
      },
    );

    testWidgets(
      'sync history or pending work keeps the normal rendering (이슈 35)',
      (tester) async {
        await _pumpPanel(
          tester,
          const CommunityPanelData(clientMode: false, hasSyncHistory: true),
        );
        expect(find.text('아직 동기화 기록이 없어요'), findsNothing);
        expect(find.text('보내기 대기 없음'), findsOneWidget);

        await _pumpPanel(
          tester,
          const CommunityPanelData(
            clientMode: false,
            hasSyncHistory: false,
            pending: 2,
          ),
        );
        expect(find.text('아직 동기화 기록이 없어요'), findsNothing);
        expect(find.text('보내기 대기 2건'), findsOneWidget);
      },
    );

    testWidgets(
      'loadCommunityPanelData reads hasSyncHistory from lastSyncTime (이슈 35)',
      (tester) async {
        final fixture = NormalSourceFixture();
        await tester.runAsync(() async {
          await fixture.open();
          await fixture.store.setMeta('db_incarnation', 'test-db-incarnation');
          await (await SharedPreferences.getInstance()).setString(
            AppPrefsKeys.appMode,
            AppMode.standalone.name,
          );
        });
        addTearDown(() async {
          await tester.runAsync(fixture.close);
        });
        final uploader = u.makeUploader(
          store: fixture.store,
          gate: u.FakeGate(),
          tokens: u.FakeTokens(),
          httpClient: MockClient((_) async => http.Response('{}', 200)),
        );
        final fresh = (await tester.runAsync(
          () => loadCommunityPanelData(
            uploaderForTest: uploader,
            lastSyncTime: () async => null,
          ),
        ))!;
        expect(fresh.hasSyncHistory, isFalse);
        final used = (await tester.runAsync(
          () => loadCommunityPanelData(
            uploaderForTest: uploader,
            lastSyncTime: () async => '2026-12-08T00:00:00Z',
          ),
        ))!;
        expect(used.hasSyncHistory, isTrue);
      },
    );
  });
}
