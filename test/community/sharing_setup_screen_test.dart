// 지도 공유 설정 화면: 206 로그인 → 주인 대조 → 동의문 → 최종 동의 → 공유 시작.
// 206·카카오 SDK 없이 가짜로 돈다. 각 단계의 실패는 이 화면에만 보인다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/sharing_job_writes.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/community/sharing/first_share_confirmation.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_recovery.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart'
    hide ShareProgressReader;
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/v3/normal_observation.dart'
    show normalContributor;
import 'package:safetyreport/providers/report_provider.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';

import '../support/kakao_owner.dart';
import '../support/pump_until.dart';
import 'auth/auth_fence_fixture.dart';
import 'fake_account.dart';

class _DirectRecoverGate implements CommunityGate {
  _DirectRecoverGate(this.scope);
  final ShareUploadScope scope;

  @override
  Future<ShareUploadScope?> recoverFirstShare(
    CommunityStore store,
    FirstShareConfirmation pending,
  ) async {
    final current = await FirstShareConfirmation.read(store);
    return current != null && current.id == pending.id ? scope : null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected_gate_call:${invocation.memberName}');
}

class _FakeGate extends CommunityGate {
  _FakeGate({required CommunityAccountClient client, super.store})
    : super(
        config: testAuthConfig(),
        accountClient: client,
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'user1',
      );

  bool enter = false;
  CommunityAccountStatus? cannedStatus;
  int refreshCalls = 0;
  bool failRecord = false;
  bool outstanding = false;
  GateState? decision;
  bool otherPhoneSharing = false;
  bool thisPhoneSharing = false;
  int registrations = 0;
  int proofCalls = 0;
  bool _conflict = false;
  TakeoverOutcome? forcedOutcome;

  @override
  WriterConflict? get writerConflict => _conflict
      ? const WriterConflict(
          deviceLabel: 'other phone', platform: 'android',
          sourceApp: 'safetyreport-mobile', createdAt: '',
        )
      : null;

  @override
  Future<WriterConflict?> prepareTakeoverTarget() async => writerConflict;

  @override
  Future<bool> hasPendingTakeover() async => false;

  @override
  Future<TakeoverOutcome> requestTakeoverOutcome({
    WriterConflict? expected,
    Future<bool> Function()? confirmationCurrent,
    Future<String?> Function(String?)? onBeforeSend,
  }) async {
    expect(otherPhoneSharing, isTrue);
    proofCalls++;
    await onBeforeSend?.call(null);
    if (forcedOutcome != null) return forcedOutcome!;
    registrations++;
    thisPhoneSharing = true;
    otherPhoneSharing = false;
    _conflict = false;
    return TakeoverOutcome.succeeded;
  }

  @override
  GateState get state => decision ?? super.state;

  @override
  bool get canEnter => enter;

  @override
  CommunityAccountStatus? get lastStatus => cannedStatus;

  @override
  Future<bool> refreshAfterChange() async {
    refreshCalls++;
    enter = decision?.canEnter ?? true;
    cannedStatus ??= CommunityAccountStatus.parse(statusJson());
    return true;
  }

  @override
  Future<void> recordConsentAccepted() async {
    if (failRecord) throw StateError('consent record failed');
  }

  @override
  bool get consentRecordOutstanding => outstanding;

  @override
  Future<bool> refreshForSharingStart() async {
    if (otherPhoneSharing) {
      _conflict = true;
    } else if (!thisPhoneSharing) {
      registrations++;
      thisPhoneSharing = true;
    }
    return refreshAfterChange();
  }

  @override
  Future<ReconfirmationResult?> continuePendingReconfirmation() async => null;

  @override
  void startPolling() {}
}

/// 연결된 세션의 서버 사용자 UUID와 세션 지문을 서로 다른 값으로 준다(저장소 I/O 없음).
/// 화면은 이 서비스의 기본 경로(`sessionUserId`)로 owner를 읽어야 한다.
class _SessionAuth extends StubAuthService {
  @override
  Future<ExternalAuthSession?> externalAuthSession() async {
    final owner = await sessionUserId();
    if (owner == null) return null;
    return ExternalAuthSession(
      ownerId: owner,
      loginInstance: 'fixture-login',
      usable: state.value.phase == CommunityAccountPhase.connected,
    );
  }

  @override
  Future<String?> sessionUserId() async =>
      state.value.phase == CommunityAccountPhase.disconnected
      ? null
      : 'user-uuid-1';
}

class _ObservedSessionTransitions extends ControllerSessionTransitions {
  _ObservedSessionTransitions(super.controller);

  Future<void> Function()? beforeApply;
  int attempts = 0;
  int effects = 0;

  @override
  Future<void> apply(
    AuthSessionChange change, {
    required Future<void> Function() effect,
    required Future<ExternalAuthSession?> Function() readSession,
    Future<bool> Function()? beforeBegin,
  }) async {
    attempts++;
    await beforeApply?.call();
    await super.apply(
      change,
      effect: () async {
        effects++;
        await effect();
      },
      readSession: readSession,
      beforeBegin: beforeBegin,
    );
  }
}

class _FakeProvider extends ReportProvider {
  @override
  String get standaloneUsername => 'user1';
}

ShareUploadProgress _progress(ShareUploadScope scope) => ShareUploadProgress(
  scope: scope,
  phase: ShareUploadPhase.collecting,
  checkedReports: 10,
  completedReports: 4,
  pendingReports: 6,
  collectionComplete: false,
  updatedAt: DateTime.utc(2026, 11, 14),
);

/// 공유 설정 화면의 비동기 조회·판정이 끝나 더 그리지 않는 정지 상태를 기다린다.
/// (결과마다 화면이 달라 특정 글자를 완료 신호로 쓸 수 없다. 진행 표시나 예약된
/// 프레임이 남아 있으면 아직 도는 중으로 본다.)
Future<void> _settle(WidgetTester tester) async {
  var idle = 0;
  await pumpUntil(
    tester,
    () {
      final busy =
          tester.binding.hasScheduledFrame ||
          find.byType(CircularProgressIndicator).evaluate().isNotEmpty ||
          find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
      idle = busy ? 0 : idle + 1;
      return idle >= 2;
    },
    reason: '공유 설정 화면의 비동기 작업 완료',
  );
}

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late _SessionAuth auth;
  late FakeAccountServer server;
  late Directory dir;
  late CommunityStore store;
  late _FakeGate gate;
  late _FakeProvider provider;
  late List<(ShareUploadScope, ShareUploadStartReason)> starts;
  late int progressReads;
  late List<Map<String, dynamic>> diagnostics;

