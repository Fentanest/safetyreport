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

// Only the shared wait signal is injected; the real gate/client/screen run.
class _UnusedStore implements CommunityStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ServerWait extends CloudAvailability {
  _ServerWait() : super(_UnusedStore(), 'https://proj.supabase.test') {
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
    addTearDown(gate.dispose);
    if (initialRead) await tester.runAsync(gate.refreshNow);
    await tester.pumpWidget(MaterialApp(home: CommunityOnboardingScreen(
      gate: gate, auth: auth, accountClient: client,
    )));
    await tester.pumpAndSettle();
    return (gate: gate, client: client);
  }

  Future<void> save(WidgetTester tester) async {
    await tester.ensureVisible(find.byType(CheckboxListTile));
    await tester.tap(find.byType(CheckboxListTile));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.tap(find.widgetWithText(FilledButton, '동의하고 계속'));
    await tester.pump(const Duration(milliseconds: 200));
    // 저장 뒤 확인은 실제 비동기 I/O를 거친다 — 고정 시간을 주지 않고, 호출한 시험이 기대 상태가 될 때까지 기다린다
    // (pumpUntil). 고정 시간(200ms×4)은 부하에서 모자라 시험이 상태를 보기 전에 단언했다.
  }

  /// Pumps one real I/O slice and 1 s of fake time per round (the same round as before) until [done] holds.
  /// No own cap: the test timeout bounds it, and [what] is printed on failure so a timeout names what never
  /// happened. Fixed real-time budgets here failed under machine load before the product reached the state.
  Future<void> pumpUntil(WidgetTester tester, String what, bool Function() done) async {
    printOnFailure('waiting for: $what');
    var rounds = 0;
    while (!done()) {
      rounds++;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump(const Duration(seconds: 1));
    }
    printOnFailure('reached: $what after $rounds round(s)');
  }

  bool shows(String text) => find.textContaining(text).evaluate().isNotEmpty;

  testWidgets('saved consent during a server wait stays saved, blocks entry, then confirms without another consent', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    var accepted = false;
    final server = FakeAccountServer(status: () => accepted ? statusJson() : statusJson(consentState: 'none', consentPolicy: null));
    final setup = await open(tester, auth, server);
    final wait = _ServerWait();
    server.onConsent = () {
      accepted = true;
      CloudAvailability.shared = wait; // Concurrent server instruction when save finishes.
    };
    await save(tester);
    await pumpUntil(tester, 'saved notice with the server-wait note', () => shows('동의는 저장됐어요.') && shows('뒤 다시 확인해요.'));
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
    await save(tester);
    await pumpUntil(tester, 'the consent request sent', () => server.count('/consent') == 1);
    expect(server.count('/consent'), 1);
    server.statusDelay = null;
    oldReply.complete();
    await pending;
    await tester.pumpAndSettle();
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
    await pumpUntil(tester, 'the "not visible yet" notice after save', () => shows('아직 동의가 보이지 않아요'));
    expect(server.count('/consent'), 1);
    // First read after save: not visible yet -> saved notice, no consent controls, no new consent.
    expect(find.textContaining('아직 동의가 보이지 않아요'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.widgetWithText(FilledButton, '동의하고 계속'), findsNothing);
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await pumpUntil(tester, 'the "consent again" notice after the recheck', () => shows('서버에서 동의가 확인되지 않았어요. 다시 동의해 주세요.'));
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
    await pumpUntil(tester, 'the saved notice after save', () => shows('동의는 저장됐'));
    expect(find.textContaining('동의는 저장됐'), findsOneWidget);
    auth.setPhase(CommunityAccountPhase.disconnected);
    await tester.pump();
    auth.setPhase(CommunityAccountPhase.connected, name: '다른 사람');
    await pumpUntil(tester, 'consent offered to the other account', () => find.byType(CheckboxListTile).evaluate().isNotEmpty);
    expect(find.textContaining('동의는 저장됐'), findsNothing);
    expect(find.byKey(const Key('consentWaitCard')), findsNothing);
    expect(find.byType(CheckboxListTile), findsOneWidget);
  });

