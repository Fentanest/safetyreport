import 'dart:convert';
// (revoke pending lock) Gate review fixes (mobile-review 1, 4, 5, 7, 8, 16 + low items): a revoked account can log in
// again and reach the consent screen, Client mode is not locked by an unreachable PC, upgrade
// seeding of the 72-hour grace, and the background withdrawal retry back-off.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/community_server_link_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

/// Session whose server account can change while the Kakao member stays (D282-1).
class _RejoinAuth extends StubAuthService {
  String fingerprint = 'fp-deleted-account';
  @override
  Future<String?> sessionFingerprint() async =>
      state.value.phase == CommunityAccountPhase.disconnected
      ? null
      : fingerprint;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late StubAuthService auth;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    tmp = await Directory.systemTemp.createTemp('gate_review_test');
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$dbPath.scope', 
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
  });
  tearDown(() async {
    CommunityReset.resetForTest();
    CommunityReset.pauseForegroundRetry();
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  CommunityGate makeGate(
    FakeAccountServer server, {
    String mode = 'standalone',
    Future<CommunityGateLinkResult> Function()? serverGate,
  }) {
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      serverGate: serverGate ?? pcGateOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => mode,
      officialAccountId: () async => 'User@Example.com',
    );
    addTearDown(gate.dispose);
    return gate;
  }

  group('revoke pending without a usable session', () {
    for (final phase in [
      CommunityAccountPhase.reauthRequired,
      CommunityAccountPhase.disconnected,
    ]) {
      test('stays revoke_pending when the session is $phase', () async {
        final server = FakeAccountServer(status: () => statusJson());
        final gate = makeGate(server);
        await CommunityReset.begin(store, 'g', auth: auth, client: server.accountClient());
        auth.setPhase(phase);
        await gate.refreshNow();
        expect(gate.state.state, 'revoke_pending');
        expect(gate.canEnter, isFalse);
        expect(gate.canBrowse, isFalse);
      });
    }

    test('stays revoke_pending when the token is gone', () async {
      final server = FakeAccountServer(status: () => statusJson());
      final gate = makeGate(server);
      await CommunityReset.begin(store, 'g', auth: auth, client: server.accountClient());
      auth.tokenResult = null;
      await gate.refreshNow();
      expect(gate.state.state, 'revoke_pending');
    });
  });
  group('revoke completes', () {
    test('after a fresh login keeps that session and shows the consent screen (one login only)', () async {
      var current = statusJson();
      final server = FakeAccountServer(status: () => current);
      final gate = makeGate(server);
      expect((await gate.refreshNow()).canEnter, isTrue);
      await CommunityReset.begin(store, 'g', auth: auth, client: server.accountClient());
      auth.tokenResult = null; // the token is gone, so the revoke cannot complete
      expect(await CommunityReset.attempt(store, auth: auth, client: server.accountClient(), force: true), isFalse);
      expect(await CommunityReset.pending(store), isNotNull);
      auth.setPhase(CommunityAccountPhase.disconnected);
      // Fresh Kakao login made while the revoke is pending.
      current = statusJson(consentState: 'revoked');
      auth.tokenResult = 'fresh-token';
      // 이번 실행의 새 로그인으로 둔다(D216: 묵은 세션 정리에서 제외, S1과 구분 유지).
      auth.connectedAt = DateTime.now().toUtc().toIso8601String();
      auth.setPhase(CommunityAccountPhase.connected);
      // 완료 조건은 최종 관찰값으로 잡는다(상한 5s). revoke_pending 삭제 직후에
      // 멈추면 연결·캐시 정리가 끝나기 전 상태를 볼 수 있다(P2-D).
      var completed = false;
      for (var i = 0; i < 100 && !completed; i++) {
        completed =
            (await gate.refreshNow()).state == 'consent_required';
        if (!completed) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
      expect(completed, isTrue, reason: 'revoke completed');
      expect(await CommunityReset.pending(store), isNull,
          reason: 'revoke completed');
      expect(auth.state.value.phase, CommunityAccountPhase.connected, reason: 'no second login');
      gate.invalidate('poll');
      expect((await gate.refreshNow()).state, 'consent_required');
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(gate.canEnter, isFalse);
      expect(await store.activeContext(), isNull);
      // Let the gate-started attempt finish releasing its lease before the store is closed.
      for (var i = 0; i < 100; i++) {
        if (await CommunityReset.attempt(store, auth: auth)) break; // false while the attempt is in flight
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await Future<void>.delayed(const Duration(milliseconds: 500)); // background gate refresh settles
    });

    test('with the original session disconnects to the Kakao step (unchanged)', () async {
      final server = FakeAccountServer(status: () => statusJson());
      await CommunityReset.begin(store, 'g', auth: auth, client: server.accountClient());
      // tearDown의 resetForTest()가 static in-flight를 정리하므로 재시도 우회가 필요 없다.
      expect(
        await CommunityReset.attempt(store,
            auth: auth, client: server.accountClient(), force: true),
        isTrue,
      );
      expect(await CommunityReset.pending(store), isNull);
      expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    });
  });

  // D282-1: Kakao unlink deletes the server account. A withdrawal still
  // waiting for that account can never finish with it. The same Kakao member
  // signing in again (new account id) ends the wait; anyone else keeps the
  // "sign in with the withdrawing account" guidance. Synthetic values only.
  group('withdrawal pending while the account was deleted', () {
    late _RejoinAuth rejoin;
    late FakeAccountServer server;

    Future<CommunityGate> pendingThenRelogin({
      required String? member,
      bool legacyItem = false,
    }) async {
      rejoin = _RejoinAuth()..setPhase(CommunityAccountPhase.connected);
      server = FakeAccountServer(
        status: () =>
            statusJson(consentState: 'none', fingerprint: 'fp-new-account'),
      );
      await CommunityReset.begin(
        store,
        'g',
        auth: rejoin,
        client: server.accountClient(),
      );
      CommunityReset.pauseForegroundRetry();
      if (legacyItem) {
        final item = (await CommunityReset.pending(store))!..remove('kakao_id');
        await store.setMeta('revoke_pending', jsonEncode(item));
      }
      // The server deleted the account; the user signs in with Kakao again.
      rejoin
        ..fingerprint = 'fp-new-account'
        ..kakaoId = member
        ..connectedAt = DateTime.now().toUtc().toIso8601String();
      final gate = CommunityGate(
        checkDataOwner: ownerOk,
        serverGate: pcGateOk,
        config: testAuthConfig(),
        auth: rejoin,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => 'standalone',
        officialAccountId: () async => 'User@Example.com',
      );
      addTearDown(gate.dispose);
      return gate;
    }

    int revokeCalls() => server.requests
        .where((r) => r.url.path.endsWith('/consent-revoke'))
        .length;

    test('the pending item records the Kakao member who asked', () async {
      await pendingThenRelogin(member: '910001');
      expect((await CommunityReset.pending(store))!['kakao_id'], '910001');
    });

    test('same member, new account: the wait ends and consent is asked', () async {
      final gate = await pendingThenRelogin(member: '910001');
      final state = await gate.refreshNow();
      expect(state.state, 'consent_required');
      expect(gate.revokeAccountMismatch, isFalse);
      expect(await CommunityReset.pending(store), isNull);
      expect(rejoin.state.value.phase, CommunityAccountPhase.connected,
          reason: 'the new login is kept (no second login)');
      expect(revokeCalls(), 0,
          reason: 'nothing is revoked with the new account');
      gate.invalidate('poll');
      expect((await gate.refreshNow()).state, 'consent_required',
          reason: 'not a one-off: the guidance does not come back');
    });

    test('the same (not deleted) account is never finished locally', () async {
      final gate = await pendingThenRelogin(member: '910001');
      // Same account as the one that asked: only the server revoke may end it.
      rejoin
        ..fingerprint = 'fp-deleted-account'
        ..tokenResult = null;
      expect(await CommunityReset.finishIfRejoined(store, auth: rejoin), isFalse);
      expect((await gate.refreshNow()).state, 'revoke_pending');
      expect(gate.revokeAccountMismatch, isFalse);
      expect(await CommunityReset.pending(store), isNotNull);
    });

    test('the login-triggered attempt also ends it', () async {
      await pendingThenRelogin(member: '910001');
      expect(
        await CommunityReset.attempt(store,
            auth: rejoin, client: server.accountClient(), force: true),
        isTrue,
      );
      expect(await CommunityReset.pending(store), isNull);
      expect(rejoin.state.value.phase, CommunityAccountPhase.connected);
      expect(revokeCalls(), 0);
    });

    for (final (label, member, legacy) in [
      ('a different Kakao member', '910002', false),
      ('an unreadable Kakao member', null, false),
      ('an item written before the member was recorded', '910001', true),
    ]) {
      test('$label keeps the withdrawing-account guidance', () async {
        final gate = await pendingThenRelogin(
          member: member,
          legacyItem: legacy,
        );
        expect((await gate.refreshNow()).state, 'revoke_pending');
        expect(gate.revokeAccountMismatch, isTrue);
        expect(await CommunityReset.pending(store), isNotNull);
        expect(
          await CommunityReset.attempt(store,
              auth: rejoin, client: server.accountClient(), force: true),
          isFalse,
        );
        expect(await CommunityReset.pending(store), isNotNull);
        expect(revokeCalls(), 0);
      });
    }
  });
}