  setUp(() async {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    SharingScope.resetForTest();
    SharingStarter.resetForTest();
    SharingScope.install(SharingStatusService());
    auth = _SessionAuth()..kakaoId = '12345'..setPhase(CommunityAccountPhase.disconnected);
    server = FakeAccountServer(status: () => statusJson(consentState: 'none'));
    dir = await Directory.systemTemp.createTemp('sharing-setup-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      scopeRoot: '${'${dir.path}/community.db'}.scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    gate = _FakeGate(client: server.accountClient(), store: store);
    addTearDown(gate.dispose);
    provider = _FakeProvider();
    addTearDown(provider.dispose);
    starts = [];
    progressReads = 0;
    final previousSink = RuntimeDiagnostics.sink;
    diagnostics = [];
    RuntimeDiagnostics.sink = (line) {
      final entry =
          jsonDecode(line.substring(RuntimeDiagnostics.tag.length + 1))
              as Map<String, dynamic>;
      if (entry['event'] == 'shareStart') diagnostics.add(entry);
    };
    addTearDown(() => RuntimeDiagnostics.sink = previousSink);
  });

  tearDown(() async {
    try {
      await CommunityStore.closeForTest('${dir.path}/community.db');
    } catch (_) {}
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  Widget app({
    bool useStarter = true,
    bool useProgressReader = true,
    bool nullStarter = false,
    Object? starterError,
    GateState? decisionAtStarter,
    ShareUploadStarter? starter,
    ShareProgressReader? progressReader,
    ShareUploadProgress Function(ShareUploadScope)? progressFor,
    Future<String?> Function()? dbOwner,
    String? officialUsername,
    bool useAccountClient = true,
    CommunityAuthService? authOverride,
    CommunityStore? storeOverride,
    DirectKakaoOwner? localOwner,
    Future<String> Function(CommunityPolicy)? proofBuilder,
    Future<void> Function(BuildContext, {required bool relogin})? openSettings,
  }) {
    return MultiProvider(
      providers: [
        ChangeNotifierProvider<ReportProvider>.value(value: provider),
        ChangeNotifierProvider<CommunityGate>.value(value: gate),
      ],
      child: MaterialApp(
        home: SharingSetupScreen(
          gate: gate,
          auth: authOverride ?? auth,
          localOwner: localOwner,
          accountClient: useAccountClient ? server.accountClient() : null,
          store: storeOverride ?? store,
          proofBuilder: proofBuilder ?? (_) async => 'test-proof',
          recordConsent: (_) async {},
          starter: starter ?? (nullStarter
              ? (scope, {required reason}) async => null
              : useStarter
              ? (scope, {required reason}) async {
                  if (starterError != null) {
                    gate.decision = decisionAtStarter;
                    throw starterError;
                  }
                  starts.add((scope, reason));
                  return _progress(scope);
                }
              : null),
          progressReader: progressReader ?? (useProgressReader
              ? (scope) async {
                  progressReads++;
                  return progressFor?.call(scope) ?? _progress(scope);
                }
              : null),
          openSettings: openSettings,
          dbOwner: dbOwner ?? () async => '12345',
          officialUsername: officialUsername ?? 'user1',
          localDatasetId: () async => 'local-test',
        ),
      ),
    );
  }

  testWidgets('disconnected start shows intro and makes no 206 calls', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('공유 설정 계속하기'), findsOneWidget);
    expect(find.text('공유하지 않아도 앱을 계속 쓸 수 있어요.'), findsOneWidget);
    expect(server.requests, isEmpty);
  });

  testWidgets(
    'sharing setup leaves an ordinary account candidate to its confirmation flow',
    (tester) async {
      auth.state.value = CommunityAuthState(
        CommunityAccountPhase.confirmRequired,
        candidate: const CommunityCandidate(
          displayName: '다른 계정',
          hasEmail: false,
          isDifferentAccount: false,
          kakaoId: '99999',
        ),
      );
      await tester.pumpWidget(app());
      await _settle(tester);
      expect(find.text('공유 설정 계속하기'), findsOneWidget);
      expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(auth.state.value.candidate, isNotNull);
      expect(server.requests, isEmpty);
    },
  );

  Future<(CommunityAuthService, DirectKakaoOwner, FakeDirectKakaoBackend)>
  sharingCandidateAuth({
    AuthSessionTransitions? transitions,
    void Function()? onExchange,
    void Function()? onBrowser,
  }) async {
    final originalOwner = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(memberId: 12345),
      nativeAppKey: 'test-key',
    );
    final candidate = await originalOwner.verify(
      interaction: acceptTestOwner,
      current: () => true,
    ) as LocalOwnerVerified;
    expect(
      await originalOwner.accept(candidate, current: () async => true),
      isTrue,
    );

    final backend = FakeDirectKakaoBackend();
    final restartedOwner = DirectKakaoOwner(
      backend: backend,
      nativeAppKey: 'test-key',
    );
    final realAuth = CommunityAuthService(
      config: testAuthConfig(),
      sessionTransitions: transitions,
      client: MockClient((request) async {
        if (request.url.path == '/auth/v1/token' &&
            request.url.queryParameters['grant_type'] == 'id_token') {
          onExchange?.call();
          return http.Response(
            jsonEncode({
              'access_token': 'sharing-fixture',
              'refresh_token': 'refresh-fixture',
              'expires_in': 3600,
            }),
            200,
          );
        }
        if (request.url.path == '/auth/v1/user') {
          return http.Response(
            jsonEncode({
              'id': 'fixture-user',
              'identities': [
                {
                  'provider': 'kakao',
                  'identity_data': {'sub': '12345'},
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/auth/v1/logout') {
          return http.Response('', 204);
        }
        fail('unexpected shared auth route');
      }),
      launcher: (_) async {
        onBrowser?.call();
        return false;
      },
    );
    return (realAuth, restartedOwner, backend);
  }

  testWidgets(
    'accepted owner enters sharing consent with zero further login screens',
    (tester) async {
      server.client.close();
      server = FakeAccountServer(
        status: () => statusJson(consentState: 'revoked'),
      );
      var browserStarts = 0;
      var exchanges = 0;
      final (realAuth, restartedOwner, backend) = await sharingCandidateAuth(
        onExchange: () => exchanges++,
        onBrowser: () => browserStarts++,
      );
      await tester.pumpWidget(
        app(authOverride: realAuth, localOwner: restartedOwner),
      );
      await tester.pumpAndSettle();
      expect(exchanges, 0);
      await tester.tap(find.byKey(const Key('sharingSetupLogin')));
      await _settle(tester);
      expect(exchanges, 1);
      expect(browserStarts, 0);
      expect(backend.attempts.length, 0);
      expect(find.text('카카오계정 직접 입력'), findsNothing);
      expect(find.text('카카오톡으로 로그인'), findsNothing);
      expect(find.text('다시 로그인'), findsNothing);
      expect(find.byKey(const Key('sharingSetupConsent')), findsOneWidget);
    },
  );

  for (final (scenario, existing, late, unrelated) in [
    ('existing consent', true, false, false),
    ('new consent', false, false, false),
    ('late sync owner', true, true, false),
    ('unrelated auth rejection', true, true, true),
  ]) {
    testWidgets('B21 sharing confirmation with $scenario', (tester) async {
      await tester.runAsync(() async {
        final fence = FenceFixture()
          ..factory = databaseFactoryFfiNoIsolate
          ..session = null;
        await fence.open(seed: false);
        addTearDown(fence.close);
        final transitions = _ObservedSessionTransitions(fence.controller);
        final (realAuth, localOwner, _) = await sharingCandidateAuth(
          transitions: transitions,
        );
        server.statusFn = existing
            ? statusJson
            : () => statusJson(consentState: 'revoked');
        server.onConsent = () => server.statusFn = statusJson;
        gate.otherPhoneSharing = existing;
        Future<void> pumpUntil(bool Function() ready) async {
          final waiting = Stopwatch()..start();
          do {
            await tester.pump(const Duration(milliseconds: 10));
            if (ready()) return;
            if (waiting.elapsed > const Duration(seconds: 5)) {
              final screen = tester
                  .widgetList<Text>(find.byType(Text))
                  .map((text) => text.data)
                  .join(' / ');
              fail('sharing screen did not settle: $screen, $diagnostics');
            }
            await Future<void>.delayed(const Duration(milliseconds: 10));
          } while (true);
        }

        var proofs = 0;
        await tester.pumpWidget(app(
          authOverride: realAuth,
          localOwner: localOwner,
          proofBuilder: (_) async {
            proofs++;
            return 'test-proof';
          },
        ));
        final login = find.byKey(const Key('sharingSetupLogin'));
        await pumpUntil(() => login.evaluate().isNotEmpty);
        await tester.tap(login);

        final confirm = find.byKey(Key(
          existing ? 'sharingRecoveryConfirm' : 'sharingSetupConsent',
        ));
        await pumpUntil(() => confirm.evaluate().isNotEmpty);
        if (!existing) {
          await tester.tap(find.byType(CheckboxListTile));
        }
        bool canConfirm() =>
            tester.widgetList<FilledButton>(confirm).firstOrNull?.onPressed != null;
        await pumpUntil(canConfirm);

        final release = Completer<void>();
        Future<bool>? sync;
        Future<void> startSync() async {
          final entered = Completer<void>();
          sync = SyncOperationAdmission.runPersonal(
            () async {
              SyncEngine.setRunningForTest(true);
              entered.complete();
              await release.future;
              return true;
            },
            false,
            openStore: () async => fence.store,
          );
          await Future.any([
            entered.future,
            sync!.then((_) => fail('sync admission ended before the test released it')),
          ]);
          expect(SyncOperationAdmission.hasOwner, isTrue);
        }

        Future<void> finishSync() async {
          if (!release.isCompleted) release.complete();
          try {
            await sync;
          } finally {
            SyncEngine.setRunningForTest(false);
          }
        }

        if (late) {
          transitions.beforeApply = () async {
            transitions.beforeApply = null;
            await startSync();
            if (unrelated) {
              throw const AuthTransitionRequired(
                ExternalAuthSession(usable: false),
              );
            }
          };
        } else {
          await startSync();
        }

        final transferDialog = find.text('이 휴대폰으로 공유를 옮길까요?');
        Future<void> pressConfirm() async {
          await tester.tap(confirm);
          await pumpUntil(
            () => canConfirm() ||
                transferDialog.evaluate().isNotEmpty ||
                starts.isNotEmpty,
          );
        }

        try {
          await pressConfirm();
          final guidance = find.text(
            '동기화 중에는 공유를 시작할 수 없어요. 동기화가 끝난 뒤 다시 눌러 주세요.',
          );
          expect(guidance, unrelated ? findsNothing : findsOneWidget);
          expect(
            find.textContaining('공유 시작을 마치지 못했어요.'),
            unrelated ? findsOneWidget : findsNothing,
          );
          if (late) {
            expect(diagnostics.single['code'], 'AuthTransitionRequired');
            expect(diagnostics.single['phase'], 'share_start_session');
          }
          expect(fence.protection.enters, 0);
          expect(transitions.effects, 0);
          expect(transitions.attempts, late ? 1 : 0);
          expect(gate.registrations, 0);
          expect(starts, isEmpty);
          expect(proofs, 0);
          expect(server.requests.where((r) => r.url.path.endsWith('/consent')), isEmpty);
          final prefs = await SharedPreferences.getInstance();
          if (!late) {
            expect(prefs.getBool(AppPrefsKeys.sharingSelected), isNot(true));
            await pressConfirm();
            expect(guidance, findsOneWidget);
            expect(transitions.attempts, 0);
            expect(proofs, 0);
            expect(server.requests.where((r) => r.url.path.endsWith('/consent')), isEmpty);
          }

          await finishSync();
          expect(await sync, isTrue);
          expect(SyncOperationAdmission.hasOwner, isFalse);
          await pressConfirm();
          expect(guidance, findsNothing);
          expect(transitions.effects, 1, reason: '$diagnostics');
          expect(fence.protection.enters, 1);
          if (existing) {
            expect(transferDialog, findsOneWidget);
            expect(starts, isEmpty);
            await tester.tap(find.text('취소'));
            // 이 시험 본문은 이미 runAsync 안이다(중첩 runAsync 금지). 전송 취소
            // 대화상자가 닫히는 것은 프레임 정지로 확인한다.
            await tester.pumpAndSettle();
          } else {
            expect(proofs, 1);
            expect(starts, hasLength(1));
          }
        } finally {
          await finishSync();
          await tester.pumpWidget(Container());
        }
      });
    });
  }

  testWidgets('match confirms and consent starts sharing with scope', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    await tester.pumpWidget(app());
    await _settle(tester);
    // 동의문이 보인다(버튼을 누른 뒤이므로 조회해도 된다).
    final shown = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? '')
        .where((d) => d.isNotEmpty)
        .join(' || ');
    expect(shown, contains('최종 동의하고 공유 시작'), reason: 'SCREEN: $shown');

    await tester.tap(find.byType(CheckboxListTile));
    await _settle(tester);
    final consentButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '최종 동의하고 공유 시작'),
    );
    expect(
      consentButton.onPressed,
      isNotNull,
      reason: '동의 체크 뒤 버튼이 켜져야 한다',
    );
    await tester.tap(find.text('최종 동의하고 공유 시작'));
    await _settle(tester);

    final after = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? '')
        .where((d) => d.isNotEmpty)
        .join(' || ');
    expect(starts, hasLength(1), reason: 'AFTER: $after');
    expect(starts.single.$2, ShareUploadStartReason.consentGranted);
    final scope = starts.single.$1;
    // 계약: ownerId는 서버 사용자 UUID다. 세션 지문과 다른 값이다.
    expect(scope.ownerId, 'user-uuid-1');
    expect(scope.ownerId, isNot('fp-32hex'));
    expect(scope.consentGrantId, isNotEmpty);
    expect(scope.datasetKey, isNotEmpty);
    expect(scope.localDatasetId, isNotEmpty);
    // 진행 표시: 확인 N / 완료 M / 대기 K를 따로 보인다.
    expect(find.textContaining('신고 확인 10건'), findsOneWidget);
    expect(find.textContaining('서버 보관 완료 4건'), findsOneWidget);
    expect(find.textContaining('지도 공개 0건'), findsOneWidget);
    expect(find.textContaining('전송 대기 6건'), findsOneWidget);
    expect(find.byKey(const Key('sharingSetupOpenMap')), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(AppPrefsKeys.sharingSelected), isTrue);
    await tester.pumpWidget(Container());
  });

