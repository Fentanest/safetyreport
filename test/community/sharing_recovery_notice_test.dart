// 막혔던 사용자의 안내 1회 카드: 과거 동의가 있으면 보인다. 확인하면 영속 의도를
// 남기고 공유 시작을 호출한다. 206·카카오 SDK 없이 가짜로 돈다.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/settings_screen.dart';
import 'package:safetyreport/widgets/sharing_recovery_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';
import '../support/pump_until.dart';

class _FakeGate extends CommunityGate {
  _FakeGate()
    : super(config: testAuthConfig(), configStatus: () => 'ok');

  bool enter = false;
  bool personal = true;
  String blockedState = 'verification_required';
  String? writerBlock;
  bool readFails = false;

  /// 게이트가 아직 확인 중인 상태(이슈 157).
  @override
  bool localCheckPending = false;
  @override
  bool isChecking = false;

  @override
  bool get canEnter => enter;

  @override
  GateState get state =>
      GateState(state: enter ? 'ok' : blockedState, canEnter: enter);

  @override
  String? get writerConnectionBlockCode => writerBlock;

  @override
  bool get personalAllowed => personal;

  CommunityAccountStatus? canned;

  @override
  CommunityAccountStatus? get lastStatus => canned;

  @override
  Future<bool> refreshAfterChange() async {
    if (readFails) return false;
    canned ??= CommunityAccountStatus.parse(statusJson());
    return true;
  }

  @override
  void startPolling() {}
}

class _FakeProvider extends ReportProvider {
  @override
  String get standaloneUsername => 'user1';

  @override
  AppMode get appMode => AppMode.standalone;
}

/// 동의 이력 조회·판정이 끝나 카드가 화면에 나올 때까지 기다린다.
Future<void> _settleCard(WidgetTester tester) async {
  await pumpUntil(
    tester,
    () => find
        .textContaining('이제 앱을 계속 사용할 수 있어요')
        .evaluate()
        .isNotEmpty,
    reason: '동의 이력이 있는 복구 카드 표시',
  );
}

/// 복구 안내 위젯의 `FutureBuilder<bool>`에 걸린 현재 판정 Future(`_visible`)가
/// 실제로 완료되고 그 결과가 화면에 반영될 때까지 기다린다.
/// (카드가 보이지 않아야 하는 경우에도 동의 이력 조회·판정이 끝난 뒤 단언하도록 보장한다.)
Future<void> _settleVisibility(WidgetTester tester) async {
  // 직전 notifyListeners() 등으로 예약된 setState가 새 Future를 FutureBuilder에
  // 반영한 뒤 관찰한다.
  await tester.pump();
  Future<bool>? tracked;
  var settled = false;
  await pumpUntil(
    tester,
    () {
      final builder = tester.widget<FutureBuilder<bool>>(
        find.descendant(
          of: find.byType(SharingRecoveryNotice),
          matching: find.byType(FutureBuilder<bool>),
        ),
      );
      final current = builder.future;
      if (current == null) return false;
      if (!identical(current, tracked)) {
        tracked = current;
        settled = false;
        current.whenComplete(() => settled = true);
        return false;
      }
      return settled && !tester.binding.hasScheduledFrame;
    },
    reason: '복구 안내 표시 여부 판정 완료',
  );
}

