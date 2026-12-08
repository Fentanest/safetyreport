import 'sharing_fixture.dart';
// 백그라운드·앱 업로드 제어 (요청서 §12-B): 헤드리스 게이트 재확인, 캐시 무효화 공유, WorkManager 결과, 데모·Client 가드,
// 앱 제어기의 깨우기(실행 중 알림 보존)·재시도 타이머.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'fake_account.dart' show BoundWriterAuthFixture, pcGateOk;
import 'package:safetyreport/services/sync_operation_admission.dart';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/backfill_progress.dart';
import 'package:safetyreport/community/backfill_store.dart';
import 'package:safetyreport/community/capture/community_capture.dart' show mobileParserVersion;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_history.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/notify/user_action_notifier.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/gate/gate_state.dart'
    show datasetKeyForOfficialId;
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/lease_liveness.dart';
import 'package:safetyreport/community/raw_backfill_unstick.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/community/upload/upload_controller.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/db_optimize.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';

final _dataset = 'd' * 64;
const connectionId = '11111111-2222-4333-8444-555555555555';

Map<String, Object?> status({
  String consent = 'active',
  Map<String, Object?>? connection,
  bool bound = true,
}) => {
  'protocol': 1,
  'gate': {'kakao': true},
  'policy': {'required_version': '2026-09-28.1', 'consent_text_sha256': 'abc'},
  'consent': {
    'state': consent,
    'grant_id': 'grant-1',
    'policy_version': '2026-09-28.1',
    'consent_text_sha256': 'abc',
  },
  'contributor': {'status': 'active'},
  'official_account': {'dataset_key': _dataset},
  'connection':
      connection ??
      {
        'writer_epoch': 1,
        'status': 'active',
        'bound_to_current_session': bound,
      },
  'account': {'fingerprint': 'fp1', 'display_name': '테스터'},
};

class Tokens implements CommunityTokenSource {
  Tokens(this.result);
  CommunityTokenResult result;
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      result;
}

class _ChangingWriterAuth extends BoundWriterAuthFixture {
  _ChangingWriterAuth() : super(fingerprint: 'fp1');

  int revision = 0;
  @override
  int get accountIdentityRevision => revision;

  @override
  Future<ExternalAuthSession?> externalAuthSession() async =>
      ExternalAuthSession(
        ownerId: 'fixture-owner',
        loginInstance: revision == 0 ? 'fixture-login' : 'new-fixture-login',
        usable: true,
      );

  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic');
}

class _SessionArrivalAuth extends CommunityAuthService {
  _SessionArrivalAuth({
    required super.config,
    required super.storage,
    required this.afterAbsence,
  });

  final Future<void> Function() afterAbsence;

  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async {
    final result = await super.getAccessTokenResult(rejected: rejected);
    expect(result.status, CommunityTokenStatus.notConnected);
    await afterAbsence();
    return result;
  }
}

