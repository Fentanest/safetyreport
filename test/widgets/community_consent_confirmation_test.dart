import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/screens/community_onboarding_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../community/fake_account.dart';
import '../support/pump_until.dart';

// Only the shared wait signal is injected; the real gate/client/screen run.
class _ServerWait extends CloudAvailability {
  _ServerWait(CommunityStore store) : super(store, 'https://proj.supabase.test') {
    nextAttemptAt = DateTime.now().add(const Duration(minutes: 10));
    rateLimited = true;
  }
  @override
  Future<bool> coolingDown() async => nextAttemptAt!.isAfter(DateTime.now());
}

void main() {
  sqfliteFfiInit();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    CommunityOnboardingScreen.proofForTest = (_) async => 'test-proof';
  });
  tearDown(() {
    CloudAvailability.shared = null;
    CommunityOnboardingScreen.proofForTest = null;
  });

  Future<_ServerWait> serverWait(WidgetTester tester) async {
    final tmp = Directory.systemTemp.createTempSync('consent_wait_');
    final dbPath = '${tmp.path}/community.db';
    final store = (await tester.runAsync(
      () => CommunityStore.open(
        scopeRoot: '$dbPath.scope',
        path: dbPath,
        factory: databaseFactoryFfi,
      ),
    ))!;
    final wait = _ServerWait(store);
    addTearDown(() async {
      if (identical(CloudAvailability.shared, wait)) {
        CloudAvailability.shared = null;
      }
      wait.dispose();
      await tester.runAsync(() => CommunityStore.closeForTest(dbPath));
      tmp.deleteSync(recursive: true);
    });
    return wait;
  }

  Future<void> consentActionFinished(WidgetTester tester) async {
    final gate = tester
        .widget<CommunityOnboardingScreen>(
          find.byType(CommunityOnboardingScreen),
        )
        .gate!;
    await pumpUntil(
      tester,
      () =>
          !gate.isChecking &&
          find.text('확인 중…').evaluate().isEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty,
      reason: 'consent action and gate verification finished',
    );
    // The action and any in-flight gate refresh must finish before the
    // separate DB-backed cache write and the test's reads from runAsync.
    var persisted = false;
    unawaited(() async {
      await gate.idleForTest();
      await gate.persistForBackground();
      persisted = true;
    }());
    await pumpUntil(tester, () => persisted, reason: 'gate cache persisted');
  }

  Future<({CommunityGate gate, CommunityAccountClient client})> open(
    WidgetTester tester,
    StubAuthService auth,
    FakeAccountServer server, {
    bool initialRead = true,
    CommunityStore? store,
  }) async {
    // 시험의 연결은 새 로그인으로 둔다(D216 묵은 세션 정리에서 제외).
    auth.connectedAt = DateTime.now().toUtc().toIso8601String();
    final client = CommunityAccountClient(
      supabaseUrl: 'https://proj.supabase.test',
      publishableKey: 'sb_publishable_test',
      client: server.client,
      statusReads: StatusReadCache(),
    );
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      accountClient: client,
      store: store,
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(() async {
      // A failed assertion can leave the tapped action in the fake async Zone.
      // Pump its continuation before disposing the gate or closing its DB.
      if (find.byType(CommunityOnboardingScreen).evaluate().isNotEmpty) {
        await consentActionFinished(tester);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      gate.dispose();
      var drained = false;
      unawaited(() async {
        await gate.idleForTest();
        await gate.persistForBackground();
        drained = true;
      }());
      await pumpUntil(
        tester,
        () => drained,
        reason: 'gate and cache writes drained',
      );
    });
    if (initialRead) await tester.runAsync(gate.refreshNow);
    await tester.pumpWidget(MaterialApp(home: CommunityOnboardingScreen(
      gate: gate, auth: auth, accountClient: client,
    )));
    await tester.pumpAndSettle();
    return (gate: gate, client: client);
  }

  Future<void> save(
    WidgetTester tester, {
    bool waitForCompletion = true,
  }) async {
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pump();
    if (waitForCompletion) await consentActionFinished(tester);
  }

  testWidgets('saved consent during a server wait stays saved, blocks entry, then confirms without another consent', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    var accepted = false;
    final server = FakeAccountServer(status: () => accepted ? statusJson() : statusJson(consentState: 'none', consentPolicy: null));
    final setup = await open(tester, auth, server);
    final wait = await serverWait(tester);
    server.onConsent = () {
      accepted = true;
      CloudAvailability.shared = wait; // Concurrent server instruction when save finishes.
    };
    await save(tester);
    expect(server.count('/consent'), 1);
    expect(server.statusCalls, 1, reason: 'server wait forbids a new read');
    expect(setup.gate.canEnter, isFalse);
    expect(find.textContaining('동의는 저장됐어요.'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.textContaining('뒤 다시 확인해요.'), findsOneWidget);
    expect(find.textContaining('동의를 저장한 뒤 서버에서 확인하지 못했어요.'), findsNothing);
    expect(find.widgetWithText(FilledButton, '동의하고 계속'), findsNothing);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음')).enabled, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(server.count('/consent'), 1);
    expect(wait.nextAttemptAt!.isAfter(DateTime.now()), isTrue);
    CloudAvailability.shared = null;
    await setup.gate.refreshNow();
    await tester.pumpAndSettle();
    expect(find.text('동의 완료'), findsOneWidget);
    expect(server.statusCalls, 2, reason: 'mutation invalidates warm pre-consent cache');
    expect(server.count('/consent'), 1);
  });

  testWidgets('save waits for an older read and obtains a post-save status instead of joining the older result', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    var accepted = false;
    final server = FakeAccountServer(status: () => accepted ? statusJson() : statusJson(consentState: 'none', consentPolicy: null))
      ..snapshotStatusBeforeDelay = true
      ..onConsent = () => accepted = true;
    final setup = await open(tester, auth, server);
    setup.client.statusReads!.invalidate();
    final oldReply = Completer<void>();
    server.statusDelay = oldReply.future;
    final pending = setup.gate.refreshNow();
    await tester.pump(const Duration(milliseconds: 100));
    expect(server.statusCalls, 2);
    await save(tester, waitForCompletion: false);
    await pumpUntil(tester, () => server.count('/consent') == 1, reason: 'save accepted while the old read is held');
    expect(server.count('/consent'), 1);
    server.statusDelay = null;
    oldReply.complete();
    await pending;
    await consentActionFinished(tester);
    expect(server.statusCalls, 3, reason: 'the final read must start after save');
    expect(find.text('동의 완료'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '동의하고 계속'), findsNothing);
    expect(find.textContaining('동의를 저장한 뒤 서버에서 확인하지 못했어요.'), findsNothing);
    expect(server.count('/consent'), 1);
  });

  testWidgets('unknown status after startup failure offers confirmation, never a new consent', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer()..statusFailures = 1;
    final setup = await open(tester, auth, server);
    expect(setup.gate.canBrowse, isFalse, reason: 'no verified owner/history grace at startup');
    expect(server.statusCalls, 1);
    expect(server.count('/consent'), 0);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.widgetWithText(FilledButton, '동의하고 계속'), findsNothing);
    expect(find.textContaining('공유 동의 상태를 지금 확인하지 못했어요.'), findsOneWidget);
    expect(find.text('다시 확인'), findsOneWidget);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음')).enabled, isFalse);
  });

  testWidgets('server still shows no consent after two post-save reads: only then consent is offered again', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    final setup = await open(tester, auth, server);
    await save(tester);
    expect(server.count('/consent'), 1);
    // First read after save: not visible yet -> saved notice, no consent controls, no new consent.
    expect(find.textContaining('아직 동의가 보이지 않아요'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.widgetWithText(FilledButton, '동의하고 계속'), findsNothing);
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await consentActionFinished(tester);
    expect(server.count('/consent'), 1, reason: 'recheck never saves again');
    expect(server.statusCalls, 3, reason: 'the recheck must be a real new read, not the cached reply');
    expect(find.textContaining('서버에서 동의가 확인되지 않았어요. 다시 동의해 주세요.'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsOneWidget);
    expect(setup.gate.canEnter, isFalse);
  });

  // Leave no gate retry timer behind: clear the wait and let one real read finish.
  Future<void> finish(WidgetTester tester, CommunityGate gate, FakeAccountServer server) async {
    CloudAvailability.shared = null;
    server.statusFailures = 0;
    await tester.runAsync(gate.refreshNow);
    await tester.pump();
  }

  testWidgets('another account after logout does not inherit the saved notice', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    await open(tester, auth, server);
    await save(tester);
    expect(find.textContaining('동의는 저장됐'), findsOneWidget);
    auth.setPhase(CommunityAccountPhase.disconnected);
    await tester.pump();
    auth.setPhase(CommunityAccountPhase.connected, name: '다른 사람');
    await pumpUntil(tester, () => find.textContaining('동의는 저장됐').evaluate().isEmpty, reason: 'saved notice cleared after account change');
    expect(find.byKey(const Key('consentWaitCard')), findsNothing);
    expect(find.byType(CheckboxListTile), findsOneWidget);
  });

  testWidgets('server wait during recheck does not read and shows the wait, not a re-consent', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    final setup = await open(tester, auth, server);
    await save(tester);
    expect(find.textContaining('아직 동의가 보이지 않아요'), findsOneWidget);
    CloudAvailability.shared = await serverWait(tester);
    final before = server.statusCalls;
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await consentActionFinished(tester);
    expect(server.statusCalls, before, reason: 'server wait forbids a read');
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.textContaining('뒤 다시 확인해요.'), findsOneWidget);
    expect(find.byKey(const Key('consentRecheckNote')), findsOneWidget);
    expect(setup.gate.canEnter, isFalse);
    await finish(tester, setup.gate, server);
  });

  testWidgets('consent for an older policy after save asks for the new document instead of completing', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    final setup = await open(tester, auth, server);
    server.onConsent = () {
      server.statusFn = () => statusJson(consentPolicy: '2026-01-01.1');
    };
    await save(tester);
    expect(find.text('동의 완료'), findsNothing);
    expect(find.textContaining('동의 문서가 바뀌었어요'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsOneWidget);
    expect(setup.gate.canEnter, isFalse);
  });

  testWidgets('a failed local consent record is not reported as a failed save', (tester) async {
    final auth = _FailingFingerprintAuth()..setPhase(CommunityAccountPhase.connected);
    var accepted = false;
    final server = FakeAccountServer(status: () => accepted ? statusJson() : statusJson(consentState: 'none', consentPolicy: null));
    await open(tester, auth, server);
    server.onConsent = () => auth.failNext = 1;
    await save(tester);
    expect(server.count('/consent'), 1);
    expect(find.textContaining('동의를 저장하지 못했어요'), findsNothing);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.textContaining('동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요.'), findsOneWidget);
    accepted = true; // the server now shows the consent
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await consentActionFinished(tester);
    expect(server.count('/consent'), 1);
    expect(find.text('동의 완료'), findsOneWidget);
  });

  testWidgets('unknown status: recheck that stays unresolved says so inside the card', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer()..statusFailures = 3;
    final setup = await open(tester, auth, server);
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await consentActionFinished(tester);
    expect(find.textContaining('아직 해결되지 않았어요'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.text('서버 확인이 끝나면 다음으로 넘어갈 수 있어요.'), findsOneWidget);
    await finish(tester, setup.gate, server);
  });

  for (final holdVerification in [false, true]) {
    testWidgets(
      'record failure while the server shows consent at once: gate stays closed, failure is shown, retry records and opens${holdVerification ? ' (verification held after intent deletion)' : ''}',
      (tester) async {
        final auth = _HeldG1Auth()..setPhase(CommunityAccountPhase.connected);
        var accepted = false;
        final server = FakeAccountServer(
          status: () => accepted
              ? statusJson()
              : statusJson(consentState: 'none', consentPolicy: null),
        );
        final tmp = Directory.systemTemp.createTempSync('consent_record_');
        final dbPath = '${tmp.path}/community.db';
        final store = (await tester.runAsync(
          () => CommunityStore.open(
            scopeRoot: '$dbPath.scope',
            path: dbPath,
            factory: databaseFactoryFfi,
          ),
        ))!;
        addTearDown(() async {
          ConsentHistory.failAcceptedWritesForTest = false;
          await tester.runAsync(() => CommunityStore.closeForTest(dbPath));
          tmp.deleteSync(recursive: true);
        });
        final setup = await open(tester, auth, server, store: store);
        server.onConsent = () {
          accepted = true;
          ConsentHistory.failAcceptedWritesForTest = true;
        };
        await save(tester);
        expect(server.count('/consent'), 1);
        expect(
          find.textContaining('동의를 저장하지 못했어요'),
          findsNothing,
          reason: 'the server accepted it',
        );
        expect(
          find.textContaining('동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요.'),
          findsOneWidget,
        );
        expect(find.byType(CheckboxListTile), findsNothing);
        expect(find.text('동의 완료'), findsNothing);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '다음'))
              .enabled,
          isFalse,
        );
        expect(setup.gate.canEnter, isFalse);
        expect(setup.gate.state.reasons, contains('consent_record_pending'));
        expect(
          find.textContaining('이 휴대폰에 동의 기록을 남기지 못했어요'),
          findsNothing,
          reason: 'the card already says it; no second box',
        );
        // The intent survives: it is stored durably, so a later check records it even without this screen.
        expect(
          await tester.runAsync(() => store.meta('consent_record_pending_v1')),
          'fp-32hex',
        );

        ConsentHistory.failAcceptedWritesForTest = false;
        final releaseVerification = Completer<void>();
        if (holdVerification) {
          auth.beforeG1 = releaseVerification.future;
          addTearDown(() {
            if (!releaseVerification.isCompleted) {
              releaseVerification.complete();
            }
          });
        }
        await tester.tap(find.byKey(const Key('consentRecheck')));
        if (holdVerification) {
          await pumpUntil(
            tester,
            () => auth.awaitingG1,
            reason: 'post-record G1 verification reached',
          );
          // Intent deletion is an intermediate checkpoint, not a completed action.
          expect(
            await tester.runAsync(
              () => store.meta('consent_record_pending_v1'),
            ),
            isNull,
          );
          expect(setup.gate.isChecking, isTrue);
          expect(setup.gate.state.reasons, contains('consent_record_pending'));
          expect(setup.gate.canEnter, isFalse);
          expect(find.text('확인 중…'), findsOneWidget);
          expect(find.text('동의 완료'), findsNothing);
          expect(
            tester
                .widget<FilledButton>(find.widgetWithText(FilledButton, '다음'))
                .enabled,
            isFalse,
          );
          releaseVerification.complete();
        }
        await consentActionFinished(tester);
        expect(
          server.count('/consent'),
          1,
          reason: 'recording again never saves the consent again',
        );
        expect(
          await tester.runAsync(() => store.meta('consent_record_pending_v1')),
          isNull,
        );
        expect(
          setup.gate.state.reasons,
          isNot(contains('consent_record_pending')),
        );
        expect(setup.gate.consentRecordOutstanding, isFalse);
        expect(setup.gate.canEnter, isTrue);
        expect(find.text('동의 완료'), findsOneWidget);
      },
    );
  }

  testWidgets('a fingerprint error while checking the account clears the saved marks', (tester) async {
    final auth = _ThrowingFingerprintAuth()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    await open(tester, auth, server);
    await save(tester);
    expect(find.textContaining('동의는 저장됐'), findsOneWidget);
    auth.throwNow = true;
    auth.setPhase(CommunityAccountPhase.connected, name: '다시 연결');
    await pumpUntil(tester, () => find.textContaining('동의는 저장됐').evaluate().isEmpty, reason: 'saved notice cleared after account change');
    expect(tester.takeException(), isNull);
  });
}

class _FailingFingerprintAuth extends StubAuthService {
  int failNext = 0;
  @override
  Future<String?> sessionFingerprint() async {
    // Only the consent-record call fails; every other caller keeps working.
    if (failNext > 0 && StackTrace.current.toString().contains('recordConsentAccepted')) {
      failNext--;
      throw StateError('storage unavailable');
    }
    return super.sessionFingerprint();
  }
}

class _ThrowingFingerprintAuth extends StubAuthService {
  bool throwNow = false;
  @override
  Future<String?> sessionFingerprint() async {
    if (throwNow) throw StateError('fingerprint unavailable');
    return super.sessionFingerprint();
  }
}

/// Hold the existing asynchronous session read immediately before markG1.
/// No gate/storage behaviour is replaced: releasing it must finish the retry.
class _HeldG1Auth extends StubAuthService {
  Future<void>? beforeG1;
  bool awaitingG1 = false;

  @override
  Future<String?> sessionConnectedAt() async {
    final pending = beforeG1;
    if (pending != null) {
      awaitingG1 = true;
      await pending;
    }
    return super.sessionConnectedAt();
  }
}
