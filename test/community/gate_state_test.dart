// CommunityGate — 캐시·무효화·연결 등록·컨텍스트 기록 (네트워크 없이 가짜 주입).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_wiring.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart'
    show AuthCommitFenceBindings, AuthFenceWait, ExternalAuthSession;
import 'package:safetyreport/community/auth/official_account_change_completion.dart'
    show officialAccountChangeCompletionKey;
import 'package:safetyreport/community/auth/pending_account_change.dart'
    show officialChangeTargetDigest;
import 'package:safetyreport/community/auth/shared_scope_assessment.dart'
    show sharedScopeChangeRecordKey;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/sharing/sharing_recovery.dart';
import 'package:safetyreport/community/sharing/first_share_confirmation.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/share_job_progress.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/community/soft_reset.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/upload/community_uploader.dart'
    show CommunityTokenSource;
import 'package:safetyreport/services/file_storage.dart'
    show DatabaseStorageBusy;
import 'package:safetyreport/services/community_auth_link_channel.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_database_exchange.dart';
import 'package:safetyreport/widgets/device_sharing_status.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fake_account.dart';
import 'sharing_fixture.dart';
import '../support/legacy_unshared_owner_change.dart';

class _BackgroundToken implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'background-token');
}

class _FirstShareAuth extends StubAuthService {
  static const owner = '550e8400-e29b-41d4-a716-446655440000';
  static const login = 'fixture-login';

  @override
  Future<String?> sessionFingerprint() async => normalContributor(owner);

  @override
  Future<ExternalAuthSession?> externalAuthSession() async => const ExternalAuthSession(
    ownerId: owner,
    loginInstance: login,
    usable: true,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late StubAuthService auth;
  late FakeAccountServer server;

  Future<CommunityStore> openStore() => CommunityStore.open(
    scopeRoot: '$dbPath.scope',
    path: dbPath,
    factory: databaseFactoryFfi,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    setUpSecureStorage();
    tmp = await Directory.systemTemp.createTemp('gate_state_test');
    dbPath = '${tmp.path}/community.db';
    store = await openStore();
    auth = StubAuthService();
    auth.setPhase(CommunityAccountPhase.connected);
    server = FakeAccountServer();
  });