/// 확인을 누른 뒤 공유 시작 판정이 끝나 화면이 멈출 때까지 기다린다.
/// (결과마다 화면이 다르므로 특정 글자가 아니라 "더 그리지 않는 정지 상태"를 신호로 쓴다.)
Future<void> _settleConfirm(WidgetTester tester) async {
  var idle = 0;
  await pumpUntil(
    tester,
    () {
      idle = tester.binding.hasScheduledFrame ? 0 : idle + 1;
      return idle >= 2;
    },
    reason: '공유 시작 확인 처리 완료',
  );
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late Directory dir;
  late CommunityStore store;
  late _FakeGate gate;
  late _FakeProvider provider;
  late List<ShareUploadStartReason> reasons;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
    SharingScope.install(SharingStatusService());
    dir = await Directory.systemTemp.createTemp('recovery-card-');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    // setUp에서 미리 심는다(위젯 본문의 실제 I/O는 멈출 수 있다).
    await ConsentHistory(store).event(
      'fp',
      'ok',
      'server-status',
      status: {
        'consent': {'state': 'active'},
      },
      grant: 'grant-1',
    );
    gate = _FakeGate();
    addTearDown(gate.dispose);
    provider = _FakeProvider();
    addTearDown(provider.dispose);
    reasons = [];
    ShareUploadProgress progressFor(ShareUploadScope scope) =>
        ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.collecting,
          checkedReports: 10,
          completedReports: 4,
          pendingReports: 6,
          collectionComplete: false,
          updatedAt: DateTime.utc(2026, 11, 14),
        );
    SharingStarter.install(
      starter: (scope, {required reason}) async {
        reasons.add(reason);
        return progressFor(scope);
      },
    );
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Widget cardWithEvidence({
    bool complete = false,
    VoidCallback? onProgressRead,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ReportProvider>.value(value: provider),
        ChangeNotifierProvider<CommunityGate>.value(value: gate),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: SharingRecoveryNotice(
            store: store,
            sessionFingerprint: () async => 'fp',
            sessionOwnerId: () async => 'user-uuid-1',
            dbOwner: () async => '12345',
            localDatasetId: 'local-test',
            recordConsent: (_) async {},
            progressReader: (scope) async {
              onProgressRead?.call();
              return ShareUploadProgress(
                scope: scope,
                phase: complete
                    ? ShareUploadPhase.complete
                    : ShareUploadPhase.collecting,
                checkedReports: 10,
                completedReports: complete ? 10 : 4,
                pendingReports: complete ? 0 : 6,
                collectionComplete: complete,
                updatedAt: DateTime.utc(2026, 11, 14),
              );
            },
          ),
        ),
      ),
    );
  }

  testWidgets('shows the notice with past consent', (tester) async {
    await tester.pumpWidget(cardWithEvidence());
    await _settleCard(tester);
    expect(find.textContaining('이제 앱을 계속 사용할 수 있어요'), findsOneWidget);
    expect(find.byKey(const Key('sharingRecoveryConfirm')), findsOneWidget);
  });

  testWidgets('confirm without sharing asks to open setup', (tester) async {
    await tester.pumpWidget(cardWithEvidence());
    await _settleCard(tester);
    await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
    await _settleConfirm(tester);
    expect(reasons, isEmpty);
    expect(find.byKey(const Key('sharingRecoveryOpenSetup')), findsOneWidget);
  });

  testWidgets('confirm records intent and starts recovery', (tester) async {
    gate.enter = true;
    gate.canned = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(cardWithEvidence());
    await _settleCard(tester);
    await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
    await _settleConfirm(tester);
    expect(reasons, [ShareUploadStartReason.existingConsentRecoveryConfirmed]);
    // 확인 뒤에는 안내가 사라진다.
    expect(find.byKey(const Key('sharingRecoveryConfirm')), findsNothing);    await tester.pumpWidget(Container());
  });

  // 막힌 이유마다 카드가 실제로 할 일을 보인다(검수 제안 승인, 결과를 하나로 합치지 않는다).
  Future<void> confirmCard(WidgetTester tester) async {
    await tester.pumpWidget(cardWithEvidence());
    await _settleCard(tester);
    await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
    await _settleConfirm(tester);
  }

  testWidgets('no Safety Report login: says so and opens the re-login '
      'screen', (tester) async {
    gate.enter = true;
    gate.canned = CommunityAccountStatus.parse(statusJson());
    gate.writerBlock = 'official_account_required';
    await confirmCard(tester);
    expect(reasons, isEmpty, reason: '연결이 막혔으면 공유를 시작했다고 끝내지 않는다');
    expect(find.text('공유를 시작하려면 안전신문고 로그인이 필요해요.'), findsOneWidget);
    expect(find.byKey(const Key('sharingRecoveryOpenSetup')), findsNothing);
    final login = find.widgetWithText(FilledButton, '안전신문고 로그인하기');
    expect(login, findsOneWidget);
    await tester.tap(login);
    // 완료 신호: 열린 설정 화면과 재로그인 창이 그려질 때까지 프레임을 넘긴다.
    // (여기서 실시간 runAsync를 쓰면 시험에 없는 package_info 플러그인 호출이 드러난다.)
    await tester.pumpAndSettle();
    expect(find.byType(SettingsScreen), findsOneWidget, reason: '앱의 재로그인 화면');
    expect(
      find.text('안전신문고 재로그인'),
      findsOneWidget,
      reason: '열자마자 재로그인 창이 실제로 뜬다',
    );
    // 열린 설정 화면의 상태 확인 타이머를 흘려 보낸다.
    await tester.pumpWidget(Container());
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('consent needed again: says so and opens sharing setup', (
    tester,
  ) async {
    gate.blockedState = 'consent_required';
    await confirmCard(tester);
    expect(find.text('공유하려면 동의를 다시 확인해야 해요.'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '공유 설정으로 이동'), findsOneWidget);
    expect(find.text('안전신문고 로그인하기'), findsNothing);
  });

  testWidgets('blocked by an upload-connection conflict: shows that reason, '
      'not a start', (tester) async {
    gate.enter = true;
    gate.canned = CommunityAccountStatus.parse(statusJson());
    gate.writerBlock = 'writer_conflict';
    await confirmCard(tester);
    expect(reasons, isEmpty);
    expect(find.text('다른 휴대폰이 이 신고자 이름으로 공유하고 있어요.'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '공유 설정으로 이동'), findsOneWidget);
  });

  testWidgets('server not read: asks to press again and keeps the confirm '
      'button', (tester) async {
    gate.readFails = true;
    await confirmCard(tester);
    expect(find.text('지금은 서버를 확인하지 못했어요. 잠시 뒤 다시 눌러 주세요.'), findsOneWidget);
    expect(find.byKey(const Key('sharingRecoveryConfirm')), findsOneWidget);
    expect(find.byKey(const Key('sharingRecoveryOpenSetup')), findsNothing);
  });

  testWidgets('a gate still checking says so instead of the generic text', (
    tester,
  ) async {
    gate.blockedState = 'verification_required';
    await confirmCard(tester);
    expect(
      find.text(
        "공유 상태를 아직 확인하지 못했어요. 다시 눌러도 계속되면 설정의 '버그 제보하기'로 알려 주세요.",
      ),
      findsOneWidget,
    );
    expect(find.textContaining('지금은 공유를 시작할 수 없는 상태예요'), findsNothing);
  });

  // 업데이트 직후 게이트가 확인 중이면 과거 동의 이력만으로 복구 카드를 띄우지 않는다(이슈 157).
  for (final stillChecking in ['localCheckPending', 'isChecking']) {
    testWidgets('$stillChecking hides the recovery card despite past consent', (
      tester,
    ) async {
      if (stillChecking == 'localCheckPending') {
        gate.localCheckPending = true;
      } else {
        gate.isChecking = true;
      }
      var progressReads = 0;
      await tester.pumpWidget(
        cardWithEvidence(
          complete: true,
          onProgressRead: () => progressReads++,
        ),
      );
      await _settleVisibility(tester);
      expect(find.textContaining('이제 앱을 계속 사용할 수 있어요'), findsNothing);
      expect(find.byKey(const Key('sharingRecoveryConfirm')), findsNothing);

      // 확인이 끝나 정상 공유로 바뀌어도 카드는 나타나지 않는다.
      // (progressReader 호출로 동의 이력 조회·판정이 끝까지 실행됐음을 확인한다.)
      gate.localCheckPending = false;
      gate.isChecking = false;
      gate.enter = true;
      gate.canned = CommunityAccountStatus.parse(statusJson());
      gate.notifyListeners();
      await _settleVisibility(tester);
      expect(progressReads, greaterThan(0));
      expect(find.textContaining('이제 앱을 계속 사용할 수 있어요'), findsNothing);

      // 대조군: 확인이 끝났고 공유 미진입 상태가 되면 같은 동의 이력으로 카드가 나타난다.
      gate.enter = false;
      gate.notifyListeners();
      await _settleCard(tester);
      expect(find.textContaining('이제 앱을 계속 사용할 수 있어요'), findsOneWidget);
      expect(find.byKey(const Key('sharingRecoveryConfirm')), findsOneWidget);
    });
  }
}
