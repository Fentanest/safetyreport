import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/services/community_auth_service.dart';

import '../community/fake_account.dart';

// Only the shared wait signal is injected; the real gate/client/cache run.
class _ServerWait extends CloudAvailability {
  _ServerWait(CommunityStore store) : super(store, 'https://proj.supabase.test') {
    nextAttemptAt = DateTime.now().add(const Duration(minutes: 10));
    rateLimited = true;
  }
  @override
  Future<bool> coolingDown() async => nextAttemptAt!.isAfter(DateTime.now());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
  });
  tearDown(() {
    CloudAvailability.shared = null;
    ConsentHistory.failAcceptedWritesForTest = false;
  });

  Future<_ServerWait> serverWait() async {
    final tmp = Directory.systemTemp.createTempSync('consent_wait_');
    final dbPath = '${tmp.path}/community.db';
    final store = await CommunityStore.open(
      scopeRoot: '$dbPath.scope',
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    final wait = _ServerWait(store);
    addTearDown(() async {
      if (identical(CloudAvailability.shared, wait)) {
        CloudAvailability.shared = null;
      }
      wait.dispose();
      await CommunityStore.closeForTest(dbPath);
      tmp.deleteSync(recursive: true);
    });
    return wait;
  }

  Future<({CommunityGate gate, CommunityAccountClient client})> setupGate(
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
      gate.dispose();
      await gate.idleForTest();
      await gate.persistForBackground();
    });
    if (initialRead) await gate.refreshNow();
    return (gate: gate, client: client);
  }

  Future<void> saveConsent(
    CommunityAccountClient client,
    CommunityGate gate,
  ) async {
    await client.consent(
      accessToken: 'fixture-token',
      policyVersion: '2026-09-28.1',
      consentTextSha256: 'abc',
      via: 'mobile_standalone',
      proofId: 'test-proof',
    );
    try {
      await gate.recordConsentAccepted();
    } catch (_) {}
    await gate.refreshAfterChange();
  }

  test(
    'saved consent during a server wait blocks entry without a new read, then confirms once wait clears',
    () async {
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      var accepted = false;
      final server = FakeAccountServer(
        status: () => accepted
            ? statusJson()
            : statusJson(consentState: 'none', consentPolicy: null),
      );
      final setup = await setupGate(auth, server);
      final wait = await serverWait();
      server.onConsent = () {
        accepted = true;
        CloudAvailability.shared = wait; // Concurrent server instruction when save finishes.
      };
      await saveConsent(setup.client, setup.gate);
      expect(server.count('/consent'), 1);
      expect(server.statusCalls, 1, reason: 'server wait forbids a new read');
      expect(setup.gate.canEnter, isFalse);
      expect(wait.nextAttemptAt!.isAfter(DateTime.now()), isTrue);

      CloudAvailability.shared = null;
      await setup.gate.refreshNow();
      expect(
        server.statusCalls,
        2,
        reason: 'mutation invalidates warm pre-consent cache',
      );
      expect(server.count('/consent'), 1);
      expect(setup.gate.canEnter, isTrue);
    },
  );

  test(
    'save waits for an older read and obtains a post-save status instead of joining the older result',
    () async {
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      var accepted = false;
      final server = FakeAccountServer(
        status: () => accepted
            ? statusJson()
            : statusJson(consentState: 'none', consentPolicy: null),
      )
        ..snapshotStatusBeforeDelay = true
        ..onConsent = () => accepted = true;
      final setup = await setupGate(auth, server);
      setup.client.statusReads!.invalidate();
      final oldReply = Completer<void>();
      server.statusDelay = oldReply.future;
      final pending = setup.gate.refreshNow();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(server.statusCalls, 2);

      final saving = saveConsent(setup.client, setup.gate);
      for (var i = 0; i < 50 && server.count('/consent') == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(server.count('/consent'), 1);
      server.statusDelay = null;
      oldReply.complete();
      await pending;
      await saving;

      expect(
        server.statusCalls,
        3,
        reason: 'the final read must start after save',
      );
      expect(setup.gate.canEnter, isTrue);
      expect(server.count('/consent'), 1);
    },
  );

  test(
    'unknown status after startup failure keeps canBrowse and canEnter closed',
    () async {
      final auth = StubAuthService()..setPhase(CommunityAccountPhase.connected);
      final server = FakeAccountServer()..statusFailures = 1;
      final setup = await setupGate(auth, server);
      expect(
        setup.gate.canBrowse,
        isFalse,
        reason: 'no verified owner/history grace at startup',
      );
      expect(setup.gate.canEnter, isFalse);
      expect(server.statusCalls, 1);
      expect(server.count('/consent'), 0);
    },
  );

  for (final holdVerification in [false, true]) {
    test(
      'record failure while the server shows consent at once: gate stays closed, retry records and opens${holdVerification ? ' (verification held after intent deletion)' : ''}',
      () async {
        final auth = _HeldG1Auth()..setPhase(CommunityAccountPhase.connected);
        var accepted = false;
        final server = FakeAccountServer(
          status: () => accepted
              ? statusJson()
              : statusJson(consentState: 'none', consentPolicy: null),
        );
        final tmp = Directory.systemTemp.createTempSync('consent_record_');
        final dbPath = '${tmp.path}/community.db';
        final store = await CommunityStore.open(
          scopeRoot: '$dbPath.scope',
          path: dbPath,
          factory: databaseFactoryFfi,
        );
        addTearDown(() async {
          ConsentHistory.failAcceptedWritesForTest = false;
          await CommunityStore.closeForTest(dbPath);
          tmp.deleteSync(recursive: true);
        });
        final setup = await setupGate(auth, server, store: store);
        server.onConsent = () {
          accepted = true;
          ConsentHistory.failAcceptedWritesForTest = true;
        };
        await saveConsent(setup.client, setup.gate);
        expect(server.count('/consent'), 1);
        expect(setup.gate.canEnter, isFalse);
        expect(setup.gate.state.reasons, contains('consent_record_pending'));
        // The intent survives: it is stored durably, so a later check records it.
        expect(await store.meta('consent_record_pending_v1'), 'fp-32hex');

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
        final recheck = setup.gate.refreshAfterChange();
        if (holdVerification) {
          for (var i = 0; i < 100 && !auth.awaitingG1; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(auth.awaitingG1, isTrue);
          // Intent deletion is an intermediate checkpoint, not a completed action.
          expect(await store.meta('consent_record_pending_v1'), isNull);
          expect(setup.gate.isChecking, isTrue);
          expect(setup.gate.state.reasons, contains('consent_record_pending'));
          expect(setup.gate.canEnter, isFalse);
          releaseVerification.complete();
        }
        await recheck;
        expect(
          server.count('/consent'),
          1,
          reason: 'recording again never saves the consent again',
        );
        expect(await store.meta('consent_record_pending_v1'), isNull);
        expect(
          setup.gate.state.reasons,
          isNot(contains('consent_record_pending')),
        );
        expect(setup.gate.consentRecordOutstanding, isFalse);
        expect(setup.gate.canEnter, isTrue);
      },
    );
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