class CountingUploader extends CommunityUploader {
  CountingUploader(this.onRun)
    : super(sharing: AllowedSharing(),
        gate: CacheGateCheck(),
        tokens: Tokens(
          const CommunityTokenResult(CommunityTokenStatus.ok, 't'),
        ),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'k',
        clientVersion: '1',
      );
  final Future<UploadRunResult> Function(String trigger) onRun;
  DateTime? due;
  @override
  Future<UploadRunResult> requestCommunityUpload(String trigger) =>
      onRun(trigger);
  @override
  Future<DateTime?> nextDueAt() async => due;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  final config = CommunityAuthConfig.validate(
    url: 'https://proj.supabase.test',
    key: 'sb_publishable_test',
  );
  late CommunityStore store;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.baseUrl: 'https://pc.invalid',
      AppPrefsKeys.apiKey: 'synthetic',
    });
    FlutterSecureStorage.setMockInitialValues({
      'community_connection_v1': jsonEncode({
        'connection_id': connectionId,
        'dataset_key': _dataset,
        'writer_epoch': 1,
      }),
    });
    dir = await Directory.systemTemp.createTemp('sr_bg_');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': connectionId,
      'writer_epoch': 1,
      'dataset_key': _dataset,
      'consent_grant_id': 'grant-1',
      'policy_version': '2026-09-28.1',
      'consent_text_sha256': 'abc',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  CommunityAccountClient client(Object Function() reply) =>
      CommunityAccountClient(
        supabaseUrl: config.supabaseUrl,
        publishableKey: config.publishableKey,
        client: MockClient((req) async {
          final r = reply();
          if (r is Exception) throw r;
          final (code, body) = r as (int, Map<String, Object?>);
          return http.Response.bytes(utf8.encode(jsonEncode(body)), code);
        }),
      );

  Future<Map<String, Object?>?> cache() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('community_gate_cache_v1');
    return raw == null ? null : jsonDecode(raw) as Map<String, Object?>;
  }

  Future<AccessBinding> bindingForCurrentWriter() async => AccessBinding(
    namespace: projectNamespace(config.supabaseUrl),
    owner: 'fp1',
    memberKey: 'synthetic-member',
    dataset: _dataset,
    local: await store.localDatasetId(),
    database: (await store.meta('db_incarnation'))!,
    login: 'synthetic-login',
    configuration: 0,
    context: (await store.context())!,
  );

  group('headless gate refresh (stale cache in the background)', () {
    for (final state in ['strict session arrived', 'authority transitioning', 'confirmed absence']) {
      test('notConnected is checked against $state before writing a denial', () async {
        const secure = FlutterSecureStorage();
        final previous = CommunityAuthService.instance;
        final oldAvailability = CloudAvailability.shared;
        addTearDown(() {
          CommunityAuthService.instance = previous;
          final activeAvailability = CloudAvailability.shared;
          if (!identical(activeAvailability, oldAvailability)) activeAvailability?.dispose();
          CloudAvailability.shared = oldAvailability;
        });
        await seedBoundWriterAuthority(store);
        await store.setMeta('access_denial_revision_v1', '7');
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(accessRevisionKey, '7');
        final before = await store.context();
        final auth = _SessionArrivalAuth(
          config: config,
          storage: secure,
          afterAbsence: () async {
            if (state == 'strict session arrived') {
              await secure.write(
                key: CommunityAuthService.sessionKey,
                value: jsonEncode({
                  'user_id': 'fixture-owner',
                  'login_instance': 'fixture-login',
                  'access_token': 'synthetic-access',
                  'refresh_token': 'synthetic-refresh',
                  'expires_at': 4102444800,
                  'state': 'active',
                }),
              );
            }
            if (state == 'authority transitioning') {
              final logout = AuthTransitionTarget.logout();
              await store.db.update('auth_authority', {
                'phase': 'transitioning',
                'pending_op_id': 'fixture-logout',
                'transition_kind': logout.kind.name,
                'target_descriptor': logout.descriptor,
              });
              final fence = AuthCommitFence(
                store: store, dbUuid: (await store.meta('db_incarnation'))!,
              );
              expect((await fence.readAuthority())?.phase, AuthPhase.transitioning);
            }
          },
        );
        CommunityAuthService.instance = auth;
        final observations = <HeadlessObservation>[];
        final confirmed = state == 'confirmed absence';
        expect(
          await refreshGateHeadless(
            store,
            sharing: AllowedSharing(),
            config: config,
            client: client(() => fail('Kakao absence must be decided without HTTP')),
            observe: observations.add,
          ),
          confirmed ? HeadlessGate.blocked : HeadlessGate.transient,
        );
        expect(observations.single.actualHttp, isFalse);
        expect(await store.meta('access_explicit_denial_v1'), confirmed ? 'kakao_required' : isNull);
        expect(await store.meta('access_denial_revision_v1'), confirmed ? '8' : '7');
        expect(prefs.getString(accessRevisionKey), confirmed ? '8' : '7');
        expect(await store.context(), confirmed
            ? {...before!, 'state': 'inactive', 'inactive_reason': 'gate:kakao_required'}
            : before);
      });
    }

    test(
      'headless superseded publishes the durable denial and writer preference',
      () async {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setBool(UserActionNotifier.prefsWriterSuperseded, false);
        await store.setMeta('access_denial_revision_v1', '4');
        await prefs.setString(accessRevisionKey, '4');
        final observations = <HeadlessObservation>[];
        expect(
          await refreshGateHeadless(
            store,
            sharing: AllowedSharing(),
            config: config,
            prefs: prefs,
            tokens: Tokens(
              const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic'),
            ),
            client: client(
              () => (
                200,
                status(
                  connection: {
                    'writer_epoch': 1,
                    'status': 'superseded',
                    'bound_to_current_session': true,
                  },
                ),
              ),
            ),
            observe: observations.add,
          ),
          HeadlessGate.blocked,
        );
        expect(observations.single.actualHttp, isTrue);
        expect(
          await store.meta('access_explicit_denial_v1'),
          'writer_superseded',
        );
        expect(await store.meta('access_denial_revision_v1'), '5');
        expect(prefs.getString(accessRevisionKey), '5');
        expect(
          (await store.context())?['inactive_reason'],
          'gate:writer_superseded',
        );
        expect(prefs.getBool(UserActionNotifier.prefsWriterSuperseded), isTrue);
      },
    );

    test('headless current server consent for a different grant or policy awaits the foreground', () async {
      for (final key in ['grant_id', 'policy_version', 'consent_text_sha256']) {
        final prior = (await store.context())!;
        final differing = status();
        final grant = differing['consent'] as Map;
        grant[key] = 'different-current';
        final policy = differing['policy'] as Map;
        if (key == 'policy_version') policy['required_version'] = grant[key];
        if (key == 'consent_text_sha256') policy[key] = grant[key];
        final result = await refreshGateHeadless(
          store, sharing: AllowedSharing(), config: config,
          tokens: Tokens(const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic')),
          client: client(() => (200, differing)),
        );
        expect(result, HeadlessGate.needsForeground, reason: key);
        final after = (await store.context())!;
        expect({for (final key in contextFields) key: after[key]},
          {for (final key in contextFields) key: prior[key]});
        expect(after['state'], 'inactive');
        expect(after['inactive_reason'], 'gate:needs_foreground');
        expect(await store.meta('access_explicit_denial_v1'), 'needs_foreground');
        await store.db.delete('meta', where: 'key=?', whereArgs: ['access_explicit_denial_v1']);
      }
    });

    test('durable denial stops status, upload and raw maintenance before sharing work', () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.secureStorageV10Migrated: true,
        AppPrefsKeys.sharingSelected: true,
      });
      await store.setMeta('access_explicit_denial_v1', 'official_account_change_required');
      await store.deactivateContext('official_account_change');
      await store.setMeta('offline_capture', 'retained');
      var checks = 0;
      Future<HeadlessGate> verify(CommunityStore _, SharedPreferences p) async {
        checks++;
        return HeadlessGate.ok;
      }
      expect(await runCommunityStatusTask(openStore: () async => store, verifyGate: verify), 'deferred');
      expect(
        await runCommunityUploadTask(
          communityPeriodicTaskName,
          openStore: () async => store,
          verifyGate: verify,
          upload: (_) async => throw StateError('unexpected upload'),
          recoveryCheck: (_, {now}) async =>
              throw StateError('unexpected upload recovery'),
        ),
        isTrue,
      );
      expect(await refreshGateHeadless(store, sharing: AllowedSharing(), config: config,
          tokens: Tokens(const CommunityTokenResult(CommunityTokenStatus.ok, 'acc')),
          client: client(() { checks++; return (200, status()); })), HeadlessGate.blocked);
      expect(checks, 0);
      expect(await store.activeContext(), isNull);
      expect(await store.meta('offline_capture'), 'retained');
      expect(await store.meta('raw_backfill_unstick'), isNull);
      expect(await cache(), isNull);
    });
    test('late status after reset cannot restore writer or ok cache', () async {
      final reply = Completer<http.Response>();
      final called = Completer<void>();
      final accountClient = CommunityAccountClient(
        supabaseUrl: config.supabaseUrl,
        publishableKey: config.publishableKey,
        client: MockClient((_) {
          called.complete();
          return reply.future;
        }),
      );
      final result = refreshGateHeadless(store, sharing: AllowedSharing(),
        config: config,
        tokens: Tokens(
          const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic'),
        ),
        client: accountClient,
      );
      await called.future;
      await SyncOperationAdmission.cancelAll(store);
      await store.deactivateContext('reset');
      reply.complete(
        http.Response.bytes(utf8.encode(jsonEncode(status())), 200),
      );
      await expectLater(result, throwsStateError);
      expect(await store.activeContext(), isNull);
      expect(await cache(), isNull);
    });
    test('fence installed during a status request wins even without a revision change', () async {
      final reply = Completer<http.Response>();
      final called = Completer<void>();
      final request = refreshGateHeadless(store, config: config, sharing: AllowedSharing(),
        tokens: Tokens(const CommunityTokenResult(CommunityTokenStatus.ok, 'acc')),
        client: CommunityAccountClient(supabaseUrl: config.supabaseUrl, publishableKey: config.publishableKey,
          client: MockClient((_) {called.complete(); return reply.future;})));
      await called.future;
      await store.setMeta('official_account_change_shared_scope_v1', 'pending');
      await store.deactivateContext('official_account_change');
      reply.complete(http.Response.bytes(utf8.encode(jsonEncode(status())), 200));
      expect(await request, HeadlessGate.blocked);
      expect(await store.activeContext(), isNull);
      expect(await store.meta('ingest_status'), isNull);
      expect(await cache(), isNull);
    });
    test('Client refreshes stale gate without a Standalone writer', () async {
      await store.deactivateContext('client_mode');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'community_gate_cache_v1',
        jsonEncode({'state': 'ok', 'owner': 'fp1', 'verified_at': 1}),
      );
      final result = await refreshGateHeadless(store, sharing: AllowedSharing(),
        config: config,
        tokens: Tokens(
          const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
        ),
        client: client(() => (200, status(bound: false))),
        clientMode: true,
        serverGate: pcGateOk,
        expectedOwner: 'fp1',
      );
      expect(result, HeadlessGate.ok);
      expect(await store.activeContext(), isNull);
      expect((await cache())!['verified_at'], greaterThan(1));
    });

    test(
      'Client refuses a different owner and scope changes during refresh',
      () async {
        final tokens = Tokens(
          const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
        );
        expect(
          await refreshGateHeadless(store, sharing: AllowedSharing(),
            config: config,
            tokens: tokens,
            client: client(() => (200, status())),
            clientMode: true,
            serverGate: pcGateOk,
            expectedOwner: 'another-owner',
          ),
          HeadlessGate.blocked,
        );
        expect((await cache())!['state'], 'db_owner_mismatch');
        await store.db.delete('meta', where: 'key=?', whereArgs: ['access_explicit_denial_v1']);
        await expectLater(
          refreshGateHeadless(store, sharing: AllowedSharing(),
            config: config,
            tokens: tokens,
            client: client(() => (200, status())),
            clientMode: true,
            serverGate: pcGateOk,
            validateScope: () async => throw StateError('scope changed'),
          ),
          throwsStateError,
        );
        expect((await cache())!['state'], 'db_owner_mismatch');
      },
    );

    test('Client consent refusal stays blocked', () async {
      expect(
        await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, status(consent: 'revoked'))),
          clientMode: true,
          serverGate: pcGateOk,
          expectedOwner: 'fp1',
        ),
        HeadlessGate.blocked,
      );
      expect((await cache())!['state'], isNot('ok'));
    });

    test(
      'markG1 stores the dataset of the LOCAL official id and a missing id never erases it',
      () async {
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.baseUrl: 'https://pc.invalid',
          AppPrefsKeys.apiKey: 'synthetic',
          AppPrefsKeys.standaloneUsername: 'User@Example.com',
        });
        Future<HeadlessGate> run() => refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, status())),
          sessionMember: () async => '910001',
        );
        expect(await run(), HeadlessGate.ok);
        final expected = datasetKeyForOfficialId('User@Example.com');
        var history = await ConsentHistory(store).latest('fp1');
        expect(await store.db.rawQuery("SELECT key FROM meta WHERE key GLOB 'consent_catchup:*' OR key GLOB 'share_full_sync:v1:*'"),isEmpty,reason:'a sharing check must not create a second consent collector or recurse into its service');
        expect((history!['last_g1'] as Map)['dataset'], expected);
        expect((history['last_g1'] as Map)['member'], '910001');
        // The id is gone (e.g. prefs cleared): the known dataset is kept, never overwritten with null.
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.baseUrl: 'https://pc.invalid',
          AppPrefsKeys.apiKey: 'synthetic',
        });
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        expect(await run(), HeadlessGate.ok);
        history = await ConsentHistory(store).latest('fp1');
        expect((history!['last_g1'] as Map)['dataset'], isNotNull);
      },
    );

    test(
      'suspension is judged before a reset, and a reset needs prior G1 evidence',
      () async {
        Map<String, Object?> revokedAndSuspended() => {
          ...status(consent: 'revoked'),
          'contributor': {'status': 'suspended'},
        };
        // No G1 evidence on this device: revoked is the consent screen (G4), never a reset.
        final first = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, status(consent: 'revoked'))),
          sessionMember: () async => '910001',
        );
        expect(first, HeadlessGate.blocked);
        expect((await cache())!['state'], 'consent_required');
        await store.db.delete('meta', where: 'key=?', whereArgs: ['access_explicit_denial_v1']);
        // With evidence and suspension together, suspension wins (no reset: the context stays recorded).
        await ConsentHistory(store).event(
          'fp1',
          'ok',
          'server-status',
          status: status(),
          grant: 'grant-1',
        );
        await ConsentHistory(store).markG1('fp1', '910001', 'ds1');
        final second = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, revokedAndSuspended())),
          sessionMember: () async => '910001',
        );
        expect(second, HeadlessGate.blocked);
        expect((await cache())!['state'], 'suspended');
        expect(
          (await ConsentHistory(store).latest('fp1'))!['last_g1'],
          isNotNull,
        );
      },
    );

    test(
      'ok: same judgement as the app gate + bound active connection matching the context → cache refreshed',
      () async {
        final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, status())),
        );
        expect(r, HeadlessGate.ok);
        expect((await cache())!['state'], 'ok');
        final prefs = await SharedPreferences.getInstance();
        expect(await isGateCacheFresh(prefs, DateTime.now()), isTrue);
      },
    );

    test(
      'inactive context waits through shared cooldown then restores after fresh status',
      () async {
        var time = DateTime.utc(2026, 10, 7);
        var calls = 0;
        const username = 'cooldown-fixture';
        final dataset = datasetKeyForOfficialId(username);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(AppPrefsKeys.appMode, AppMode.standalone.name);
        await prefs.setString(AppPrefsKeys.standaloneUsername, username);
        await store.setMeta('local_dataset_id', 'synthetic-local');
        await seedBoundWriterAuthority(store);
        await store.db.update('context', {'dataset_key': dataset});
        FlutterSecureStorage.setMockInitialValues({
          'community_connection_v1': jsonEncode({
            'connection_id': connectionId,
            'dataset_key': dataset,
            'writer_epoch': 1,
          }),
        });
        final auth = BoundWriterAuthFixture(fingerprint: 'fp1');
        Future<AccessBinding?> readBinding() => AccessBinding.current(
          store,
          prefs,
          auth: auth,
          dbOwner: () async => auth.kakaoId,
          namespace: projectNamespace(config.supabaseUrl),
        );
        await ConsentHistory(store).pauseCapture('fp1', dataset);
        await store.deactivateContext('cloud_unavailable');
        CloudAvailability.shared = CloudAvailability(
          store,
          config.supabaseUrl,
          now: () => time,
        );
        addTearDown(() => CloudAvailability.shared = null);
        await CloudAvailability.shared!.failed(
          statusCode: 503,
          retryAfterSeconds: 900,
        );
        final mock = client(() {
          calls++;
          return (200, {
            ...status(),
            'official_account': {'dataset_key': dataset},
          });
        });
        final observations = <HeadlessObservation>[];
        final tokens = Tokens(
          const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
        );
        expect(
          await refreshGateHeadless(store, sharing: AllowedSharing(),
            config: config,
            tokens: tokens,
            client: mock,
            readBinding: readBinding,
            observe: observations.add,
          ),
          HeadlessGate.transient,
        );
        expect(calls, 0);
        expect(observations.single.actualHttp, false);
        time = time.add(const Duration(seconds: 901));
        expect(
          await refreshGateHeadless(store, sharing: AllowedSharing(),
            config: config,
            tokens: tokens,
            client: mock,
            readBinding: readBinding,
            observe: observations.add,
          ),
          HeadlessGate.ok,
        );
        expect(calls, 1);
        expect(observations.last.actualHttp, true);
        expect(await store.activeContext(), isNotNull);
        expect(await store.meta('offline_capture'), isNull);
        expect(await hasPendingStatusVerification(store.db), isFalse);
        final evidence = AccessEvidence(store, await SharedPreferences.getInstance());
        expect(await evidence.valid(
          (await readBinding())!, DateTime.now(), upload: true,
        ), isNotNull);
      },
    );

    test('headless account status cannot confirm pending without local binding', () async {
      const pending = 'pending:11111111-1111-4111-8111-111111111111';
      await store.setMeta(statusVerificationKey, pending);
      var requests = 0;
      expect(
        await refreshGateHeadless(
          store,
          sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(const CommunityTokenResult(CommunityTokenStatus.ok, 'acc')),
          client: client(() {
            requests++;
            return (200, status());
          }),
          readBinding: () async => null,
        ),
        HeadlessGate.needsForeground,
      );
      expect(requests, 1);
      expect(await store.meta(statusVerificationKey), pending);
      expect(await cache(), isNull);
    });

    for (final failPublishing in [false, true]) {
      test(
        'fresh status keeps a cloud-paused writer inactive when '
        '${failPublishing ? "proof publication fails" : "local binding is missing"}',
        () async {
          await store.setMeta('local_dataset_id', 'synthetic-local');
          await seedBoundWriterAuthority(store);
          await ConsentHistory(store).pauseCapture('fp1', _dataset);
          await store.deactivateContext('cloud_unavailable');
          final inactive = await store.context();
          final capture = await store.meta('offline_capture');
          expect(capture, isNotNull);
          final result = refreshGateHeadless(
            store,
            sharing: AllowedSharing(),
            config: config,
            tokens: Tokens(const CommunityTokenResult(
              CommunityTokenStatus.ok, 'acc',
            )),
            client: client(() => (200, status())),
            readBinding: failPublishing ? bindingForCurrentWriter : () async => null,
            persistVerifiedCache: failPublishing
                ? (_) async => throw StateError('synthetic cache failure')
                : null,
          );
          if (failPublishing) {
            await expectLater(result, throwsStateError);
          } else {
            expect(await result, HeadlessGate.needsForeground);
          }
          expect(await store.context(), inactive);
          expect(await store.meta('offline_capture'), capture);
          expect(await hasPendingStatusVerification(store.db), isTrue);
          expect(await cache(), isNull);
        },
      );
    }

    for (final changeLogin in [false, true]) {
      test(
        'ordinary cloud recovery refuses a new ${changeLogin ? "login" : "stored connection"} during status',
        () async {
          const username = 'ordinary-writer';
          final dataset = datasetKeyForOfficialId(username);
          final prefs = await SharedPreferences.getInstance();
          await prefs.setString(AppPrefsKeys.appMode, AppMode.standalone.name);
          await prefs.setString(AppPrefsKeys.standaloneUsername, username);
          await store.setMeta('local_dataset_id', 'synthetic-local');
          await seedBoundWriterAuthority(store);
          await store.db.update('context', {'dataset_key': dataset});
          await ConsentHistory(store).pauseCapture('fp1', dataset);
          await store.deactivateContext('cloud_unavailable');
          final inactive = await store.context();
          final capture = await store.meta('offline_capture');
          const storage = FlutterSecureStorage();
          final stored = {
            'connection_id': connectionId,
            'dataset_key': dataset,
            'writer_epoch': 1,
            'connection_secret': 'old-secret',
          };
          await storage.write(key: 'community_connection_v1', value: jsonEncode(stored));

          final previousAuth = CommunityAuthService.instance;
          final previousCloud = CloudAvailability.shared;
          final previousPath = await databaseFactory.getDatabasesPath();
          final auth = _ChangingWriterAuth();
          final requests = <http.Request>[];
          await LocalDbService.closeDb();
          await databaseFactory.setDatabasesPath(dir.path);
          CommunityAuthService.instance = auth;
          try {
            await LocalDbService.setMeta(LocalDbService.kakaoMemberMetaKey, auth.kakaoId!);
            final account = CommunityAccountClient(
              supabaseUrl: config.supabaseUrl,
              publishableKey: config.publishableKey,
              client: MockClient((request) async {
                requests.add(request);
                if (changeLogin) {
                  auth.revision++;
                } else {
                  FlutterSecureStorage.setMockInitialValues({
                    'community_connection_v1': jsonEncode({
                      ...stored, 'connection_secret': 'new-secret',
                    }),
                  });
                }
                return http.Response.bytes(utf8.encode(jsonEncode({
                  ...status(),
                  'official_account': {'dataset_key': dataset},
                })), 200);
              }),
            );
            final observations = <HeadlessObservation>[];
            expect(await refreshGateHeadless(
              store,
              sharing: AllowedSharing(),
              config: config,
              client: account,
              secureStorage: storage,
              observe: observations.add,
            ), HeadlessGate.blocked);
            expect(requests, hasLength(1));
            expect(requests.single.url.path, endsWith('/status'));
            expect(jsonDecode(requests.single.body)['connection_id'], connectionId);
            expect(observations.single.httpStatus, 200);
            expect(observations.single.actualHttp, isTrue);
            expect(await store.context(), inactive);
            expect(await store.meta('offline_capture'), capture);
            expect(await hasPendingStatusVerification(store.db), isTrue);
            expect(await cache(), isNull);
            expect(prefs.getString(processingIdentityKey), isNull);
          } finally {
            final cloud = CloudAvailability.shared;
            if (!identical(cloud, previousCloud)) cloud?.dispose();
            CloudAvailability.shared = previousCloud;
            CommunityAuthService.instance = previousAuth;
            await LocalDbService.closeDb();
            await databaseFactory.setDatabasesPath(previousPath);
          }
        },
      );
    }

    test(
      'transient: token or status network failure keeps everything as it was',
      () async {
        for (final (tokens, reply) in [
          (
            Tokens(
              const CommunityTokenResult(
                CommunityTokenStatus.temporarilyUnavailable,
              ),
            ),
            () => (200, status()),
          ),
          (
            Tokens(const CommunityTokenResult(CommunityTokenStatus.ok, 'acc')),
            () => const SocketException('down'),
          ),
          (
            Tokens(const CommunityTokenResult(CommunityTokenStatus.ok, 'acc')),
            () => (
              503,
              <String, Object?>{
                'error': {'code': 'busy', 'message': 'm'},
              },
            ),
          ),
        ]) {
          final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
            config: config,
            tokens: tokens,
            client: client(reply),
          );
          expect(r, HeadlessGate.transient);
          expect(await cache(), isNull);
          expect(await store.activeContext(), isNotNull);
        }
      },
    );

    test(
      'explicit refusal (consent revoked · re-login needed) is recorded and the context is turned off',
      () async {
        final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, status(consent: 'revoked'))),
        );
        expect(r, HeadlessGate.blocked);
        expect((await cache())!['state'], 'consent_required');
        expect(await store.activeContext(), isNull);
        await store.setContext({
          ...?(await store.context())
            ?..remove('id')
            ..remove('state')
            ..remove('verified_at')
            ..remove('inactive_reason'),
        });
        final r2 = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.reauthRequired),
          ),
        );
        expect(r2, HeadlessGate.blocked);
        expect((await cache())!['state'], 'consent_required');
        await store.db.delete('meta', where: 'key=?', whereArgs: ['access_explicit_denial_v1']);
        expect(await refreshGateHeadless(store, sharing: AllowedSharing(), config: config,
          tokens: Tokens(const CommunityTokenResult(CommunityTokenStatus.reauthRequired))),
          HeadlessGate.blocked);
        expect((await cache())!['state'], 'kakao_reauth_required');
      },
    );

    test(
      'rebind stays foreground-only and unusable shared context cannot authorize cached work',
      () async {
        final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'acc'),
          ),
          client: client(() => (200, status(bound: false))),
        );
        expect(r, HeadlessGate.needsForeground);
        expect(await cache(), isNull);
        expect(await store.activeContext(), isNull);
        expect((await store.context())!['connection_id'], connectionId);
      },
    );
    test(
      'occupied status probe is not reported as a real HTTP failure',
      () async {
        final availability = CloudAvailability(store, config.supabaseUrl);
        CloudAvailability.shared = availability;
        addTearDown(() => CloudAvailability.shared = null);
        await store.acquireLease(
          '${availability.key}:probe',
          'other-engine',
          const Duration(seconds: 45),
        );
        var calls = 0;
        HeadlessObservation? observation;
        final result = await refreshGateHeadless(store, sharing: AllowedSharing(),
          config: config,
          tokens: Tokens(
            const CommunityTokenResult(CommunityTokenStatus.ok, 'synthetic'),
          ),
          client: client(() {
            calls++;
            return (200, status());
          }),
          observe: (value) => observation = value,
        );
        expect(result, HeadlessGate.transient);
        expect(calls, 0);
        expect(observation!.actualHttp, false);
        expect(observation!.httpStatus, isNull);
        expect(await availability.consecutiveFailures(), 0);
        expect(await availability.deadline(), isNull);
      },
    );
  });

  test('cache gate invalidation is written for other isolates', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'community_gate_cache_v1',
      jsonEncode({
        'state': 'ok',
        'verified_at': DateTime.now().millisecondsSinceEpoch,
      }),
    );
    final gate = CacheGateCheck();
    expect(await gate.requireFresh(), isTrue);
    gate.invalidate('consent_revoked');
    await pumpEventQueue();
    expect(await gate.requireFresh(), isFalse);
    expect(gate.blockedState, 'invalidated:consent_revoked');
  });

  test('headless status keeps its monotonic expiry after wall clock rollback', () {
    final received = DateTime.utc(2026, 12, 1, 6);
    var elapsed = const Duration(seconds: 40);
    final age = HeadlessStatusAge(
      received.millisecondsSinceEpoch,
      received.add(const Duration(seconds: 20)),
      elapsed: () => elapsed,
    );
    final rolledBack = received.add(const Duration(seconds: 21));
    expect(age.isFresh(rolledBack, const Duration(seconds: 60)), isTrue);
    elapsed += const Duration(microseconds: 1);
    expect(age.isFresh(rolledBack, const Duration(seconds: 60)), isFalse);
  });

  test('active foreground upload defers the worker without a status publication', () async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: AppMode.standalone.name,
      AppPrefsKeys.secureStorageV10Migrated: true,
      AppPrefsKeys.sharingSelected: true,
    });
    const confirmed = 'confirmed:11111111-1111-4111-8111-111111111111';
    await store.setMeta(statusVerificationKey, confirmed);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final requests = <Map>[];
    messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (call) async {
      requests.add(call.arguments as Map);
      return {'registered': true};
    });
    addTearDown(() => messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null));
    var statusReads = 0;
    for (final (minutes, delayMs) in [
      (1, (const Duration(minutes: 1) + minRequestInterval).inMilliseconds),
      (6, (const Duration(minutes: 6) + minRequestInterval).inMilliseconds),
    ]) {
      final duration = Duration(minutes: minutes);
      expect(await store.acquireLease('upload', 'foreground', duration), isTrue);
      final lease = (await store.leaseRow('upload'))!;
      final checkedAt = DateTime.parse(lease['until'] as String).subtract(duration);
      requests.clear();
      final ran = await runCommunityUploadTask(
        communityRecoveryTaskName,
        now: checkedAt,
        openStore: () async => store,
        verifyGate: (s, _) async {
          statusReads++;
          await s.setMeta(statusVerificationKey, 'pending:11111111-1111-4111-8111-111111111111');
          return HeadlessGate.transient;
        },
        upload: (_) async => fail('competing worker must not enter upload'),
      );
      expect(statusReads, 0);
      expect(await store.meta(statusVerificationKey), confirmed);
      expect(ran, isTrue);
      expect(requests.single['delay_ms'], delayMs);
    }
  });

  test('lease contention is due just after the live lease, not five minutes', () {
    final checkedAt = DateTime.utc(2026, 12, 5, 12);
    expect(uploadContentionDelay(checkedAt, null), const Duration(seconds: 30));
    expect(
      uploadContentionDelay(
        checkedAt,
        checkedAt.add(const Duration(seconds: 10)),
      ),
      const Duration(seconds: 10) + minRequestInterval,
    );
    expect(
      uploadContentionDelay(
        checkedAt,
        checkedAt.subtract(const Duration(seconds: 10)),
      ),
      minRequestInterval,
    );
  });

  test(
    'leaseless contention retries after 30 seconds, not five minutes',
    () async {
      // R6-A3: 활성 upload 임대가 없을 때(예: driver_Coalesced 무리스 경합)의
      // 후속 재시도 지연은 5분이 아니라 30초다. 항상 5분으로 미루는 회귀에서는
      // delay_ms가 300000이 되어 이 시험이 실패한다. 위 임대 있음 시험은
      // liveUntil + 요청 간격으로 보존한다(남은 임대가 짧으면 그만큼만 기다린다).
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.secureStorageV10Migrated: true,
        AppPrefsKeys.sharingSelected: true,
        'community_gate_cache_v1': jsonEncode({
          'state': 'ok',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      });
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final reservations = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
        call,
      ) async {
        if (call.method == 'scheduleWork') {
          final args = Map<Object?, Object?>.of(call.arguments as Map);
          if (args['unique'] == communityRecoveryUniqueName) {
            reservations.add(args);
          }
        }
        return {'registered': true};
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null),
      );
      final now = DateTime.now().toUtc();
      expect(
        await runCommunityUploadTask(
          communityRecoveryTaskName,
          now: now,
          openStore: () async => store,
          verifyGate: (s, p) async => HeadlessGate.ok,
          upload: (_) async => throw const AuthFenceWait('driver_Coalesced'),
          recoveryCheck: (s, {now}) async => true,
        ),
        isTrue,
      );
      expect(reservations, hasLength(1));
      expect(reservations.single['task'], communityRecoveryTaskName);
      expect(reservations.single['delay_ms'], 30000);
    },
  );

  test(
    'a busy lease entry reports contention without a native entry stall',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.secureStorageV10Migrated: true,
        AppPrefsKeys.sharingSelected: true,
        'community_gate_cache_v1': jsonEncode({
          'state': 'ok',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      });
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final reservations = <Map<Object?, Object?>>[];
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
        call,
      ) async {
        if (call.method == 'scheduleWork') {
          final args = Map<Object?, Object?>.of(call.arguments as Map);
          if (args['unique'] == communityRecoveryUniqueName) {
            reservations.add(args);
          }
        }
        return {'registered': true};
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          NativeWorkScheduler.channel,
          null,
        ),
      );
      final stalls = <Map<String, Object?>>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        final record = (jsonDecode(line.substring('SR_U2 '.length)) as Map)
            .cast<String, Object?>();
        if (record['event'] == 'uploadStall') stalls.add(record);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);
      final now = DateTime.now().toUtc();
      final until = now.add(const Duration(minutes: 1));
      expect(
        await runCommunityUploadTask(
          communityRecoveryTaskName,
          now: now,
          openStore: () async => store,
          verifyGate: (s, p) async => HeadlessGate.ok,
          upload: (_) async => throw HeadlessUploadBusy(until),
          recoveryCheck: (s, {now}) async => true,
        ),
        isTrue,
      );
      expect(reservations, hasLength(1));
      expect(stalls.where((r) => r['phase'] == 'nativeEntry'), isEmpty);
      expect(
        stalls.where(
          (r) =>
              r['phase'] == 'preflight' && r['code'] == 'busy_other_run',
        ),
        hasLength(1),
      );
    },
  );

  test(
    'a live upload lease reports its work-manager wake, scope and remaining time',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.secureStorageV10Migrated: true,
        AppPrefsKeys.sharingSelected: true,
        'community_gate_cache_v1': jsonEncode({
          'state': 'ok',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      });
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
        call,
      ) async => {'registered': true});
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          NativeWorkScheduler.channel,
          null,
        ),
      );
      final stalls = <Map<String, Object?>>[];
      final previousSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.resetUploadStallsForTest();
      RuntimeDiagnostics.sink = (line) {
        previousSink?.call(line);
        final record = (jsonDecode(line.substring('SR_U2 '.length)) as Map)
            .cast<String, Object?>();
        if (record['event'] == 'uploadStall') stalls.add(record);
      };
      addTearDown(() => RuntimeDiagnostics.sink = previousSink);

      const duration = Duration(minutes: 5);
      final owner = LeaseLiveness.system.mint();
      expect(await store.acquireLease('upload', owner, duration), isTrue);
      addTearDown(() => store.releaseLease('upload', owner));
      final until = DateTime.parse(
        (await store.leaseRow('upload'))!['until'] as String,
      );
      final now = until.subtract(duration);
      expect(
        await runCommunityUploadTask(
          communityRecoveryTaskName,
          now: now,
          openStore: () async => store,
          verifyGate: (s, p) async =>
              fail('a live lease must defer before the gate'),
          upload: (_) async => fail('a competing worker must not upload'),
          recoveryCheck: (s, {now}) async => true,
        ),
        isTrue,
      );

      final busy = stalls
          .where(
            (r) => r['phase'] == 'preflight' && r['code'] == 'busy_other_run',
          )
          .toList();
      expect(busy, hasLength(1));
      expect(busy.single['wake_source'], 'work_manager');
      expect(busy.single['lease_scope'], 'same_process');
      expect(busy.single['lease_remaining_ms'], duration.inMilliseconds);

      // The owner's pid/start/uuid text never enters a record.
      final encoded = stalls.map(jsonEncode).join('\n');
      expect(encoded, isNot(contains(owner)));
      expect(encoded, isNot(contains(owner.split(':')[3])));
    },
  );

  group('WorkManager task', () {
    test(
      'three headless runs with a pending raw receipt schedule no upload wake',
      () async {
        final previousAuth = CommunityAuthService.instance;
        final previousCloud = CloudAvailability.shared;
        final previousSharing = SharingScope.service;
        final previousPath = await databaseFactory.getDatabasesPath();
        final previousRebuildBlocks = SyncEngine.rebuildBlocks;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final wakeRequests = <MethodCall>[];
        messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, (
          call,
        ) async {
          if ((call.arguments as Map?)?['unique'] ==
              'community-upload-wake-v3') {
            wakeRequests.add(call);
          }
          return {'registered': true};
        });
        addTearDown(() async {
          messenger.setMockMethodCallHandler(NativeWorkScheduler.channel, null);
          CommunityAuthService.instance = previousAuth;
          if (!identical(CloudAvailability.shared, previousCloud)) {
            CloudAvailability.shared?.dispose();
          }
          CloudAvailability.shared = previousCloud;
          SharingScope.resetForTest();
          if (previousSharing != null) SharingScope.install(previousSharing);
          SyncEngine.rebuildBlocks = previousRebuildBlocks;
          await LocalDbService.closeDb();
          await databaseFactory.setDatabasesPath(previousPath);
        });
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: AppMode.standalone.name,
          AppPrefsKeys.standaloneUsername: 'fixture',
          AppPrefsKeys.secureStorageV10Migrated: true,
          AppPrefsKeys.sharingSelected: true,
        });
        final officialDataset = datasetKeyForOfficialId('fixture');
        await store.db.update('context', {'dataset_key': officialDataset});
        FlutterSecureStorage.setMockInitialValues({
          'community_connection_v1': jsonEncode({
            'connection_id': connectionId,
            'dataset_key': officialDataset,
            'writer_epoch': 1,
          }),
        });
        final auth = BoundWriterAuthFixture(fingerprint: 'fp1');
        CommunityAuthService.instance = auth;
        await LocalDbService.closeDb();
        await databaseFactory.setDatabasesPath(dir.path);
        await LocalDbService.setMeta(
          LocalDbService.kakaoMemberMetaKey,
          auth.kakaoId!,
        );
        await DbOptimize.writeMeta({
          'target': mobileParserVersion,
          'done': true,
        });
        await seedBoundWriterAuthority(store);
        final local = await store.localDatasetId();
        final response = {
          ...status(),
          'official_account': {'dataset_key': officialDataset},
          'ingest': {
            'contracts': [2],
            'raw_policy_version': '2026-09-28.1',
          },
        };
        await ConsentHistory(store).event(
          'fp1',
          'active',
          'server-status',
          status: response,
          grant: 'grant-1',
        );
        await store.setMeta(rawBackfillUnstickKey, rawBackfillUnstickVersion);
        await store.setMeta(
          'raw_backfill',
          jsonEncode({
            'contract': 'v2',
            'run_id': 'raw-run',
            'phase': 'uploading',
            'state': 'uploading',
            'listing_complete': true,
            'local_dataset_id': local,
            'contributor_fingerprint': 'fp1',
            'dataset_key': officialDataset,
          }),
        );
        final items = SqliteBackfillItems(store, () async {});
        await items.reset('raw-run', {
          'report': {
            'state': 'queued',
            'attempts': 0,
            'eligible': true,
            'event_id': 'raw-event',
          },
        });
        await store.db.insert('source_journal', {
          'event_id': 'raw-event',
          'source_report_id': 'report',
          'project_namespace': projectNamespace(config.supabaseUrl),
          'local_dataset_id': local,
          'dataset_key': officialDataset,
          'source_revision': 1,
          'event_type': 'report_observation',
          'captured_at': isoUtc(DateTime.now()),
          'capture_trigger': 'raw_backfill',
          'schema_version': 2,
          'parser_version': mobileParserVersion,
          'payload_json': '{}',
          'payload_sha256': '0' * 64,
          'eligible': 1,
          'personal_save_state': 'saved',
        });
        var checks = 0;
        final account = client(() {
          checks++;
          return (200, response);
        });
        for (var run = 1; run <= 3; run++) {
          expect(
            await runCommunityUploadTask(
              communityPeriodicTaskName,
              openStore: () async => store,
              verifyGate: (s, prefs) => refreshGateHeadless(
                s,
                prefs: prefs,
                sharing: AllowedSharing(),
                config: config,
                client: account,
                tokens: Tokens(
                  const CommunityTokenResult(
                    CommunityTokenStatus.ok,
                    'synthetic',
                  ),
                ),
              ),
              recoveryCheck: (_, {now}) async => false,
              upload: (_) async =>
                  const UploadRunResult(runId: '', result: 'no_change'),
            ),
            isTrue,
          );
          expect(
            jsonDecode((await store.meta(BackfillProgress.paceKey))!)['bg'],
            run,
          );
          expect(
            (await items.queued('raw-run', 10)).single.$2['event_id'],
            'raw-event',
          );
        }
        expect(checks, 3);
        expect(wakeRequests, isEmpty);
      },
    );

    test('Client and demo modes do nothing and report success', () async {
      for (final prefs in [
        {AppPrefsKeys.appMode: AppMode.server.name},
        {
          AppPrefsKeys.appMode: AppMode.standalone.name,
          AppPrefsKeys.standaloneDemoMode: true,
        },
      ]) {
        SharedPreferences.setMockInitialValues(prefs);
        expect(await runCommunityUploadTask(communityPeriodicTaskName), isTrue);
      }
    });

    test(
      'an unexpected failure before saving state asks the OS to retry',
      () async {
        SharedPreferences.setMockInitialValues({
          AppPrefsKeys.appMode: AppMode.standalone.name,
          AppPrefsKeys.secureStorageV10Migrated: true,
        });
        // 플러그인 없는 테스트 환경: 기본 경로의 community.db 를 열 수 없다 → 저장 전 실패
        expect(
          await runCommunityUploadTask(communityMidnightTaskName),
          isFalse,
        );
      },
    );
  });

  test(
    'an unexpected exception inside the task is raised, not turned into false (OPTLINK-BACKFILL-3X ③)',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.secureStorageV10Migrated: true,
        AppPrefsKeys.sharingSelected: true,
        'community_gate_cache_v1': jsonEncode({
          'state': 'ok',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      });
      // 예전: 바깥 catch가 false를 돌려 디스패처가 'deferred'(WorkManager 성공)로 보고했다.
      await expectLater(
        runCommunityUploadTask(
          communityPeriodicTaskName,
          openStore: () async => store,
          verifyGate: (s, p) async => HeadlessGate.ok,
          upload: (t) async => throw StateError('upload exploded'),
          recoveryCheck: (s, {now}) async => true,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'upload exploded',
          ),
        ),
      );
    },
  );

  test(
    'the hourly task runs recovery even when the midnight key is held by another run',
    () async {
      SharedPreferences.setMockInitialValues({
        AppPrefsKeys.appMode: AppMode.standalone.name,
        AppPrefsKeys.secureStorageV10Migrated:
            true, // 포그라운드 앱이 보안 저장소 이관을 끝낸 설치본
        // 공유 선택 폰으로 둔다(분배 문 통과 — gate·전송은 주입).
        AppPrefsKeys.sharingSelected: true,
        'community_gate_cache_v1': jsonEncode({
          'state': 'ok',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      });
      final now = DateTime.now().toUtc();
      // 다른 실행이 오늘 자정 key 를 잡고 있다(유효 lease) → catchUp 은 deferred
      await store.db.insert('schedule_runs', {
        'project_namespace': projectNamespace(
          CommunityAuthConfig.fromEnvironment.supabaseUrl,
        ),
        'contributor_fingerprint': 'fp1',
        'local_dataset_id': await store.localDatasetId(),
        'writer_epoch': 1,
        'schedule_key': dueKey(now),
        'scheduled_date_kst': dueKey(now).substring(9),
        'due_at_utc': isoUtc(dueAtUtc(dueKey(now))),
        'state': 'running',
        'attempts': 1,
        'lease_owner': 'scheduler:os:other',
        'lease_until': isoUtc(now.add(const Duration(minutes: 5))),
      });
      final triggers = <String>[];
      final ok = await runCommunityUploadTask(
        communityPeriodicTaskName,
        now: now,
        openStore: () async => store,
        verifyGate: (s, p) async => HeadlessGate.ok,
        upload: (t) async {
          triggers.add(t);
          return UploadRunResult(runId: 'r', result: 'sent');
        },
        recoveryCheck: (s, {now}) async => true,
      );
      expect(ok, isTrue);
      expect(triggers, ['recovery'], reason: '자정은 다른 실행 몫(deferred), 복구는 따로');
    },
  );

  test(
    'a background 403 invalidation is written before the task ends',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'community_gate_cache_v1',
        jsonEncode({
          'state': 'ok',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      final gate = CacheGateCheck();
      gate.invalidate('consent_revoked');
      await gate.flush();
      expect(
        jsonDecode(prefs.getString('community_gate_cache_v1')!)['state'],
        'invalidated:consent_revoked',
      );
    },
  );

  group('app upload controller', () {
    test(
      'a wake that arrives during a run is not lost; triggers merge to the wider one',
      () async {
        final triggers = <String>[];
        final release = Completer<void>();
        late CommunityUploadController controller;
        final uploader = CountingUploader((trigger) async {
          triggers.add(trigger);
          if (triggers.length == 1) await release.future;
          return UploadRunResult(runId: 'r', result: 'sent');
        });
        controller = CommunityUploadController();
        controller.start(() async => uploader, sharing:AllowedSharing()); // recovery
        await pumpEventQueue();
        controller.wake(); // realtime while running
        controller.wake('manual');
        controller.wake();
        release.complete();
        await controller.idle();
        expect(triggers, ['recovery', 'manual']);
        controller.stop();
      },
    );

    test(
      'schedules the next retry; waits nothing for auth/consent/gate; continues right away after more_pending',
      () async {
        final now = DateTime.utc(2026, 9, 27);
        final controller = CommunityUploadController(now: () => now);
        var result = 'cooldown';
        final uploader = CountingUploader(
          (t) async => UploadRunResult(runId: 'r', result: result),
        );
        uploader.due = now.add(const Duration(minutes: 3));
        controller.start(() async => uploader, sharing:AllowedSharing());
        await controller.idle();
        expect(controller.scheduledAt, now.add(const Duration(minutes: 3)));
        for (final r in ['needs_auth', 'needs_consent', 'blocked_gate']) {
          result = r;
          controller.wake();
          await controller.idle();
          expect(controller.scheduledAt, isNull, reason: r);
        }
        result = 'more_pending';
        controller.wake();
        await controller.idle();
        expect(controller.scheduledAt, now.add(minRequestInterval));
        result = 'busy_other_run';
        controller.wake();
        await controller.idle();
        expect(controller.scheduledAt, now.add(const Duration(seconds: 5)));
        controller.stop();
        expect(controller.scheduledAt, isNull);
        controller.wake();
        await controller.idle();
        expect(controller.scheduledAt, isNull, reason: '멈춘 뒤에는 깨우지 않는다');
      },
    );
  });
}
