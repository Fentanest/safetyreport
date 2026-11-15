// FIX-CONSENT-CONFIRM P2-1: 서버가 동의 저장을 받아들인 뒤 이 휴대폰의 동의 기록이 실패해도, 기록은 사라지지 않고 게이트가 다시 남긴다.
// 기록이 남기 전에는 게이트가 열리지 않는다(기록이 없으면 로컬 철회 표시가 남거나 소급 공유가 빠진다).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import 'fake_account.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late StubAuthService auth;

  setUp(() async {
    setUpSecureStorage();
    SharedPreferences.setMockInitialValues({});
    tmp = Directory.systemTemp.createTempSync('consent_flush_');
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$dbPath.scope', path: dbPath, factory: databaseFactoryFfi);
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
  });
  tearDown(() async {
    ConsentHistory.failAcceptedWritesForTest = false;
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  CommunityGate makeGate(FakeAccountServer server) {
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(gate.dispose);
    return gate;
  }

  test('a failed record keeps the intent, closes the gate, and the next check records it and opens', () async {
    final gate = makeGate(FakeAccountServer());
    expect((await gate.refreshNow()).state, 'ok');
    ConsentHistory.failAcceptedWritesForTest = true;
    await expectLater(gate.recordConsentAccepted(), throwsStateError);
    expect(gate.consentRecordOutstanding, isTrue);
    expect(await store.meta('consent_record_pending_v1'), 'fp-32hex');

    final held = await gate.refreshNow();
    expect(held.state, 'verification_required');
    expect(held.reasons, ['consent_record_pending']);
    expect(held.canEnter, isFalse);
    expect(gate.canEnter, isFalse);

    ConsentHistory.failAcceptedWritesForTest = false;
    final opened = await gate.refreshNow();
    expect(opened.state, 'ok');
    expect(opened.canEnter, isTrue);
    expect(await store.meta('consent_record_pending_v1'), isNull);
    expect(gate.consentRecordOutstanding, isFalse);
    // 기록이 남았다: 로컬 철회 표시를 풀고 직접 동의했음을 표시한다.
    final history = await ConsentHistory(store).latest('fp-32hex');
    expect(history?['local_revoke'], isFalse);
  });

  test('without the pending record the gate would have opened (the record is what holds it)', () async {
    final gate = makeGate(FakeAccountServer());
    await gate.refreshNow();
    await store.setMeta('consent_record_pending_v1', 'fp-32hex');
    ConsentHistory.failAcceptedWritesForTest = true;
    expect((await gate.refreshNow()).reasons, contains('consent_record_pending'));
    await store.transaction((tx) => tx.delete('meta', where: 'key=?', whereArgs: ['consent_record_pending_v1']));
    expect((await gate.refreshNow()).state, 'ok');
  });

  test('a pending record of another account is dropped, not applied', () async {
    final gate = makeGate(FakeAccountServer());
    await store.setMeta('consent_record_pending_v1', 'someone-else');
    ConsentHistory.failAcceptedWritesForTest = true;
    expect((await gate.refreshNow()).state, 'ok');
    expect(await store.meta('consent_record_pending_v1'), isNull);
  });

  test('a record that cannot even store its intent (fingerprint error) is reported as outstanding', () async {
    final failing = _NoFingerprint()..setPhase(CommunityAccountPhase.connected);
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      config: testAuthConfig(),
      auth: failing,
      store: store,
      accountClient: FakeAccountServer().accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => null,
    );
    addTearDown(gate.dispose);
    await expectLater(gate.recordConsentAccepted(), throwsStateError);
    expect(gate.consentRecordOutstanding, isTrue);
  });

  test('a null account id throws instead of silently succeeding, and the next check records it', () async {
    // D210: null은 부재가 아니다 — 계정을 읽지 못하면 조용히 성공하지 않고
    // 보호 쪽(대기)으로 실패한다.
    auth.setPhase(CommunityAccountPhase.disconnected);
    final gate = makeGate(FakeAccountServer());
    await expectLater(gate.recordConsentAccepted(), throwsStateError);
    expect(gate.consentRecordOutstanding, isTrue);
    expect(await store.meta('consent_record_pending_v1'), isNull);

    auth.setPhase(CommunityAccountPhase.connected);
    final opened = await gate.refreshNow();
    expect(opened.canEnter, isTrue);
    expect(gate.consentRecordOutstanding, isFalse);
    final history = await ConsentHistory(store).latest('fp-32hex');
    expect(history?['local_revoke'], isFalse);
  });
}

class _NoFingerprint extends StubAuthService {
  @override
  Future<String?> sessionFingerprint() async => throw StateError('no fingerprint');
}
