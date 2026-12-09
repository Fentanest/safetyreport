// 저장된 접근 거절 원문(출처 접두사 포함, 예: `writer:official_account_taken`)이 게이트
// 상태로 그대로 복사되어 계정 복구 화면(main.dart, 정확한 이름 비교)과 공유 판정
// (sharing_assembly.dart, 정확한 이름 비교)을 놓치던 결함의 재현·수리 시험.
// 옛 커밋 6be8023e의 시험을 바탕으로 했다. 그 시험의 `canContinueInitialSetup` 단언은
// 그 getter가 이 통합 줄기에 없어(e5f9692e에서 생긴 것) 뺐다. 값은 모두 합성 값이다.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';

/// main.dart의 계정 복구 화면(SetupScreen accountRecovery) 조건과 같은 이름 집합.
const _recoveryStates = {
  'official_account_mismatch',
  'official_account_taken',
  'official_account_change_required',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('one boundary turns a stored rejection into a gate state', () {
    for (final entry in {
      'writer:official_account_taken': 'official_account_taken',
      'writer:official_account_mismatch': 'official_account_mismatch',
      'invalidated:writer:official_account_taken': 'official_account_taken',
      'gate:db_owner_mismatch': 'db_owner_mismatch',
      'status:contributor_suspended': 'suspended',
      'contributor_suspended': 'suspended',
      'gate:update_required': 'update_required',
      'client_upgrade_required': 'update_required',
      'auth_required': 'kakao_reauth_required',
      'logout': 'kakao_required',
      'consent_revoked': 'consent_required',
      'invalidated:consent_revoked': 'consent_required',
      'needs_foreground': 'verification_required',
      'writer:writer_superseded': 'writer_superseded',
      'unknown:official_account_taken': 'verification_required',
      'writer:unknown_code': 'verification_required',
    }.entries) {
      test('${entry.key} → ${entry.value}', () {
        final state = gateStateForAccessRejection(entry.key);
        expect(state.state, entry.value);
        expect(state.canEnter, isFalse);
        expect(state.accessRejectionSource, entry.key);
        if (entry.key.contains('unknown')) {
          expect(state.reasons, ['access_rejection_unrecognized']);
        }
      });
    }
  });

  late Directory tmp;
  late String path;
  late CommunityStore store;
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.sharingSelected: true,
    });
    setUpSecureStorage();
    tmp = Directory.systemTemp.createTempSync('access_rejection_state');
    path = '${tmp.path}/community.db';
    store = await CommunityStore.open(
      scopeRoot: '$path.scope',
      path: path,
      factory: databaseFactoryFfi,
    );
    prefs = await SharedPreferences.getInstance();
  });

  tearDown(() async {
    await CommunityStore.closeForTest(path);
    tmp.deleteSync(recursive: true);
  });

  CommunityGate gateFor(FakeAccountServer server) {
    final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
    final gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official-test',
      checkDataOwner: ownerOk,
    );
    addTearDown(() async {
      gate.dispose();
      await gate.idleForTest();
    });
    return gate;
  }

  Future<SharingServerDecision> sharingDecision(CommunityGate gate) async =>
      (await assembleSharingStatus(
        requireFreshSharing: () async => gate.state,
        store: store,
      ).check()).server;

  /// AccessEvidence.changed의 변환은 게이트의 비동기 리스너에서 끝나고, 그 결과가
  /// 게이트 상태 변경 알림으로 드러난다. 그 알림을 완료 신호로 기다린다.
  /// (5초 상한은 멈춤을 실패로 바꾸는 안전장치이고, 대기 조건이 아니다.)
  Future<void> waitGateState(CommunityGate gate, String state) async {
    if (gate.state.state == state) return;
    final reached = Completer<void>();
    void check() {
      if (gate.state.state == state && !reached.isCompleted) reached.complete();
    }

    gate.addListener(check);
    try {
      check();
      await reached.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () =>
            fail('gate stayed ${gate.state.state}, expected $state'),
      );
    } finally {
      gate.removeListener(check);
    }
  }

  Future<void> waitForStatus(FakeAccountServer server) async {
    while (server.statusCalls == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  for (final code in ['official_account_taken', 'official_account_mismatch']) {
    test(
      'connection refused with $code: account recovery state, sharing "denied"',
      () async {
        final server = FakeAccountServer(
          registerThrows: {'code': code, 'message': 'fixed failure'},
        );
        final gate = gateFor(server);
        await gate.refreshNow();
        // 다른 isolate용 신호(AccessEvidence.changed)를 받는 리스너의 변환이
        // 게이트 상태 알림으로 끝난다.
        await waitGateState(gate, code);
        // 저장 원문은 출처 접두사를 가진 그대로다(다른 엔진이 읽는 계약).
        expect(await AccessEvidence(store, prefs).rejection(), 'writer:$code');
        expect(gate.state.state, code);
        expect(gate.canEnter, isFalse);
        expect(_recoveryStates, contains(gate.state.state));
        expect(await sharingDecision(gate), SharingServerDecision.denied);
        expect((await store.context())?['state'] == 'active', isFalse);
      },
    );
  }

  for (final cached in [false, true]) {
    test(
      'stored ${cached ? 'cache record' : 'rejection'} from another engine uses the same conversion',
      () async {
        final server = FakeAccountServer();
        final gate = gateFor(server);
        if (cached) {
          await prefs.setString(
            CommunityGate.gateCacheKey,
            jsonEncode({'state': 'invalidated:writer:official_account_taken'}),
          );
          AccessEvidence.notifyChanged();
        } else {
          await AccessEvidence(
            store,
            prefs,
          ).reject('writer:official_account_taken');
        }
        await waitGateState(gate, 'official_account_taken');
        await gate.persistForBackground();
        expect(gate.state.state, 'official_account_taken');
        expect(gate.canEnter, isFalse);
        expect(server.count('/connections'), 0);
        expect(await sharingDecision(gate), SharingServerDecision.denied);
        // 캐시는 거절로 남는다. 화면 이름 자체가 접근 거절이면 그 이름(예전과 같음).
        await prefs.reload();
        final cacheState = AccessEvidence.decode(
          prefs.getString(CommunityGate.gateCacheKey),
        )?['state'];
        expect(cacheState, 'official_account_taken');
        expect(explicitAccessDenial(cacheState as String), isTrue);
        expect(await AccessEvidence(store, prefs).rejection(), isNotNull);
        if (!cached) {
          // 저장 원문은 바꾸지 않는다.
          expect(
            await AccessEvidence(store, prefs).rejection(),
            'writer:official_account_taken',
          );
        }
      },
    );
  }

  test(
    'a stored logout keeps the cache name kakao_required (read as neutral elsewhere)',
    () async {
      final gate = gateFor(FakeAccountServer());
      expect((await gate.refreshNow()).canEnter, isTrue);
      // 통과 결과의 캐시 기록(비동기)이 끝난 뒤에 거절 기록을 넣는다.
      await gate.persistForBackground();
      await AccessEvidence(store, prefs).reject('logout');
      await waitGateState(gate, 'kakao_required');
      expect(gate.state.state, 'kakao_required');
      await gate.persistForBackground();
      await prefs.reload();
      expect(
        AccessEvidence.decode(
          prefs.getString(CommunityGate.gateCacheKey),
        )?['state'],
        'kakao_required',
      );
    },
  );

  test(
    'a cached "could not confirm" stays a denial after the gate shows it',
    () async {
      final gate = gateFor(FakeAccountServer());
      // 통과 상태에서 시작해야 거절 신호가 상태를 바꾸고 캐시를 다시 쓴다.
      expect((await gate.refreshNow()).canEnter, isTrue);
      // 통과 결과의 캐시 기록(비동기)이 끝난 뒤에 다른 엔진의 거절 기록을 넣는다.
      await gate.persistForBackground();
      await prefs.setString(
        CommunityGate.gateCacheKey,
        jsonEncode({'state': 'invalidated:needs_foreground'}),
      );
      AccessEvidence.notifyChanged();
      await waitGateState(gate, 'verification_required');
      expect(gate.state.state, 'verification_required');
      // 화면 이름(verification_required)은 접근 거절이 아니다. 캐시가 그 이름으로 덮이면
      // 저장 거절이 사라져 다른 엔진이 다시 열 수 있다.
      await gate.persistForBackground();
      await prefs.reload();
      expect(
        AccessEvidence.decode(
          prefs.getString(CommunityGate.gateCacheKey),
        )?['state'],
        'invalidated:needs_foreground',
      );
      expect(await AccessEvidence(store, prefs).rejection(), isNotNull);
    },
  );

  test(
    'a rejection that lands during the status read uses the same conversion',
    () async {
      final server = FakeAccountServer();
      final delayed = Completer<void>();
      server.statusDelay = delayed.future;
      final gate = gateFor(server);
      final refresh = gate.refreshNow();
      await waitForStatus(server);
      await AccessEvidence(
        store,
        prefs,
      ).reject('writer:official_account_mismatch');
      delayed.complete();
      final result = await refresh;
      expect(result.state, 'official_account_mismatch');
      expect(result.accessRejectionSource, 'writer:official_account_mismatch');
      await waitGateState(gate, 'official_account_mismatch');
      expect(gate.state.state, 'official_account_mismatch');
      expect(gate.canEnter, isFalse);
      expect(server.count('/connections'), 0);
      expect(await store.activeContext(), isNull);
      expect(await store.meta('ingest_status'), isNull);
    },
  );

  for (final fence in ['receipt only', 'legacy denial', 'receipt and denial']) {
    test('status cannot reopen sharing after a $fence arrives', () async {
      final delayed = Completer<void>();
      final server = FakeAccountServer()..statusDelay = delayed.future;
      final gate = gateFor(server);
      final refresh = gate.refreshNow();
      await waitForStatus(server);

      final receipt = fence == 'legacy denial'
          ? null
          : jsonEncode({
              'v': 1,
              'change_id': 'synthetic-change',
              'target_digest': 'synthetic-target',
              'remote_disposition': 'pending',
              'remote_scopes': [
                {'unresolved': true},
              ],
              'external_stamp': 'synthetic-external',
              'fenced_sql_stamp': 'synthetic-sql',
            });
      if (receipt != null) {
        await store.setMeta(sharedScopeChangeRecordKey, receipt);
      }
      final rejection = switch (fence) {
        'legacy denial' => 'official_account_change_required',
        'receipt and denial' => 'writer:official_account_mismatch',
        _ => null,
      };
      if (rejection != null) {
        await AccessEvidence(store, prefs).reject(rejection);
      }
      delayed.complete();

      final result = await refresh;
      expect(result.state, 'verification_required');
      expect(result.canEnter, isFalse);
      expect(result.accessRejectionSource, isNull);
      expect((await gate.refreshNow()).state, 'verification_required');
      expect(gate.canEnter, isFalse);
      expect(server.statusCalls, 1);
      expect(server.count('/connections'), 0);
      expect(await store.activeContext(), isNull);
      expect(await store.meta('ingest_status'), isNull);
      expect(await store.meta(sharedScopeChangeRecordKey), receipt);
      expect(await AccessEvidence(store, prefs).rejection(), rejection);
      await gate.persistForBackground();
      await prefs.reload();
      final cache = AccessEvidence.decode(
        prefs.getString(CommunityGate.gateCacheKey),
      );
      expect(cache?['state'], 'verification_required');
    });
  }
}