  tearDown(() async {
    CommunityReset.resetForTest();
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  CommunityGate makeGate({
    String Function()? configStatus,
    String Function()? appMode,
    Future<String?> Function()? officialAccountId,
  }) {
    final gate = CommunityGate(
      checkDataOwner: ownerOk,
      serverGate: pcGateOk,
      config: testAuthConfig(),
      auth: auth,
      takeoverProofForTest: fakeTakeoverProof,
      store: store,
      accountClient: server.accountClient(),
      configStatus: configStatus ?? () => 'ok',
      appMode: appMode ?? () => 'standalone',
      officialAccountId: officialAccountId ?? () async => 'User@Example.com',
    );
    addTearDown(gate.dispose);
    return gate;
  }

  group('storage-only signed-out gate', () {
    Future<CommunityGate> makeStorageOnlyGate({
      String Function()? appMode,
      int Function()? datasetGeneration,
      Future<String?> Function()? officialAccountId,
    }) async {
      final oldBootstrap = AuthCommitFenceBindings.productBootstrap;
      AuthCommitFenceBindings.productBootstrap = () async =>
          throw const AuthFenceWait('sharing_not_allowed');
      addTearDown(
        () => AuthCommitFenceBindings.productBootstrap = oldBootstrap,
      );
      final service = CommunityAuthService(
        config: testAuthConfig(),
        storage: const FlutterSecureStorage(),
      );
      addTearDown(service.state.dispose);
      await service.load();
      expect(service.verifiedGateSession?.storageOnly, isTrue);
      final gate = CommunityGate(
        config: testAuthConfig(),
        auth: service,
        store: store,
        accountClient: server.accountClient(),
        appMode: appMode ?? () => 'standalone',
        datasetGeneration: datasetGeneration,
        officialAccountId: officialAccountId,
      );
      addTearDown(gate.dispose);
      return gate;
    }

    const official = 'fixture-official';
    final personalReceipt = <String, Object?>{
      'v': 1,
      'change_id': '11111111-2222-4333-8444-555555555555',
      'target_digest': officialChangeTargetDigest(official),
      'remote_disposition': 'not_applicable',
      'remote_scopes': <Object?>[],
      'external_stamp': '1' * 64,
      'fenced_sql_stamp': '2' * 64,
    };

    for (final (name, raw, completed, allowed) in [
      (
        'personal setup receipt for this account',
        jsonEncode(personalReceipt),
        false,
        true,
      ),
      (
        'pending sharing change',
        jsonEncode({...personalReceipt, 'remote_disposition': 'pending'}),
        false,
        false,
      ),
      (
        'confirmed sharing change',
        jsonEncode({...personalReceipt, 'remote_disposition': 'confirmed'}),
        false,
        false,
      ),
      (
        'a separate shared completion',
        jsonEncode(personalReceipt),
        true,
        false,
      ),
      (
        'personal receipt for another account',
        jsonEncode({
          ...personalReceipt,
          'target_digest': officialChangeTargetDigest('another-account'),
        }),
        false,
        false,
      ),
      ('unparseable receipt', '{', false, false),
      (
        'receipt with a remote scope',
        jsonEncode({
          ...personalReceipt,
          'remote_scopes': [
            {'owner': 'old-owner'},
          ],
        }),
        false,
        false,
      ),
      (
        'receipt with extra fields',
        jsonEncode({...personalReceipt, 'extra': true}),
        false,
        false,
      ),
      (
        'receipt with an invalid stamp',
        jsonEncode({...personalReceipt, 'external_stamp': 'invalid'}),
        false,
        false,
      ),
      (
        'receipt with an invalid change ID',
        jsonEncode({...personalReceipt, 'change_id': 'invalid'}),
        false,
        false,
      ),
    ]) {
      test(
        '$name ${allowed ? 'settles the check' : 'holds the unpublished session'}',
        () async {
          final gate = await makeStorageOnlyGate(
            officialAccountId: () async => official,
          );
          await store.setMeta(sharedScopeChangeRecordKey, raw);
          if (completed) {
            await store.setMeta(officialAccountChangeCompletionKey, '{}');
          }
          final state = await gate.refreshNow();
          expect(gate.isChecked, allowed);
          expect(gate.canEnter, isFalse);
          if (allowed) {
            expect(state.state, 'kakao_required');
          } else {
            expect(state.reasons, contains('auth_preparation_pending'));
          }
          expect(await store.meta(sharedScopeChangeRecordKey), raw);
          expect(await store.context(), isNull);
          expect(server.statusCalls, 0);
        },
      );
    }

    for (final savedOfficial in [null, '']) {
      for (final (name, raw, allowed) in [
        ('private receipt', jsonEncode(personalReceipt), true),
        ('damaged JSON', '{', false),
        (
          'receipt with extra fields',
          jsonEncode({...personalReceipt, 'extra': true}),
          false,
        ),
        (
          'invalid target digest',
          jsonEncode({...personalReceipt, 'target_digest': 'invalid'}),
          false,
        ),
        (
          'actual pending sharing change',
          jsonEncode({
            ...personalReceipt,
            'remote_disposition': 'pending',
            'remote_scopes': [
              {'owner': 'fixture-owner'},
            ],
          }),
          false,
        ),
        (
          'completed sharing change',
          jsonEncode({...personalReceipt, 'remote_disposition': 'confirmed'}),
          false,
        ),
      ]) {
        test(
          '$name with ${savedOfficial == null ? 'no' : 'an empty'} configured official ID',
          () async {
            final gate = await makeStorageOnlyGate(
              officialAccountId: () async => savedOfficial,
            );
            await store.setMeta(sharedScopeChangeRecordKey, raw);
            final verdict = await gate.refreshNow();
            expect(gate.isChecked, allowed);
            expect(gate.canEnter, isFalse);
            expect(
              verdict.state,
              allowed ? 'kakao_required' : 'verification_required',
            );
            expect(await store.meta(sharedScopeChangeRecordKey), raw);
            expect(await store.context(), isNull);
            expect(server.statusCalls, 0);
          },
        );
      }
    }

    test(
      'private receipt still holds the check in a non-writer mode',
      () async {
        final gate = await makeStorageOnlyGate(
          appMode: () => 'server',
          officialAccountId: () async => official,
        );
        final raw = jsonEncode(personalReceipt);
        await store.setMeta(sharedScopeChangeRecordKey, raw);
        expect(
          (await gate.refreshNow()).reasons,
          contains('auth_preparation_pending'),
        );
        expect(gate.isChecked, isFalse);
        expect(gate.canEnter, isFalse);
        expect(await store.meta(sharedScopeChangeRecordKey), raw);
        expect(server.statusCalls, 0);
      },
    );

    for (final savedOfficial in [official, null]) {
      for (final private in [true, false]) {
        test(
          'legacy ${private ? 'private' : 'shared'} pending receipt with ${savedOfficial == null ? 'no' : 'a matching'} official ID',
          () async {
            final gate = await makeStorageOnlyGate(
              officialAccountId: () async => savedOfficial,
            );
            var raw = await seedLegacyUnsharedOwnerChange(
              store,
              targetDigest: officialChangeTargetDigest(official),
            );
            final before = await store.context();
            if (!private) {
              final record = jsonDecode(raw) as Map;
              final scope = (record['remote_scopes'] as List).single as Map;
              scope['owner'] = 'fixture-owner';
              raw = jsonEncode(record);
              await store.setMeta(sharedScopeChangeRecordKey, raw);
            }
            final verdict = await gate.refreshNow();
            expect(gate.isChecked, private);
            expect(gate.canEnter, isFalse);
            expect(
              verdict.state,
              private ? 'kakao_required' : 'verification_required',
            );
            expect(await store.meta(sharedScopeChangeRecordKey), raw);
            expect(await store.context(), before);
            expect(server.statusCalls, 0);
          },
        );
      }
    }

    const exchangeReasons = [
      'database_exchange',
      'database_exchange_recovery',
    ];

    test(
      'personal restore keeps the sharing check settled after restart',
      () async {
        final originalGate = await makeStorageOnlyGate();
        expect((await originalGate.refreshNow()).state, 'kakao_required');
        expect(await store.context(), isNull);
        final destination = '${tmp.path}/personal.db';
        final prepared = '${tmp.path}/prepared.db';
        for (final (path, reportId) in [(destination, 1), (prepared, 2)]) {
          final db = await databaseFactoryFfi.openDatabase(path);
          try {
            await db.execute('CREATE TABLE reports(id INTEGER PRIMARY KEY)');
            await db.insert('reports', {'id': reportId});
          } finally {
            await db.close();
          }
        }
        await LocalDatabaseExchange.publish(
          destination: destination,
          prepared: prepared,
          reason: 'restore',
          store: store,
          commit: () async {
            await File(prepared).rename(destination);
          },
        );
        expect(await store.context(), isNull);

        await CommunityStore.closeForTest(dbPath);
        store = await openStore();
        final restartedGate = await makeStorageOnlyGate();
        expect((await restartedGate.refreshNow()).state, 'kakao_required');
        expect(restartedGate.isChecked, isTrue);
        expect(
          deviceSharingChecking(await restartedGate.deviceSharingVerdict),
          isFalse,
        );
        expect(await store.context(), isNull);
        expect(server.statusCalls, 0);
      },
    );

    for (final reason in ['mode_change', 'dataset_change', ...exchangeReasons]) {
      test('empty $reason context allows the signed-out check', () async {
        final gate = await makeStorageOnlyGate();
        await store.deactivateContext(reason);
        final before = await store.context();
        final verdict = await gate.refreshNow();
        expect(gate.isChecked, isTrue);
        expect(gate.canEnter, isFalse);
        expect(verdict.state, 'kakao_required');
        expect(await store.context(), before);
        expect(server.statusCalls, 0);
      });
    }

    for (final (name, context) in <(String, Map<String, Object?>)>[
      ('active context', {'state': 'active'}),
      (
        'saved dataset',
        {
          'state': 'inactive',
          'inactive_reason': 'mode_change',
          'dataset_key': 'fixture-dataset',
        },
      ),
      (
        'saved verification time',
        {
          'state': 'inactive',
          'inactive_reason': 'dataset_change',
          'verified_at': '2026-12-01T00:00:00.000Z',
        },
      ),
      for (final reason in exchangeReasons)
        for (final (field, value) in [
          ('dataset_key', 'fixture-dataset'),
          ('verified_at', '2026-12-01T00:00:00.000Z'),
        ])
          (
            '$reason with saved $field',
            {'state': 'inactive', 'inactive_reason': reason, field: value},
          ),
      for (final reason in [
        'consent_revoked',
        'cloud_unavailable',
        'official_account_change',
        'gate:suspended',
        null,
      ])
        (
          'inactive reason $reason',
          {'state': 'inactive', 'inactive_reason': reason},
        ),
    ]) {
      test('$name still holds the unpublished session', () async {
        final gate = await makeStorageOnlyGate();
        await store.db.insert('context', {'id': 1, ...context});
        final before = await store.context();
        final result = await gate.refreshNow();
        expect(result.reasons, contains('auth_preparation_pending'));
        expect(gate.isChecked, isFalse);
        expect(gate.canEnter, isFalse);
        expect(await store.context(), before);
        expect(server.statusCalls, 0);
      });
    }

    for (final reason in ['mode_change', 'dataset_change']) {
      for (final retainedIdentity in [false, true]) {
        test(
          '$reason preserves ${retainedIdentity ? 'shared identity' : 'a neutral placeholder'}',
          () async {
            var mode = reason == 'mode_change' ? 'unselected' : 'standalone';
            var dataset = 0;
            final gate = await makeStorageOnlyGate(
              appMode: () => mode,
              datasetGeneration: () => dataset,
            );
            if (retainedIdentity) {
              await store.setContext({
                for (final key in contextFields)
                  key: key == 'writer_epoch' ? 7 : 'fixture-$key',
              });
            } else {
              await store.deactivateContext('gate:kakao_required');
            }
            final before = (await store.context())!;
            if (reason == 'mode_change') {
              mode = 'standalone';
            } else {
              dataset++;
            }
            gate.onAppModeChanged();
            await gate.refreshNow();
            await pumpEventQueue();
            expect(await store.context(), {
              ...before,
              'state': 'inactive',
              if (retainedIdentity) 'inactive_reason': reason,
            });
            expect(gate.isChecked, !retainedIdentity);
            expect(server.statusCalls, 0);
          },
        );
      }
    }
  });

  test('F13: fresh cache needs no re-login and no extra HTTP', () async {
    final gate = makeGate();
    final first = await gate.refreshNow();
    expect(first.canEnter, isTrue);
    expect(server.statusCalls, 1);
    expect(gate.isChecked, isTrue);
    final second = await gate.requireFresh();
    expect(second.canEnter, isTrue);
    expect(server.statusCalls, 1, reason: '유효 캐시면 재요청 없음');
    final ctx = await store.context();
    expect(ctx?['state'], 'active');
    expect(ctx?['contributor_fingerprint'], 'fp-32hex');
    expect(ctx?['dataset_key'], isNotNull);
    expect((ctx?['dataset_key'] as String).length, 64);
  });

  test(
    'restored session with unavailable token does not ask for Kakao login',
    () async {
      auth.tokenResult = null;
      final gate = makeGate();
      final state = await gate.refreshNow();
      expect(state.state, 'cloud_unavailable');
      expect(gate.notice, CommunityGate.cloudUnavailableMessage);
      expect(state.canEnter, isFalse);
      expect(server.statusCalls, 0);
    },
  );

  test('F14: revoke resets login; policy change preserves login and locks consent', () async {
    final gate = makeGate();
    expect((await gate.refreshNow()).canEnter, isTrue);

    server = FakeAccountServer(
      status: () => statusJson(consentState: 'revoked', consentPolicy: null),
    );
    final gate2 = CommunityGate(
      checkDataOwner: ownerOk,
      serverGate: pcGateOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      officialAccountId: () async => 'User@Example.com',
    );
    addTearDown(gate2.dispose);
    final revoked = await gate2.refreshNow();
    expect(revoked.state, 'kakao_required');
    expect((await store.context())?['state'], 'inactive');

    auth.setPhase(CommunityAccountPhase.connected);
    final server3 = FakeAccountServer(
      status: () => statusJson(consentState: 'outdated', consentPolicy: '2026-01-01.1'),
    );
    final gate3 = CommunityGate(
      checkDataOwner: ownerOk,
      serverGate: pcGateOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server3.accountClient(),
      configStatus: () => 'ok',
      officialAccountId: () async => 'User@Example.com',
    );
    addTearDown(gate3.dispose);
    expect((await gate3.refreshNow()).state, 'consent_required');
    // Background checks started by the login change must finish before the store is closed.
    await Future<void>.delayed(const Duration(milliseconds: 300));
  });

  // 2026-09-27 사용자 결정: 이 기기의 신고 자료가 다른 카카오 계정 것이면 들어가지 않는다(PC services/community_gate.py 와 같음).
  CommunityGate ownerGate(Future<String> Function(String?) check, {String mode = 'standalone'}) {
    final gate = CommunityGate(
      checkDataOwner: check,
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

  bool registered() => server.requests.any((r) => r.url.path.endsWith('/connections'));

  test('another account on this device data: db_owner_mismatch, no writer connection, upload context off', () async {
    final seen = <String?>[];
    final gate = ownerGate((id) async {
      seen.add(id);
      return 'mismatch';
    });
    final st = await gate.refreshNow();
    expect(st.state, 'db_owner_mismatch');
    expect(st.canEnter, isFalse);
    expect(seen, ['910001'], reason: '로그인한 카카오 회원번호로 확인');
    expect(registered(), isFalse, reason: '다른 계정의 자료가 남아 있으면 writer 연결도 만들지 않는다');
    expect((await store.context())?['state'] != 'active', isTrue);
  });

  test('unknown Kakao id blocks entry as verification_required and never stamps', () async {
    auth.kakaoId = null;
    final gate = ownerGate((id) async => id == null ? 'unknown' : 'ok');
    final st = await gate.refreshNow();
    expect(st.state, 'verification_required');
    expect(st.reasons, contains('data_owner_unverified'));
    expect(st.reasons, contains('kakao_id_missing'));
    expect(registered(), isFalse);
  });

  test('DB open failure is distinguished from authentication and retry can enter', () async {
    var failing = true;
    final gate = ownerGate((_) async {
      if (failing) throw StateError('database is locked');
      return 'ok';
    });
    final blocked = await gate.refreshNow();
    expect(blocked.canEnter, isFalse);
    expect(blocked.reasons, ['data_owner_unverified', 'local_db_unavailable']);
    expect(registered(), isFalse);
    failing = false;
    expect((await gate.refreshNow()).canEnter, isTrue);
  });

  test('refresh keeps a passed gate and logs a non-DB failure by checkpoint', () async {
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    var fail = false;
    final gate = makeGate(
      officialAccountId: () async {
        if (fail) throw const FormatException('private-account-canary@example.invalid');
        return 'User@Example.com';
      },
    );
    expect((await gate.refreshNow()).canEnter, isTrue);
    fail = true;
    expect((await gate.refreshNow()).canEnter, isTrue);
    final diag = lines.singleWhere((line) => line.contains('"step":"gate_refresh"'));
    expect(diag, contains('"last_completed":"consent"'));
    expect(diag, contains('"error_type":"FormatException"'));
    expect(diag, isNot(contains('private-account-canary')));
  });

  test('a busy personal DB says so (not a server problem), logs who holds it, and one retry recovers', () async {
    final lines = <String>[];
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = null);
    var failing = true;
    final gate = CommunityGate(
      checkDataOwner: (_) async => 'ok',
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      // A DB step outside the owner check that used to escape refreshNow and leave the
      // initial state (generic "server" text, retry looked dead) on the 2026-11-08 fold.
      officialAccountId: () async {
        if (failing) {
          throw const DatabaseStorageBusy({
            'method': 'dbExchange',
            'range': 1,
            'connection_detached': 1,
            'connection_detached_max_age_s': 312,
            'path': '/data/user/0/secret/standalone_reports.db',
          });
        }
        return 'User@Example.com';
      },
    );
    addTearDown(gate.dispose);
    final blocked = await gate.refreshNow();
    expect(blocked.canEnter, isFalse);
    expect(blocked.state, 'verification_required');
    expect(blocked.reasons, ['local_db_unavailable']);
    expect(gate.isChecked, isTrue);
    final diag = lines.where((l) => l.contains('"event":"localDb"')).single;
    expect(diag, contains('"step":"gate_refresh"'));
    expect(diag, contains('"error":"busy"'));
    expect(diag, contains('"method":"dbExchange"'));
    expect(diag, contains('"range":1'));
    expect(diag, contains('"connection_detached":1'));
    expect(diag, contains('"connection_detached_max_age_s":312'));
    expect(diag, isNot(contains('secret')), reason: '경로 같은 값은 남기지 않는다');
    failing = false;
    expect((await gate.refreshNow()).canEnter, isTrue);
  });

  test('quarantined unowned data requires explicit adoption before writer connection', () async {
    final gate = ownerGate((_) async => 'quarantined');
    final blocked = await gate.refreshNow();
    expect(blocked.state, 'db_owner_mismatch');
    expect(blocked.reasons, contains('data_owner_quarantined'));
    expect(blocked.canEnter, isFalse);
    expect(registered(), isFalse);
  });

  test('client and demo modes do not check the owner (the server or the demo DB is not this account data)', () async {
    for (final mode in ['server', 'demo']) {
      var calls = 0;
      final gate = ownerGate((id) async {
        calls++;
        return 'mismatch';
      }, mode: mode);
      // 데모 UI는 게이트를 우회하지만 커뮤니티 작업 권한은 열지 않는다.
      expect((await gate.refreshNow()).canEnter, mode != 'demo', reason: mode);
      expect(calls, 0, reason: mode);
    }
  });

  // 2026-09-27: 로그인이 확정되면 곧바로 다시 확인한다(예전엔 60초 poll 까지 필수 설정 화면에 머물렀다).
  test('a confirmed Kakao login re-checks the gate right away; in-progress login steps do not', () async {
    auth.setPhase(CommunityAccountPhase.disconnected);
    final gate = makeGate();
    await gate.refreshNow();
    expect(gate.canEnter, isFalse);
    final before = server.statusCalls;
    auth.setPhase(CommunityAccountPhase.awaitingBrowser);
    await Future<void>.delayed(Duration.zero);
    expect(server.statusCalls, before, reason: '브라우저 로그인 중에는 건드리지 않는다');
    auth.setPhase(CommunityAccountPhase.connected);
    // The status call is counted when it is sent; wait for its answer to be applied too.
    for (var i = 0; i < 40 && (server.statusCalls < before + 1 || !gate.canEnter); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(server.statusCalls, before + 1);
    expect(gate.canEnter, isTrue, reason: '이미 동의한 계정은 바로 통과');
  });

  test('a status answer that arrives after logout never reopens the gate (Codex review P1)', () async {
    final gate = makeGate();
    final slow = Completer<void>();
    server.statusDelay = slow.future;
    final inFlight = gate.refreshNow();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    auth.setPhase(CommunityAccountPhase.disconnected); // 로그아웃: 이전 세션의 응답은 아직 오는 중
    slow.complete();
    server.statusDelay = null;
    await inFlight;
    expect(gate.canEnter, isFalse, reason: '늦게 온 이전 세션의 ok 로 열리지 않는다');
    // 로그아웃 리스너가 이어서 시작한 재검사·캐시 쓰기까지 끝낸 뒤 DB를 닫는다.
    await gate.refreshNow();
    await gate.persistForBackground();
    expect(gate.canEnter, isFalse);
    expect(gate.state.state, isNot('ok'));
  });

  test('invalidate forces verification_required; suspended deactivates', () async {
    final gate = makeGate();
    expect((await gate.refreshNow()).canEnter, isTrue);
    gate.invalidate('test');
    expect(gate.state.state, 'verification_required');
    expect(gate.canEnter, isFalse);

    final suspended = FakeAccountServer(
      status: () => statusJson(contributor: 'suspended'),
    );
    final gate2 = CommunityGate(
      checkDataOwner: ownerOk,
      serverGate: pcGateOk,
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: suspended.accountClient(),
      configStatus: () => 'ok',
      officialAccountId: () async => 'User@Example.com',
    );
    addTearDown(gate2.dispose);
    expect((await gate2.refreshNow()).state, 'suspended');
  });

  test('no session: no status call, kakao_required', () async {
    auth.setPhase(CommunityAccountPhase.disconnected);
    auth.tokenResult = null;
    final gate = makeGate();
    final state = await gate.refreshNow();
    expect(state.state, 'kakao_required');
    expect(server.statusCalls, 0);
  });

  test('writer_conflict surfaces takeover path; takeover clears it', () async {
    server = FakeAccountServer(
      registerThrows: {
        'code': 'writer_conflict',
        'message': 'taken',
        'active_writer': {'target_token': takeoverFixtureTarget},
      },
      status: () => statusJson()
        ..['official_account'] = {
          'dataset_key': datasetKeyForOfficialId('User@Example.com'),
        }
        ..['active_writer'] = server.registerTakeovers.contains(true)
            ? null
            : {'target_token': takeoverFixtureTarget}
        ..['connection'] = server.registerTakeovers.contains(true)
            ? {
                'connection_id': 'conn-1',
                'writer_epoch': 3,
                'status': 'active',
                'bound_to_current_session': true,
              }
            : null,
    );
    final gate = makeGate();
    expect((await gate.refreshNow()).canEnter, isTrue);
    expect(gate.writerConflict, isNotNull);
    expect(server.count('/connections'), 1);
    // takeover 재등록 성공 시 충돌 해소.
    server.registerThrows = null;
    final ok = await gate.requestTakeover();
    expect(ok, isTrue);
    expect(gate.writerConflict, isNull);
    expect(server.registerTakeovers, [false, true]);
    expect(await store.activeContext(), isNotNull);
  });

  test('declining a refused sharing start keeps the other writer', () async {
    server = FakeAccountServer()..conflictUnlessTakeover = true;
    final gate = makeGate();
    expect(await gate.refreshForSharingStart(), isTrue);
    expect(gate.writerConflict, isNotNull);
    await gate.declineWriterTransfer(gate.generation);
    await makeGate().refreshNow();
    expect(server.registerTakeovers, [false]);
    expect(server.conflictUnlessTakeover, isTrue);
    expect(await store.activeContext(), isNull);
    expect(
      await const FlutterSecureStorage().read(
        key: CommunityGate.connectionStorageKey,
      ),
      isNull,
    );
  });

  test('plain refresh does not take over another device', () async {
    server = FakeAccountServer()..conflictUnlessTakeover = true;
    final gate = makeGate();
    expect((await gate.refreshNow()).canEnter, isTrue);
    expect(gate.writerConflict, isNotNull);
    expect(server.registerTakeovers, [false]);
  });

  test(
    'one writer refusal survives headless and foreground restarts',
    () async {
      server = FakeAccountServer()..conflictUnlessTakeover = true;
      final gate = makeGate();
      await gate.refreshNow();
      expect(server.registerTakeovers, [false]);
      final client = server.accountClient();
      for (var i = 0; i < 3; i++) {
        final reads = server.statusCalls;
        final alreadyDenied = await store.meta('access_explicit_denial_v1') != null;
        expect(
          await refreshGateHeadless(
            store,
            config: testAuthConfig(),
            client: client,
            tokens: _BackgroundToken(),
            sharing: AllowedSharing(),
          ),
          HeadlessGate.needsForeground,
        );
        expect(server.statusCalls, alreadyDenied ? reads : reads + 1);
        expect((await gate.requireFresh()).canEnter, isTrue);
      }
      expect(server.registerTakeovers, [false]);
      final restored = makeGate();
      expect((await restored.refreshNow()).canEnter, isTrue);
      expect(restored.writerConflict, isNotNull);
      expect(await store.activeContext(), isNull);
      await restored.refreshNow();
      expect(server.registerTakeovers, [false]);

      final sharing = assembleSharingStatus(
        requireFreshSharing: restored.requireFreshSharing,
      );
      await sharing.markSharingSelected();
      final reads = server.statusCalls;
      expect(await sharing.isSharingActive(), isFalse);
      expect(await LiveGateCheck(restored).requireFresh(), isFalse);
      expect(server.statusCalls, reads);
      expect(server.registerTakeovers, [false]);

      // An explicit normal retry makes one attempt and never takes over.
      await restored.retryWriterRegistration();
      await restored.refreshNow();
      expect(server.registerTakeovers, [false, false]);
      server.conflictUnlessTakeover = false;
      await restored.retryWriterRegistration();
      expect(server.registerTakeovers, [false, false, false]);
      expect(restored.writerConflict, isNull);
      expect(await LiveGateCheck(restored).requireFresh(), isTrue);
    },
  );

  test('a new account or dataset has its own registration decision', () async {
    var fingerprint = 'first-fixture-account';
    var official = 'first-fixture-dataset';
    server = FakeAccountServer(
      status: () => statusJson(fingerprint: fingerprint),
    )..conflictUnlessTakeover = true;
    final gate = makeGate(officialAccountId: () async => official);
    await gate.refreshNow();
    await gate.refreshNow();
    expect(server.registerTakeovers, [false]);
    fingerprint = 'second-fixture-account';
    await gate.refreshNow();
    await gate.refreshNow();
    expect(server.registerTakeovers, [false, false]);
    official = 'second-fixture-dataset';
    await gate.refreshNow();
    expect(server.registerTakeovers, [false, false, false]);
  });

  test(
    'a replacement grant gets its first registration without seeing withdrawal',
    () async {
      var grantId = 'grant-1';
      server = FakeAccountServer(status: () => statusJson(grantId: grantId))
        ..conflictUnlessTakeover = true;
      final gate = makeGate();
      await gate.refreshNow();
      expect(gate.writerConflict, isNotNull);
      await gate.declineWriterTransfer(gate.generation);
      expect(server.registerTakeovers, [false]);

      // This phone did not check status while the first grant was revoked.
      grantId = 'grant-2';
      server.conflictUnlessTakeover = false;
      await gate.refreshNow();
      expect(server.registerTakeovers, [false, false]);
      expect(gate.writerConflict, isNull);
      expect(await store.activeContext(), isNotNull);
    },
  );

  test(
    'withdrawal and renewed consent send a fresh normal registration',
    () async {
      var consentState = 'active';
      var grantId = 'grant-1';
      server = FakeAccountServer(
        status: () => statusJson(consentState: consentState, grantId: grantId),
        consentResponse: {
          'grant_id': 'grant-2',
          'policy_version': '2026-09-28.1',
        },
      )..conflictUnlessTakeover = true;
      final gate = makeGate();
      final client = gate.accountClient;
      const storage = FlutterSecureStorage();
      const blockKey = CommunityReset.writerRegistrationBlockKey;

      await gate.refreshNow();
      await gate.declineWriterTransfer(gate.generation);
      expect(server.registerTakeovers, [false]);
      expect(await storage.read(key: blockKey), isNotNull);

      await gate.recordLocalRevocation();
      expect(gate.state.state, 'revoke_pending');
      expect(await storage.read(key: blockKey), isNull);
      auth.connectedAt = DateTime.now().toUtc().toIso8601String();
      consentState = 'revoked';
      server.conflictUnlessTakeover = false;
      await gate.retryRevocation();
      expect(server.count('/consent-revoke'), 1);
      expect(gate.state.state, 'consent_required');

      server.onConsent = () {
        grantId = 'grant-2';
        consentState = 'active';
      };
      await client.consent(
        accessToken: auth.tokenResult!,
        proofId: 'fixture-proof',
        policyVersion: '2026-09-28.1',
        consentTextSha256: fakePolicyHash,
        via: 'mobile_standalone',
      );
      await gate.recordConsentAccepted();
      await gate.refreshAfterChange();
      expect(server.count('/consent'), 1);
      expect(server.registerTakeovers, [false, false]);
      expect(gate.writerConflict, isNull);
      expect(await store.activeContext(), isNotNull);
    },
  );

  for (final reset in [false, true]) {
    test(
      reset
          ? 'soft reset clears the persisted and in-memory writer refusal'
          : 'a consent required result clears the persisted and in-memory writer refusal',
      () async {
        var consentState = 'active';
        auth.connectedAt = DateTime.now().toUtc().toIso8601String();
        server = FakeAccountServer(
          status: () => statusJson(consentState: consentState),
        )..conflictUnlessTakeover = true;
        final gate = makeGate();
        const storage = FlutterSecureStorage();
        const blockKey = CommunityReset.writerRegistrationBlockKey;
        await gate.refreshNow();
        expect(await storage.read(key: blockKey), isNotNull);

        if (reset) {
          await gate.softReset('test', keepSession: true);
        } else {
          // An outdated consent needs a new confirmation without a soft reset.
          consentState = 'outdated';
          await gate.refreshNow();
        }
        expect(gate.state.state, 'consent_required');
        expect(await storage.read(key: blockKey), isNull);
        expect(gate.writerConflict, isNull);

        // Keep the fixture grant ID to make a stale memory block observable
        // independently from the replacement-grant protection.
        await gate.recordConsentAccepted();
        consentState = 'active';
        server.conflictUnlessTakeover = false;
        await gate.refreshAfterChange();
        expect(server.registerTakeovers, [false, false]);
      },
    );
  }

  test(
    'a mode change during transfer decline discards the interrupted write',
    () async {
      var mode = 'standalone';
      server = FakeAccountServer(
        status: () => statusJson()..['connection'] = {'status': 'superseded'},
      );
      final gate = makeGate(appMode: () => mode);
      const storage = FlutterSecureStorage();
      const blockKey = CommunityReset.writerRegistrationBlockKey;
      await storage.write(
        key: CommunityGate.connectionStorageKey,
        value: jsonEncode({
          'connection_id': 'old-connection',
          'dataset_key': datasetKeyForOfficialId('User@Example.com'),
        }),
      );
      await gate.refreshNow();
      expect(gate.writerConnectionBlockCode, 'connection_superseded');

      void changeMode(String? block) {
        if (block != null) mode = 'demo';
      }

      storage.registerListener(key: blockKey, listener: changeMode);
      addTearDown(
        () => storage.unregisterListener(key: blockKey, listener: changeMode),
      );
      await expectLater(gate.declineWriterTransfer(gate.generation), completes);
      expect(
        mode,
        'demo',
        reason: 'the scope changed as the storage write finished',
      );
      expect(await storage.read(key: blockKey), isNull);
      expect((await gate.refreshNow()).state, 'demo_mode');

      mode = 'standalone';
      server.statusFn = statusJson;
      await gate.refreshNow();
      expect(server.registerTakeovers, [false]);
      expect(gate.writerConflict, isNull);
    },
  );

  test(
    'connection format shared by 2.2.0, 2.7.5 and 2.7.6 is reused and rebinds',
    () async {
      const storage = FlutterSecureStorage();
      final legacyConnection = jsonEncode({
        'v': 1,
        'connection_id': 'conn-1',
        'connection_secret': 'fixture-secret',
        'dataset_key': datasetKeyForOfficialId(' User@Example.com '),
        'project_namespace': 'fixture-namespace',
        'writer_epoch': 3,
      });
      await storage.write(
        key: CommunityGate.connectionStorageKey,
        value: legacyConnection,
      );
      var connectionState = 'active';
      var bound = true;
      server = FakeAccountServer(
        status: () => statusJson()
          ..['connection'] = {
            'connection_id': 'conn-1',
            'status': connectionState,
            'bound_to_current_session': bound,
            'writer_epoch': 3,
          },
      )..conflictUnlessTakeover = true;
      final gate = makeGate();
      await gate.refreshNow();
      expect(server.count('/connections-rebind'), 0);
      expect(await store.activeContext(), isNotNull);
      bound = false;
      await gate.refreshNow();
      expect(server.count('/connections-rebind'), 1);
      expect(await store.activeContext(), isNotNull);

      connectionState = 'superseded';
      await gate.refreshNow();
      expect(gate.writerConnectionBlockCode, 'connection_superseded');
      expect(await store.activeContext(), isNull);
      await gate.declineWriterTransfer(gate.generation);
      await storage.delete(key: CommunityGate.connectionStorageKey);
      server.statusFn = statusJson;
      final restored = makeGate();
      await restored.refreshNow();
      expect(restored.writerConnectionBlockCode, 'writer_conflict');
      expect(server.registerTakeovers, isEmpty);

      // The same phone can use a recovered connection once the server has
      // confirmed it is active and bound to the current session.
      await storage.write(
        key: CommunityGate.connectionStorageKey,
        value: legacyConnection,
      );
      server.statusFn = () => statusJson()
        ..['connection'] = {
          'connection_id': 'conn-1',
          'status': 'active',
          'bound_to_current_session': true,
        };
      await restored.refreshNow();
      expect(restored.writerConflict, isNull);
      expect(await store.activeContext(), isNotNull);
      expect(server.registerTakeovers, isEmpty);
    },
  );

  test('interactive Kakao login requires confirmation to take over', () async {
    server = FakeAccountServer()..conflictUnlessTakeover = true;
    auth.setPhase(CommunityAccountPhase.confirmRequired);
    final gate = makeGate();
    auth.setPhase(CommunityAccountPhase.connected);
    await gate.refreshNow();
    expect(server.registerTakeovers, [false]);
    expect(gate.writerConflict, isNotNull);
    expect(await store.activeContext(), isNull);
  });

  for (final outcome in ['created', 'unconfirmed', 'withdrawn', 'new writer']) {
    test('first full check after automatic registration: $outcome', () async {
      const official = 'User@Example.com';
      auth = _FirstShareAuth()..setPhase(CommunityAccountPhase.connected);
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: 'standalone',
        AppPrefsKeys.standaloneUsername: official,
        AppPrefsKeys.sharingSelected: true,
      });
      final dataset = datasetKeyForOfficialId(official);
      final scope = ShareUploadScope(
        projectNamespace: projectNamespace(testAuthConfig().supabaseUrl),
        ownerId: _FirstShareAuth.owner,
        datasetKey: dataset,
        localDatasetId: await store.localDatasetId(),
        consentGrantId: 'grant-1',
      );
      var connection = 'conn-1';
      var epoch = 3;
      var consent = 'active';
      server.statusFn = () => statusJson(
        fingerprint: normalContributor(scope.ownerId),
        consentState: consent,
      )
        ..['official_account'] = {'dataset_key': dataset}
        ..['connection'] = server.registerTakeovers.isEmpty ? null : {
        'status': 'active',
        'bound_to_current_session': true,
        'writer_epoch': epoch,
      };
      final first = makeGate();
      if (outcome != 'unconfirmed') {
        await FirstShareConfirmation.remember(
          store,
          scope,
          login: _FirstShareAuth.login,
          current: () => true,
        );
      }

      await first.refreshNow();
      expect(server.registerTakeovers, [false]);
      final jobs = ShareFullSyncJobs(
        db: store.db,
        write: store.transaction,
        verifyRecoveredStart: (scope, tx) =>
            FirstShareConfirmation.mayCreateJob(store, tx, scope),
      );
      expect(await jobs.read(scope), isNull);
      if (outcome == 'new writer') {
        final pending = (await FirstShareConfirmation.read(store))!;
        expect(await first.recoverFirstShare(store, pending), scope);
        connection = 'different-connection';
        epoch++;
        await const FlutterSecureStorage().write(
          key: CommunityGate.connectionStorageKey,
          value: jsonEncode({
            'connection_id': connection,
            'connection_secret': 'fixture-secret',
            'dataset_key': dataset,
            'writer_epoch': epoch,
          }),
        );
      }
      if (outcome == 'withdrawn') consent = 'revoked';

      final relaunched = makeGate();
      final sharing = assembleSharingStatus(
        store: store,
        requireFreshSharing: relaunched.requireFreshSharing,
      );
      final uploads = PersistentShareUploadService(
        jobs: jobs,
        sharing: sharing,
        currentScope: () async => scope,
        collect: (_, _) async => const ShareCollectionOutcome(complete: true),
        progress: (scope, job) => readShareJobProgress(
          db: store.db, scope: scope, job: job,
        ),
        scheduleExistingWake: (_, _) async {},
        reportFailure: (e, s) => Error.throwWithStackTrace(e, s),
      );
      Future<void> recover() => SharingRecovery.recoverFirstJob(
        gate: relaunched,
        store: store,
        uploads: uploads,
        current: () => true,
      );
      await Future.wait([recover(), recover()]);
      await uploads.idle();
      await recover();

      final job = await jobs.read(scope);
      if (outcome == 'created') {
        expect(job?['created_reason'], 'recoverConfirmedStart');
        expect(job?['generation'], 1);
        expect(job?['collection_complete'], isTrue);
        expect(await FirstShareConfirmation.read(store), isNull);
      } else {
        expect(job, isNull);
      }
      expect(server.registerTakeovers, [false]);
    });
  }

  test('F16/F17 client: no writer registration, upload context stays off', () async {
    final gate = makeGate(
      appMode: () => 'server',
      officialAccountId: () async => 'User@Example.com',
    );
    expect((await gate.refreshNow()).canEnter, isTrue);
    expect(server.count('/connections'), 0);
    expect(server.count('/connections-rebind'), 0);
    // 통합 검수(2026-09-26): Client 폰은 writer 가 아니므로 업로드 context 를 켜지 않는다(서버가 올린다).
    final ctx = await store.context();
    expect(ctx?['state'], 'inactive');
    expect(ctx?['inactive_reason'], 'client_mode');
  });

  test(
    'a pass in client or demo mode does not let the real standalone DB in until its owner is checked',
    () async {
      var mode = 'server';
      var owner = 'mismatch';
      final gate = CommunityGate(
        checkDataOwner: (_) async => owner,
        config: testAuthConfig(),
        auth: auth,
        store: store,
        accountClient: server.accountClient(),
        configStatus: () => 'ok',
        appMode: () => mode,
        officialAccountId: () async => 'User@Example.com',
      );
      addTearDown(gate.dispose);
      expect(
        (await gate.refreshNow()).canEnter,
        isTrue,
        reason: 'Client 는 기기 DB 주인을 보지 않는다',
      );
      expect(gate.canEnter, isTrue);
      mode = 'standalone';
      expect(
        gate.canEnter,
        isFalse,
        reason: '다른 모드에서 받은 통과로 들어가지 않는다(Codex 검수 P1)',
      );
      expect(
        (await gate.requireFresh()).state,
        'db_owner_mismatch',
        reason: '새 작업 전 확인도 다시 한다',
      );
      mode = 'demo';
      // 데모는 메인 UI에서 직접 허용하며 업로드용 freshness를 얻지 않는다.
      expect((await gate.requireFresh()).state, 'demo_mode');
      mode = 'standalone';
      owner = 'ok';
      gate.onAppModeChanged();
      expect(
        gate.isChecked,
        isFalse,
        reason: '다시 확인하는 동안 신고 화면을 보이지 않는다',
      );
      await gate.refreshNow();
      expect(gate.canEnter, isTrue);
    },
  );

  test(
    'F07: OAuth callback drain works with no native handler (gate irrelevant)',
    () async {
      var links = 0;
      CommunityAuthLinkChannel.start((_) async {
        links++;
      });
      await CommunityAuthLinkChannel.drain();
      await CommunityAuthLinkChannel.drainInitial();
      expect(links, 0);
    },
  );
}