  for (final scenario in ['move', 'cancel', 'no writer', 'this phone']) {
    testWidgets('existing consent: $scenario', (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      server.statusFn = statusJson;
      gate.otherPhoneSharing = scenario == 'move' || scenario == 'cancel';
      gate.thisPhoneSharing = scenario == 'this phone';

      await tester.pumpWidget(app());
      await _settle(tester);
      await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
      await _settle(tester);
      final dialog = find.text('이 휴대폰으로 공유를 옮길까요?');
      if (gate.otherPhoneSharing) {
        expect(dialog, findsOneWidget);
        expect(gate.registrations, 0);
        expect(starts, isEmpty);
        await tester.tap(find.text(scenario == 'move' ? '옮기기' : '취소'));
        await _settle(tester);
      }
      expect(dialog, findsNothing);
      final cancelled = scenario == 'cancel';
      expect(gate.proofCalls, scenario == 'move' ? 1 : 0);
      expect(gate.otherPhoneSharing, cancelled);
      expect(gate.thisPhoneSharing, !cancelled);
      expect(gate.registrations, cancelled || scenario == 'this phone' ? 0 : 1);
      expect(starts, hasLength(cancelled ? 0 : 1));
      await tester.pumpWidget(Container());
    });
  }

  for (final (outcome, expectChecking) in [
    (TakeoverOutcome.ambiguousAfterSend, true),
    (TakeoverOutcome.rejectedBeforeCommit, false),
  ]) {
    testWidgets('takeover $outcome with an empty notice is worded by outcome', (
      tester,
    ) async {
      auth.setPhase(CommunityAccountPhase.connected);
      server.statusFn = statusJson;
      gate.otherPhoneSharing = true;
      gate.forcedOutcome = outcome;
      await tester.pumpWidget(app());
      await _settle(tester);
      await tester.tap(find.byKey(const Key('sharingRecoveryConfirm')));
      await _settle(tester);
      await tester.tap(find.text('옮기기'));
      await _settle(tester);
      expect(gate.notice, isNull);
      expect(
        find.text(takeoverCheckingMessage),
        expectChecking ? findsOneWidget : findsNothing,
      );
      expect(
        find.textContaining('다시 연결하지 못했어요'),
        expectChecking ? findsNothing : findsOneWidget,
      );
      expect(starts, isEmpty);
      await tester.pumpWidget(Container());
    });
  }