  testWidgets('server wait during recheck does not read and shows the wait, not a re-consent', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    final setup = await open(tester, auth, server);
    await save(tester);
    await pumpUntil(tester, 'the "not visible yet" notice after save', () => shows('아직 동의가 보이지 않아요'));
    expect(find.textContaining('아직 동의가 보이지 않아요'), findsOneWidget);
    CloudAvailability.shared = _ServerWait();
    final before = server.statusCalls;
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await pumpUntil(tester, 'the server-wait note after the recheck', () => shows('뒤 다시 확인해요.'));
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
    await pumpUntil(tester, 'the "document changed" notice', () => shows('동의 문서가 바뀌었어요'));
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
    await pumpUntil(tester, 'the "saved on the server, not recorded on this phone" notice', () => shows('동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요.'));
    expect(server.count('/consent'), 1);
    expect(find.textContaining('동의를 저장하지 못했어요'), findsNothing);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.textContaining('동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요.'), findsOneWidget);
    accepted = true; // the server now shows the consent
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await pumpUntil(tester, 'consent complete after the recheck', () => find.text('동의 완료').evaluate().isNotEmpty);
    expect(server.count('/consent'), 1);
    expect(find.text('동의 완료'), findsOneWidget);
  });

  testWidgets('unknown status: recheck that stays unresolved says so inside the card', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer()..statusFailures = 3;
    final setup = await open(tester, auth, server);
    await tester.tap(find.byKey(const Key('consentRecheck')));
    await pumpUntil(tester, 'the "still unresolved" note after the recheck', () => shows('아직 해결되지 않았어요'));
    expect(find.textContaining('아직 해결되지 않았어요'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.text('서버 확인이 끝나면 다음으로 넘어갈 수 있어요.'), findsOneWidget);
    await finish(tester, setup.gate, server);
  });

  testWidgets('record failure while the server shows consent at once: gate stays closed, failure is shown, retry records and opens', (tester) async {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    var accepted = false;
    final server = FakeAccountServer(status: () => accepted ? statusJson() : statusJson(consentState: 'none', consentPolicy: null));
    final tmp = Directory.systemTemp.createTempSync('consent_record_');
    final dbPath = '${tmp.path}/community.db';
    final store = (await tester.runAsync(() => CommunityStore.open(scopeRoot: '$dbPath.scope', path: dbPath, factory: databaseFactoryFfi)))!;
    addTearDown(() async {
      ConsentHistory.failAcceptedWritesForTest = false;
      await CommunityStore.closeForTest(dbPath);
      tmp.deleteSync(recursive: true);
    });
    final setup = await open(tester, auth, server, store: store);
    server.onConsent = () {
      accepted = true;
      ConsentHistory.failAcceptedWritesForTest = true;
    };
    await save(tester);
    await pumpUntil(tester, 'the "saved on the server, not recorded on this phone" notice', () => shows('동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요.'));
    expect(server.count('/consent'), 1);
    expect(find.textContaining('동의를 저장하지 못했어요'), findsNothing, reason: 'the server accepted it');
    expect(find.textContaining('동의는 서버에 저장됐어요. 이 휴대폰에 기록하지 못했어요.'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(find.text('동의 완료'), findsNothing);
    expect(tester.widget<FilledButton>(find.widgetWithText(FilledButton, '다음')).enabled, isFalse);
    expect(setup.gate.canEnter, isFalse);
    expect(setup.gate.state.reasons, contains('consent_record_pending'));
    expect(find.textContaining('이 휴대폰에 동의 기록을 남기지 못했어요'), findsNothing, reason: 'the card already says it; no second box');
    // The intent survives: it is stored durably, so a later check records it even without this screen.
    expect(await tester.runAsync(() => store.meta('consent_record_pending_v1')), 'fp-32hex');

    ConsentHistory.failAcceptedWritesForTest = false;
    await tester.tap(find.byKey(const Key('consentRecheck')));
    // Wait for the re-check itself, not a fixed slice of real time: under machine load the
    // store-backed record + gate re-check can outlast fixed slices (seen at 1be8df5b and later).
    await pumpUntil(tester, 'the record retry cleared consent_record_pending and showed consent complete',
        () => !setup.gate.state.reasons.contains('consent_record_pending') && find.text('동의 완료').evaluate().isNotEmpty);
    expect(server.count('/consent'), 1, reason: 'recording again never saves the consent again');
    expect(await tester.runAsync(() => store.meta('consent_record_pending_v1')), isNull);
    expect(setup.gate.state.reasons, isNot(contains('consent_record_pending')));
    expect(setup.gate.consentRecordOutstanding, isFalse);
    expect(find.text('동의 완료'), findsOneWidget);
  });

  testWidgets('a fingerprint error while checking the account clears the saved marks', (tester) async {
    final auth = _ThrowingFingerprintAuth()..setPhase(CommunityAccountPhase.connected);
    final server = FakeAccountServer(status: () => statusJson(consentState: 'none', consentPolicy: null));
    await open(tester, auth, server);
    await save(tester);
    await pumpUntil(tester, 'the saved notice after save', () => shows('동의는 저장됐'));
    expect(find.textContaining('동의는 저장됐'), findsOneWidget);
    auth.throwNow = true;
    auth.setPhase(CommunityAccountPhase.connected, name: '다시 연결');
    await pumpUntil(tester, 'the saved notice cleared after the fingerprint error', () => !shows('동의는 저장됐'));
    expect(find.textContaining('동의는 저장됐'), findsNothing);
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