  testWidgets('consent works through the gate account client fallback', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    await tester.pumpWidget(
      app(useAccountClient: false),
    );
    await _settle(tester);
    await tester.tap(find.byType(CheckboxListTile));
    await _settle(tester);
    await tester.tap(find.text('최종 동의하고 공유 시작'));
    await _settle(tester);
    expect(starts, hasLength(1));
    expect(starts.single.$2, ShareUploadStartReason.consentGranted);
    await tester.pumpWidget(Container());
  });

  testWidgets('without a starter the screen never fakes success', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    await tester.pumpWidget(
      app(useStarter: false, useProgressReader: false),
    );
    await _settle(tester);
    await tester.tap(find.byType(CheckboxListTile));
    await _settle(tester);
    await tester.tap(find.text('최종 동의하고 공유 시작'));
    await _settle(tester);
    expect(starts, isEmpty);
    expect(find.textContaining('준비하고 있어요'), findsOneWidget);
    expect(find.textContaining('신고 확인'), findsNothing);
  });

  Future<CommunityStore> openLocalFfiStore(String tag) async {
    final path = '${dir.path}/$tag.db';
    final local = await CommunityStore.open(
      scopeRoot: '$path.scope',
      path: path,
      factory: databaseFactoryFfiNoIsolate,
    );
    addTearDown(() async {
      try {
        await CommunityStore.closeForTest(path);
      } catch (_) {}
    });
    return local;
  }

  Future<void> waitInRunAsync(
    WidgetTester tester,
    bool Function() ready, {
    required String reason,
  }) async {
    final waiting = Stopwatch()..start();
    while (true) {
      await tester.pump(const Duration(milliseconds: 10));
      if (ready()) return;
      if (waiting.elapsed > const Duration(seconds: 10)) {
        fail('Timed out waiting for $reason');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> settleInRunAsync(WidgetTester tester) async {
    var idle = 0;
    await waitInRunAsync(
      tester,
      () {
        final busy =
            tester.binding.hasScheduledFrame ||
            find.byType(CircularProgressIndicator).evaluate().isNotEmpty ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
        idle = busy ? 0 : idle + 1;
        return idle >= 2;
      },
      reason: '공유 설정 화면의 비동기 작업 완료',
    );
  }

  testWidgets(
    'share start joins the job the recovery path already created during the writer move',
    (tester) async {
      await tester.runAsync(() async {
        auth.setPhase(CommunityAccountPhase.connected);
        final localStore = await openLocalFfiStore('scenario1');
        final scope = ShareUploadScope(
          projectNamespace: projectNamespace(testAuthConfig().supabaseUrl),
          ownerId: 'user-uuid-1',
          datasetKey: datasetKeyForOfficialId('user1'),
          localDatasetId: 'local-test',
          consentGrantId: 'grant-1',
        );
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
          verifyRecoveredStart: (scope, tx) =>
              FirstShareConfirmation.mayCreateJob(localStore, tx, scope),
        );
        final sharing = SharingStatusService(
          serverCheck: () async => SharingServerDecision.allowed,
        );
        SharingScope.install(sharing);
        final collectEntered = Completer<void>();
        final collectRelease = Completer<void>();
        final reportedFailures = <Object>[];
        await sharing.markSharingSelected();
        await localStore.setMeta('local_dataset_id', 'local-test');
        await localStore.setMeta(
          'db_incarnation',
          '77777777-7777-4777-8777-777777777777',
        );
        await localStore.setContext({
          'dataset_key': scope.datasetKey,
          'contributor_fingerprint': normalContributor(scope.ownerId),
          'connection_id': '55555555-5555-4555-8555-555555555555',
          'consent_grant_id': scope.consentGrantId,
          'writer_epoch': 7,
          'policy_version': 'test',
        });
        await FirstShareConfirmation.remember(
          localStore,
          scope,
          login: 'fixture-login',
          current: () => true,
          writer: (
            connection: '55555555-5555-4555-8555-555555555555',
            epoch: 7,
          ),
        );
        final uploads = PersistentShareUploadService(
          jobs: jobs,
          sharing: sharing,
          currentScope: () async => scope,
          collect: (_, _) async {
            final outcome = await SyncOperationAdmission.runPersonal<
                ShareCollectionOutcome?>(
              () async {
                if (!collectEntered.isCompleted) collectEntered.complete();
                await collectRelease.future;
                return const ShareCollectionOutcome(complete: true);
              },
              null,
              openStore: () async => localStore,
            );
            return outcome ??
                const ShareCollectionOutcome(
                  complete: false,
                  waitReason: ShareUploadWaitReason.otherSyncRunning,
                );
          },
          progress: (scope, job) =>
              readShareJobProgress(db: localStore.db, scope: scope, job: job),
          scheduleExistingWake: (_, _) async {},
          reportFailure: (error, _) => reportedFailures.add(error),
        );
        try {
          // 옮기기 성공 직후 회수 경로가 먼저 D206 작업을 열고 collect가 개인 입장을 쥔다.
          final recoveryGate = _DirectRecoverGate(scope);
          await SharingRecovery.recoverFirstJob(
            gate: recoveryGate,
            store: localStore,
            uploads: uploads,
            current: () => true,
          );
          await collectEntered.future.timeout(const Duration(seconds: 5));

          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              starter: (scope, {required reason}) =>
                  uploads.startOrResume(scope, reason: reason),
              progressReader: uploads.readProgress,
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);

          // 이미 있는 같은 작업에 합류했으므로 대기·실패 없이 진행 화면이다.
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);
          expect(find.textContaining('sharing_job_admission_busy'), findsNothing);
          expect(find.text('신고를 확인하고 있어요'), findsOneWidget);
          expect(diagnostics, isEmpty);
          expect(SyncOperationAdmission.hasOwner, isTrue);

          collectRelease.complete();
          await uploads.idle();
          expect(reportedFailures, isEmpty);
          final job = await jobs.read(scope);
          expect(job?['created_reason'], 'recoverConfirmedStart');
          expect(job?['collection_complete'], isTrue);
          await tester.pumpWidget(Container());
        } finally {
          if (!collectRelease.isCompleted) collectRelease.complete();
          await uploads.idle();
        }
      });
    },
  );

  testWidgets(
    'first start during an unrelated sync waits and resumes by itself',
    (tester) async {
      await tester.runAsync(() async {
        auth.setPhase(CommunityAccountPhase.connected);
        final localStore = await openLocalFfiStore('scenario3');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final stopEngine = Completer<void>();
        final releaseOwner = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          SyncEngine.setRunningForTest(true);
          entered.complete();
          await stopEngine.future;
          SyncEngine.setRunningForTest(false);
          await releaseOwner.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));

          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              starter: (scope, {required reason}) async {
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);

          expect(
            find.text('동기화가 끝나면 이어서 공유를 시작해요.'),
            findsOneWidget,
          );
          expect(find.textContaining('공유 시작을 마치지 못했어요'), findsNothing);
          expect(find.textContaining('sharing_job_admission_busy'), findsNothing);
          expect(find.textContaining('신고를 확인하고'), findsNothing);
          expect(diagnostics, isEmpty);
          final confirmButton = tester.widget<FilledButton>(
            find.byKey(const Key('sharingRecoveryConfirm')),
          );
          expect(confirmButton.onPressed, isNull);

          // SyncEngine._running turns false first while runPersonal still owns.
          // The screen must remain waiting until ownerChanges also fires.
          stopEngine.complete();
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          expect(SyncEngine.isRunning, isFalse);
          expect(SyncOperationAdmission.hasOwner, isTrue);
          expect(
            find.text('동기화가 끝나면 이어서 공유를 시작해요.'),
            findsOneWidget,
          );

          releaseOwner.complete();
          await holding;
          await waitInRunAsync(
            tester,
            () => find.text('신고를 확인하고 있어요').evaluate().isNotEmpty,
            reason: '동기화가 끝난 뒤 자동으로 시작',
          );
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);
          await tester.pumpWidget(Container());
        } finally {
          SyncEngine.setRunningForTest(false);
          if (!stopEngine.isCompleted) stopEngine.complete();
          if (!releaseOwner.isCompleted) releaseOwner.complete();
          await holding;
        }
      });
    },
  );

  testWidgets(
    'auth disconnect cancels sync wait and prevents stale retry after sync ends',
    (tester) async {
      await tester.runAsync(() async {
        auth.setPhase(CommunityAccountPhase.connected);
        final localStore = await openLocalFfiStore('scenario3-auth');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          entered.complete();
          await release.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));

          var starterCalls = 0;
          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              starter: (scope, {required reason}) async {
                starterCalls++;
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);

          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);
          expect(starterCalls, 1);

          // Auth state disconnects while waiting: wait notice must clear immediately.
          auth.setPhase(CommunityAccountPhase.disconnected);
          await settleInRunAsync(tester);
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);

          // Releasing sync afterwards must NOT retry the cancelled start.
          release.complete();
          await holding;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
          expect(starterCalls, 1);
          expect(find.text('신고를 확인하고 있어요'), findsNothing);
          await tester.pumpWidget(Container());
        } finally {
          if (!release.isCompleted) release.complete();
          await holding;
        }
      });
    },
  );

  testWidgets(
    'disposing screen while waiting for sync removes listeners cleanly',
    (tester) async {
      await tester.runAsync(() async {
        auth.setPhase(CommunityAccountPhase.connected);
        final localStore = await openLocalFfiStore('scenario3-dispose');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          entered.complete();
          await release.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));

          var starterCalls = 0;
          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              starter: (scope, {required reason}) async {
                starterCalls++;
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);

          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);
          expect(starterCalls, 1);

          // Screen closes while sync is still running; dispose removes listeners.
          await tester.pumpWidget(Container());
          await tester.pump();

          release.complete();
          await holding;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(starterCalls, 1);
        } finally {
          if (!release.isCompleted) release.complete();
          await holding;
        }
      });
    },
  );

  testWidgets(
    'in-flight sync-wait retry ignores same-account auth tick and completes',
    (tester) async {
      await tester.runAsync(() async {
        auth.state.value = const CommunityAuthState(
          CommunityAccountPhase.connected,
          settledSessionStamp: 'stamp-A',
        );
        final localStore = await openLocalFfiStore('scenario3-inflight-same');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final retryEntered = Completer<void>();
        final retryRelease = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          entered.complete();
          await release.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          var calls = 0;
          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              starter: (scope, {required reason}) async {
                calls++;
                if (calls == 2) {
                  retryEntered.complete();
                  await retryRelease.future;
                }
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);

          release.complete();
          await holding;
          await retryEntered.future.timeout(const Duration(seconds: 5));

          // Same-account notification while retry is in flight must NOT cancel it.
          auth.state.value = const CommunityAuthState(
            CommunityAccountPhase.connected,
            settledSessionStamp: 'stamp-A',
            noticeSerial: 1,
          );
          await tester.pump();
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);

          retryRelease.complete();
          await waitInRunAsync(
            tester,
            () => find.text('신고를 확인하고 있어요').evaluate().isNotEmpty,
            reason: '같은 계정 알림 뒤에도 진행 중이던 재시도가 완료됨',
          );
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);
          await tester.pumpWidget(Container());
        } finally {
          if (!release.isCompleted) release.complete();
          if (!retryRelease.isCompleted) retryRelease.complete();
          await holding;
        }
      });
    },
  );

  testWidgets(
    'in-flight sync-wait retry cancels on account change or reauth',
    (tester) async {
      await tester.runAsync(() async {
        auth.state.value = const CommunityAuthState(
          CommunityAccountPhase.connected,
          settledSessionStamp: 'stamp-A',
        );
        final localStore = await openLocalFfiStore('scenario3-inflight-change');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final retryEntered = Completer<void>();
        final retryRelease = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          entered.complete();
          await release.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          var calls = 0;
          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              starter: (scope, {required reason}) async {
                calls++;
                if (calls == 2) {
                  retryEntered.complete();
                  await retryRelease.future;
                }
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);

          release.complete();
          await holding;
          await retryEntered.future.timeout(const Duration(seconds: 5));

          // Reauth/account change while retry is in flight MUST cancel it.
          auth.state.value = const CommunityAuthState(
            CommunityAccountPhase.reauthRequired,
            settledSessionStamp: 'stamp-B',
          );
          await tester.pump();
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);

          retryRelease.complete();
          await Future<void>.delayed(const Duration(milliseconds: 30));
          await tester.pump();
          expect(find.text('신고를 확인하고 있어요'), findsNothing);
          await tester.pumpWidget(Container());
        } finally {
          if (!release.isCompleted) release.complete();
          if (!retryRelease.isCompleted) retryRelease.complete();
          await holding;
        }
      });
    },
  );

  testWidgets(
    'sync-wait retry surfaces error and diagnostic when binding check throws',
    (tester) async {
      await tester.runAsync(() async {
        auth.setPhase(CommunityAccountPhase.connected);
        final localStore = await openLocalFfiStore('scenario3-binding-throw');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          entered.complete();
          await release.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          var failOwnerRead = false;
          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              dbOwner: () async {
                if (failOwnerRead) throw StateError('db_owner_read_failed');
                return '12345';
              },
              starter: (scope, {required reason}) async {
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);
          expect(diagnostics, isEmpty);

          // Fail _bindingCurrent() via dbOwner exception right before sync finishes.
          failOwnerRead = true;
          release.complete();
          await holding;
          await waitInRunAsync(
            tester,
            () => find
                .textContaining('공유 시작을 마치지 못했어요')
                .evaluate()
                .isNotEmpty,
            reason: '바인딩 확인 예외가 실패 안내로 표시됨',
          );
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);
          expect(
            find.text('공유 시작을 마치지 못했어요. 다시 시도해 주세요. (share_start_unexpected)'),
            findsOneWidget,
          );
          expect(diagnostics, hasLength(1));
          expect(diagnostics.single['stage'], 'error');
          expect(diagnostics.single['phase'], 'share_start_job');
          expect(diagnostics.single['code'], 'share_start_unexpected');
          await tester.pumpWidget(Container());
        } finally {
          if (!release.isCompleted) release.complete();
          await holding;
        }
      });
    },
  );

  testWidgets(
    'sync-wait retry surfaces sharing_scope_changed when binding returns false',
    (tester) async {
      await tester.runAsync(() async {
        auth.setPhase(CommunityAccountPhase.connected);
        final localStore = await openLocalFfiStore('scenario3-binding-mismatch');
        final jobs = ShareFullSyncJobs(
          db: localStore.db,
          write: SharingJobWrites(localStore).job,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final holding = SyncOperationAdmission.runPersonal<void>(() async {
          entered.complete();
          await release.future;
        }, null, openStore: () async => localStore);
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          var currentOwner = '12345';
          await tester.pumpWidget(
            app(
              storeOverride: localStore,
              dbOwner: () async => currentOwner,
              starter: (scope, {required reason}) async {
                final job = await jobs.request(scope, reason);
                return job == null ? null : _progress(scope);
              },
            ),
          );
          await settleInRunAsync(tester);
          await tester.tap(find.byType(CheckboxListTile));
          await settleInRunAsync(tester);
          await tester.tap(find.text('최종 동의하고 공유 시작'));
          await settleInRunAsync(tester);
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsOneWidget);
          expect(diagnostics, isEmpty);

          // Change local db owner without firing _onAuthChanged (flow stays active).
          currentOwner = '99999';
          release.complete();
          await holding;
          await waitInRunAsync(
            tester,
            () => find
                .textContaining('sharing_scope_changed')
                .evaluate()
                .isNotEmpty,
            reason: '바인딩 불일치가 sharing_scope_changed 오류로 표시됨',
          );
          expect(find.text('동기화가 끝나면 이어서 공유를 시작해요.'), findsNothing);
          expect(
            find.text('공유 시작을 마치지 못했어요. 다시 시도해 주세요. (sharing_scope_changed)'),
            findsOneWidget,
          );
          expect(diagnostics, hasLength(1));
          expect(diagnostics.single['stage'], 'error');
          expect(diagnostics.single['phase'], 'share_start_job');
          expect(diagnostics.single['code'], 'sharing_scope_changed');
          await tester.pumpWidget(Container());
        } finally {
          if (!release.isCompleted) release.complete();
          await holding;
        }
      });
    },
  );

  void expectStartFailure(String code, {String? message}) {
    final expected = message ?? '공유 시작을 마치지 못했어요. 다시 시도해 주세요.';
    expect(find.text('$expected ($code)'), findsOneWidget);
    expect(find.textContaining('신고 확인'), findsNothing);
    expect(starts, isEmpty);
    expect(diagnostics, hasLength(1));
    expect(diagnostics.single['stage'], 'error');
    expect(diagnostics.single['phase'], 'share_start_job');
    expect(diagnostics.single['code'], code);
  }

  for (final (error, decision, code, gateMessage)
      in <(Object, GateState?, String, String?)>[
    for (final code in ['official_account_mismatch', 'official_account_taken'])
      (
        const AuthFenceWait('sharing_not_allowed'),
        GateState(state: code, canEnter: false),
        code,
        serverErrorMessage(code),
      ),
    (
      const AuthFenceWait('sharing_job_admission_busy'),
      const GateState(state: 'ok', canEnter: true),
      'sharing_job_admission_busy',
      null,
    ),
    (StateError('sensitive-fixture-value'), null, 'share_start_unexpected', null),
  ]) {
    testWidgets('starter failure exposes only the safe code $code', (
      tester,
    ) async {
      auth.setPhase(CommunityAccountPhase.connected);
      await tester.pumpWidget(app(starterError: error, decisionAtStarter: decision));
      await _settle(tester);
      await tester.tap(find.byType(CheckboxListTile));
      await _settle(tester);
      await tester.tap(find.text('최종 동의하고 공유 시작'));
      await _settle(tester);
      expectStartFailure(code, message: gateMessage);
      expect(find.textContaining('sensitive-fixture-value'), findsNothing);
      expect(
        jsonEncode(diagnostics),
        isNot(contains('sensitive-fixture-value')),
      );
    });
  }

  testWidgets('starter returning null shows an error, not fake progress', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    await tester.pumpWidget(app(nullStarter: true));
    await _settle(tester);
    await tester.tap(find.byType(CheckboxListTile));
    await _settle(tester);
    await tester.tap(find.text('최종 동의하고 공유 시작'));
    await _settle(tester);
    expect(find.text('신고를 확인하고 있어요'), findsNothing);
    expect(find.textContaining('신고 확인 '), findsNothing);
    expectStartFailure('share_job_not_started');
  });

  testWidgets('record failure is shown, not swallowed', (tester) async {
    // P3-1: 서버는 받았는데 휴대폰 기록을 못 남기면 그 사실을 알린다.
    auth.setPhase(CommunityAccountPhase.connected);
    gate.failRecord = true;
    gate.outstanding = true;
    await tester.pumpWidget(app());
    await _settle(tester);
    await tester.tap(find.byType(CheckboxListTile));
    await _settle(tester);
    await tester.tap(find.text('최종 동의하고 공유 시작'));
    await _settle(tester);
    expect(
      find.textContaining('이 휴대폰에 기록하지 못했어요'),
      findsOneWidget,
    );
  });

  testWidgets('historical evidence hold is explained, not faked as done', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    gate.enter = true;
    gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(
      app(
        progressFor: (scope) => ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.blocked,
          checkedReports: 10,
          completedReports: 4,
          pendingReports: 6,
          collectionComplete: false,
          updatedAt: DateTime.utc(2026, 11, 14),
          waitReason: ShareUploadWaitReason.historicalEvidenceUnconfirmed,
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('예전 전송 기록을 확인하는 중이에요'), findsOneWidget);
    expect(find.textContaining('완료로 세지 않아요'), findsOneWidget);
    expect(find.text('공유를 마쳤어요'), findsNothing);
    expect(find.textContaining('신고 확인 10건'), findsOneWidget);
    expect(find.text('전송 완료'), findsNothing);
  });

  for (final c in <(String, ShareUploadProgress Function(ShareUploadScope), List<String>, List<String>)>[
    (
      'collection done, one report left to send',
      (scope) => ShareUploadProgress(
        scope: scope,
        phase: ShareUploadPhase.confirming,
        checkedReports: 120,
        completedReports: 119,
        pendingReports: 1,
        collectionComplete: true,
        updatedAt: DateTime.utc(2026, 11, 14),
      ),
      ['신고 확인은 끝났어요', '1건을 차례로 보내고 있어요'],
      ['공유를 마쳤어요', '저장됐는지 확인하고 있어요'],
    ),
    (
      'server is processing every remaining report',
      (scope) => ShareUploadProgress(
        scope: scope,
        phase: ShareUploadPhase.confirming,
        checkedReports: 120,
        completedReports: 119,
        pendingReports: 1,
        serverProcessingReports: 1,
        collectionComplete: true,
        updatedAt: DateTime.utc(2026, 11, 14),
      ),
      ['저장됐는지 확인하고 있어요'],
      ['공유를 마쳤어요', '신고 확인은 끝났어요'],
    ),
    (
      'collecting with an unknown total',
      _progress,
      ['신고를 확인하고 있어요', '전체가 몇 건인지는 아직 알 수 없어요', '지금까지 10건을 확인했어요'],
      ['공유를 마쳤어요'],
    ),
    (
      'paused by the user keeps its reason',
      (scope) => ShareUploadProgress(
        scope: scope,
        phase: ShareUploadPhase.paused,
        checkedReports: 40,
        completedReports: 10,
        pendingReports: 30,
        collectionComplete: false,
        updatedAt: DateTime.utc(2026, 11, 14),
        waitReason: ShareUploadWaitReason.userPaused,
      ),
      ['잠시 멈춰 있어요', '확인한 40건, 남은 전송 30건은 그대로 있어요'],
      ['공유를 마쳤어요', '다시 시작'],
    ),
    (
      'complete',
      (scope) => ShareUploadProgress(
        scope: scope,
        phase: ShareUploadPhase.complete,
        checkedReports: 12,
        completedReports: 12,
        pendingReports: 0,
        collectionComplete: true,
        updatedAt: DateTime.utc(2026, 11, 14),
      ),
      ['공유를 마쳤어요', '확인한 12건을 모두 보냈어요'],
      ['저장됐는지 확인하고 있어요'],
    ),
  ]) {
    testWidgets('progress wording: ${c.$1}', (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      await tester.pumpWidget(app(progressFor: c.$2));
      await _settle(tester);
      for (final shown in c.$3) {
        expect(find.textContaining(shown), findsOneWidget, reason: shown);
      }
      for (final hidden in c.$4) {
        expect(find.textContaining(hidden), findsNothing, reason: hidden);
      }
      await tester.pumpWidget(Container());
    });
  }

  for (final (reason, label, relogin) in <(ShareUploadWaitReason, String?, bool?)>[
    (ShareUploadWaitReason.authenticationRequired, '로그인하기', true),
    (ShareUploadWaitReason.scopeChanged, '설정 열기', false),
    (ShareUploadWaitReason.connectionRequired, '다시 연결하기', null),
    (ShareUploadWaitReason.consentRequired, null, null),
    (ShareUploadWaitReason.networkUnavailable, null, null),
    (ShareUploadWaitReason.causeUnknown, null, null),
    (ShareUploadWaitReason.updateRequired, '업데이트하기', null),
    (ShareUploadWaitReason.sharingNotSelected, null, null),
  ]) {
    testWidgets('progress action for ${reason.name}', (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      final opened = <bool>[];
      await tester.pumpWidget(
        app(
          openSettings: (context, {required relogin}) async =>
              opened.add(relogin),
          progressFor: (scope) => ShareUploadProgress(
            scope: scope,
            phase: ShareUploadPhase.paused,
            checkedReports: 5,
            completedReports: 1,
            pendingReports: 4,
            collectionComplete: false,
            updatedAt: DateTime.utc(2026, 11, 14),
            waitReason: reason,
          ),
        ),
      );
      await _settle(tester);
      final action = find.byKey(const Key('sharingProgressAction'));
      if (label == null) {
        expect(action, findsNothing);
      } else {
        expect(find.descendant(of: action, matching: find.text(label)), findsOneWidget);
        if (relogin != null) {
          await tester.tap(action);
          await _settle(tester);
          expect(opened, [relogin]);
        }
      }
      expect(find.byKey(const Key('sharingSetupOpenMap')), findsOneWidget);
      await tester.pumpWidget(Container());
    });
  }

  testWidgets('server processing less than K still reads as sending', (tester) async {
    auth.setPhase(CommunityAccountPhase.connected);
    gate.enter = true;
    gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(
      app(
        progressFor: (scope) => ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.confirming,
          checkedReports: 10,
          completedReports: 7,
          pendingReports: 3,
          serverProcessingReports: 1,
          collectionComplete: true,
          updatedAt: DateTime.utc(2026, 11, 14),
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('신고 확인은 끝났어요'), findsOneWidget);
    expect(find.text('저장됐는지 확인하고 있어요'), findsNothing);
    await tester.pumpWidget(Container());
  });

  testWidgets('storage-unavailable pause never tells the user to reopen the app', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    gate.enter = true;
    gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(
      app(
        progressFor: (scope) => ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.paused,
          checkedReports: 5,
          completedReports: 1,
          pendingReports: 4,
          collectionComplete: false,
          updatedAt: DateTime.utc(2026, 11, 14),
          waitReason: ShareUploadWaitReason.storageUnavailable,
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('저장 공간을 읽지 못했어요'), findsOneWidget);
    expect(
      find.text('잠시 뒤 자동으로 다시 해요. 계속 멈춰 있으면 휴대폰 저장 공간이 남아 있는지 확인해 주세요.'),
      findsOneWidget,
    );
    expect(find.textContaining('앱을 다시 열'), findsNothing);
    await tester.pumpWidget(Container());
  });

  testWidgets('unknown-cause pause states only the fact and never blames storage', (
    tester,
  ) async {
    auth.setPhase(CommunityAccountPhase.connected);
    gate.enter = true;
    gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(
      app(
        progressFor: (scope) => ShareUploadProgress(
          scope: scope,
          phase: ShareUploadPhase.waiting,
          checkedReports: 5,
          completedReports: 1,
          pendingReports: 4,
          collectionComplete: false,
          updatedAt: DateTime.utc(2026, 11, 14),
          waitReason: ShareUploadWaitReason.causeUnknown,
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('잠시 멈췄어요'), findsOneWidget);
    expect(
      find.text('자동으로 다시 시도해요. 계속 멈춰 있으면 설정의 도움·문의로 알려 주세요.'),
      findsOneWidget,
    );
    expect(find.textContaining('저장 공간'), findsNothing);
    expect(find.textContaining('앱을 다시 열'), findsNothing);
    await tester.pumpWidget(Container());
  });

  testWidgets('already sharing opens progress directly', (tester) async {
    auth.setPhase(CommunityAccountPhase.connected);
    gate.enter = true;
    gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
    await tester.pumpWidget(app());
    await _settle(tester);
    expect(find.textContaining('신고 확인 10건'), findsOneWidget);
    expect(find.byKey(const Key('sharingSetupOpenMap')), findsOneWidget);
    expect(progressReads, greaterThan(0));
    await tester.pumpWidget(Container());
  });

  testWidgets(
    'already sharing with an unreadable progress does not show consent again (P3-10)',
    (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      await tester.pumpWidget(
        app(progressFor: (_) => throw StateError('progress unavailable')),
      );
      await _settle(tester);
      expect(
        find.byKey(const Key('sharingSetupProgressUnavailable')),
        findsOneWidget,
      );
      expect(find.text('최종 동의하고 공유 시작'), findsNothing);
      expect(find.text('공유 설정 계속하기'), findsNothing);
      await tester.pumpWidget(Container());
    },
  );

  testWidgets(
    'a pending start never flips to the existing-consent recovery screen',
    (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      final hold = Completer<ShareUploadProgress?>();
      await tester.pumpWidget(
        app(
          starter: (scope, {required reason}) {
            starts.add((scope, reason));
            return hold.future;
          },
        ),
      );
      await _settle(tester);
      await tester.tap(find.byType(CheckboxListTile));
      await _settle(tester);
      await tester.tap(find.text('최종 동의하고 공유 시작'));
      await _settle(tester);

      // 서버가 동의를 확인했어도 시작이 끝나기 전에는 복구 화면으로 뒤집지 않는다.
      expect(starts, hasLength(1));
      expect(
        find.textContaining('전에 동의한 자료 공유를 시작하려고'),
        findsNothing,
      );
      expect(find.byKey(const Key('sharingRecoveryConfirm')), findsNothing);
      // 진행 화면도 아직 아니다(가짜 성공 금지).
      expect(find.textContaining('신고 확인 10건'), findsNothing);

      hold.complete(_progress(starts.single.$1));
      await _settle(tester);
      expect(find.textContaining('신고 확인 10건'), findsOneWidget);
      expect(find.byKey(const Key('sharingRecoveryConfirm')), findsNothing);
      await tester.pumpWidget(Container());
    },
  );

  testWidgets(
    'a failed start keeps the verified consent for the recovery retry',
    (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      var attempts = 0;
      final hold = Completer<ShareUploadProgress?>();
      await tester.pumpWidget(
        app(
          starter: (scope, {required reason}) {
            attempts++;
            starts.add((scope, reason));
            return attempts == 1 ? hold.future : Future.value(_progress(scope));
          },
        ),
      );
      await _settle(tester);
      await tester.tap(find.byType(CheckboxListTile));
      await _settle(tester);
      await tester.tap(find.text('최종 동의하고 공유 시작'));
      await _settle(tester);
      expect(find.byKey(const Key('sharingRecoveryConfirm')), findsNothing);

      hold.complete(null);
      await _settle(tester);
      expect(find.textContaining('공유 시작을 마치지 못했어요.'), findsOneWidget);
      final recovery = find.byKey(const Key('sharingRecoveryConfirm'));
      expect(recovery, findsOneWidget);
      expect(tester.widget<FilledButton>(recovery).onPressed, isNotNull);

      await tester.tap(recovery);
      await _settle(tester);
      expect(starts, hasLength(2));
      expect(
        starts.last.$2,
        ShareUploadStartReason.existingConsentRecoveryConfirmed,
      );
      expect(find.textContaining('신고 확인 10건'), findsOneWidget);
      await tester.pumpWidget(Container());
    },
  );

  testWidgets(
    'the 5s progress poll never overlaps a slow read and recovers after it',
    (tester) async {
      auth.setPhase(CommunityAccountPhase.connected);
      gate.enter = true;
      gate.cannedStatus = CommunityAccountStatus.parse(statusJson());
      var reads = 0;
      late ShareUploadScope scope;
      final held = Completer<ShareUploadProgress?>();
      await tester.pumpWidget(
        app(
          progressReader: (value) {
            reads++;
            scope = value;
            // 첫 읽기(진입)는 끝나고, 다음 5초 틱부터 오래 걸리는 읽기다.
            return reads == 2 ? held.future : Future.value(_progress(value));
          },
        ),
      );
      await _settle(tester);
      expect(reads, 1);

      await tester.pump(const Duration(seconds: 15));
      // 5·10·15초 틱이 모두 와도 이전 읽기가 끝나기 전에는 겹쳐 부르지 않는다.
      expect(reads, 2);

      held.complete(_progress(scope));
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(reads, 3);
      expect(find.textContaining('신고 확인 10건'), findsOneWidget);
      await tester.pumpWidget(Container());
    },
  );

  test('sharing setup falls back to the gate account client', () {
    // 화면 조립부 회귀 방지: 공유 설정 화면이 client를 못 받으면 게이트의
    // accountClient로 동의를 저장한다(없으면 저장할 수 없다).
    final src = File('lib/screens/sharing_setup_screen.dart').readAsStringSync();
    expect(src, contains('accountClient ?? gate.accountClient'));
  });
}
