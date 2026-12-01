import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/capture_retry_store.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_engine.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';
import 'package:safetyreport/community/upload/share_full_sync_job.dart';
import 'package:safetyreport/community/upload/persistent_share_upload_service.dart';
import 'package:safetyreport/community/capture/local_capture_draft.dart';
import 'package:safetyreport/screens/sharing_setup_screen.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:safetyreport/widgets/community_account_card.dart';
import 'package:safetyreport/widgets/report_map_overlays.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/auth_product_host_fixture.dart';
import '../../support/kakao_owner.dart';
import '../fake_account.dart';

const _user = '88777777-7777-4777-8777-777777777777';
const _member = '12345';
const _consentKey = Key('sharingSetupConsent');
const _existingKey = Key('sharingRecoveryConfirm');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final hosts = PrebootedAndroidChannelHosts.register();
  late AuthProductHostFixture host;
  late Directory dir;
  late CommunityStore store;
  late CommunityAuthService auth;
  late FakeAccountServer server;
  late CommunityGate gate;
  late SharingStatusService sharing;
  late List<ShareUploadScope> started;
  late List<ShareUploadScope> sent;
  PersistentShareUploadService? jobService;
  late int channelCalls;
  late int candidateLogouts, proofCalls, candidateStatusCalls;
  late bool connectedBeforeConfirmation;
  late bool hasPriorConsent, confirmedInUi, revokedOnConfirmation;
  late String exchangeMember;
  late DirectKakaoOwner localOwner;
  late FakeDirectKakaoBackend directBackend;
  late int exchanges;
  Object? starterError;
  const storage = FlutterSecureStorage();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.appMode: 'standalone',
      AppPrefsKeys.standaloneUsername: 'official',
    });
    FlutterSecureStorage.setMockInitialValues({});
    OwnershipBroker.resetEngineForTest();
    candidateLogouts = 0;
    proofCalls = 0;
    candidateStatusCalls = 0;
    channelCalls = 0;
    connectedBeforeConfirmation = false;
    hasPriorConsent = false;
    exchangeMember = _member;
    exchanges = 0;
    confirmedInUi = false;
    revokedOnConfirmation = false;
    starterError = null;
    started = [];
    sent = [];
    jobService = null;
    dir = await Directory.systemTemp.createTemp('first-share-entry-');
    await databaseFactory.setDatabasesPath(dir.path);
    store = await CommunityStore.open(
      path: '${dir.path}/community.db',
      scopeRoot: '${dir.path}/scope',
    );
    host = await hosts.take();
    host.beforeCall = (_, _) => channelCalls++;
    final configuredOwner = DirectKakaoOwner(
      backend: FakeDirectKakaoBackend(memberId: int.parse(_member)),
      nativeAppKey: 'test-key',
    );
    final verified = await configuredOwner.verify(
      interaction: acceptTestOwner,
      current: () => true,
    ) as LocalOwnerVerified;
    expect(await configuredOwner.accept(verified, current: () async => true), true);
    directBackend = FakeDirectKakaoBackend();
    localOwner = DirectKakaoOwner(backend: directBackend, nativeAppKey: 'test-key');
    auth = CommunityAuthService(
      config: testAuthConfig(),
      storage: storage,
      launcher: (_) async => fail('unexpected second login browser'),
      client: MockClient((request) async {
        switch (request.url.path) {
          case '/auth/v1/token':
            expect(request.url.queryParameters['grant_type'], 'id_token');
            exchanges++;
            return http.Response(
              jsonEncode({
                'access_token': 'test-token',
                'refresh_token': 'test-refresh',
                'expires_in': 3600,
                'user': {'id': _user},
              }),
              200,
            );
          case '/auth/v1/user':
            return http.Response(
              jsonEncode({
                'id': _user,
                'identities': [
                  {
                    'provider': 'kakao',
                    'id': exchangeMember,
                    'identity_data': {
                      'provider_id': exchangeMember,
                      'sub': exchangeMember,
                    },
                  },
                ],
              }),
              200,
            );
          case '/auth/v1/logout':
            candidateLogouts++;
            return http.Response('{}', 204);
          default:
            throw StateError('unexpected auth endpoint ${request.url.path}');
        }
      }),
    );
    // The server can already have an active grant. It must not be enough
    // to start a connection before this screen finishes the explicit consent.
    server = FakeAccountServer(
      status: () {
        if (auth.state.value.phase == CommunityAccountPhase.confirmRequired) {
          candidateStatusCalls++;
        }
        final revoked = revokedOnConfirmation && confirmedInUi;
        final active =
            !revoked && (hasPriorConsent || server.count('/consent') > 0);
        final fingerprint = sha256
            .convert(utf8.encode('sr-community-account|v1|$_user'))
            .toString()
            .substring(0, 32);
        final status = active
            ? statusJson(fingerprint: fingerprint)
            : statusJson(
                consentState: revoked ? 'revoked' : 'none',
                consentPolicy: null,
                fingerprint: fingerprint,
              );
        final connected = server.count('/connections') > 0;
        status['official_account'] = {
          'dataset_key': connected ? datasetKeyForOfficialId('official') : null,
        };
        if (connected) {
          status['connection'] = {
            'status': 'active',
            'bound_to_current_session': true,
            'writer_epoch': 3,
          };
        }
        return status;
      },
    );
    server.onConsent = () {
      expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(server.count('/connections'), 0);
      expect(sent, isEmpty);
    };
    auth.state.addListener(() {
      if (auth.state.value.phase == CommunityAccountPhase.connected &&
          !confirmedInUi) {
        connectedBeforeConfirmation = true;
      }
    });
    gate = CommunityGate(
      config: testAuthConfig(),
      auth: auth,
      store: store,
      accountClient: server.accountClient(),
      configStatus: () => 'ok',
      appMode: () => 'standalone',
      officialAccountId: () async => 'official',
      checkDataOwner: ownerOk,
      deviceLabel: () => 'test phone',
      projectNamespace: () => projectNamespace(auth.config.supabaseUrl),
    );
    sharing = assembleSharingStatus(
      store: store,
      requireFreshSharing: () => gate.requireFresh(),
      dbOwner: () async => _member,
      sessionFingerprint: auth.sessionFingerprint,
    );
    SharingScope.install(sharing);
    AuthControlSharing.bind(
      service: sharing,
      mayQueryServer: sharing.mayQueryServer,
      isSharingActive: sharing.isSharingActive,
    );
    AuthControlWiring.invoker = host.invoke;
    registerM1fAuthProduct(openStore: () async => store);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          return switch (call.method) {
            'authLockSessionAcquire' => true,
            'authLockSessionRelease' => null,
            _ => null,
          };
        });
  });

  tearDown(() async {
    await jobService?.idle();
    gate.dispose();
    auth.state.dispose();
    AuthControlWiring.invoker = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    AuthControlSharing.unbind();
    SharingScope.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    await host.dispose();
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  Widget app() => MaterialApp(
    navigatorKey: communityAuthNavigatorKey,
    scaffoldMessengerKey: communityAuthMessengerKey,
    builder: (_, child) => CommunityAuthPrompt(service: auth, child: child!),
    home: Scaffold(
      body: Builder(
        builder: (context) => MapShareSetupButton(
          onPressed: () => SharingSetupScreen.open(
            context,
            builder: (_) => SharingSetupScreen(
              gate: gate,
              auth: auth,
              store: store,
              dbOwner: () async => _member,
              localOwner: localOwner,
              officialUsername: 'official',
              proofBuilder: (_) async {
                proofCalls++;
                return 'synthetic-proof';
              },
              starter: (scope, {required reason}) async {
                final jobs = ShareFullSyncJobs(
                  db: store.db,
                  write: store.transaction,
                );
                final service = jobService = PersistentShareUploadService(
                  jobs: jobs,
                  sharing: sharing,
                  currentScope: () async {
                    final draft = await LocalCaptureDraft.beforeFetch(
                      sharing: sharing,
                      store: store,
                      projectNamespace: scope.projectNamespace,
                    );
                    final origin = draft.scope?.localOrigin;
                    return origin == null
                        ? null
                        : ShareUploadScope(
                            projectNamespace: scope.projectNamespace,
                            ownerId: origin.ownerId!,
                            datasetKey: origin.datasetKey!,
                            localDatasetId: origin.localDatasetId!,
                            consentGrantId: origin.consentGrantId!,
                          );
                  },
                  collect: (attempt, shouldContinue) async {
                    expect(await shouldContinue(), true);
                    expect(server.count('/consent'), hasPriorConsent ? 0 : 1);
                    expect(server.count('/connections'), greaterThan(0));
                    sent.add(
                      attempt.scope,
                    ); // Synthetic consumer at the collector seam.
                    return const ShareCollectionOutcome(complete: true);
                  },
                  progress: (scope, _) async => ShareUploadProgress(
                    scope: scope,
                    phase: ShareUploadPhase.collecting,
                    checkedReports: 0,
                    completedReports: 0,
                    pendingReports: 0,
                    collectionComplete: false,
                    updatedAt: DateTime.now(),
                  ),
                  scheduleExistingWake: (_, _) async {},
                  reportFailure: (error, _) => throw error,
                );
                try {
                  final progress = await service.startOrResume(
                    scope,
                    reason: reason,
                  );
                  expect(await jobs.read(scope), isNotNull);
                  started.add(scope);
                  return progress;
                } catch (error) {
                  starterError = error;
                  rethrow;
                }
              },
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> until(WidgetTester tester, bool Function() condition) async {
    final limit = DateTime.now().add(const Duration(seconds: 50));
    while (!condition() && DateTime.now().isBefore(limit)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump();
    }
  }

  Future<void> openAndPrepare(WidgetTester tester) async {
    final previousExchanges = exchanges;
    await tester.tap(find.byKey(const Key('map-share-setup-button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sharingSetupLogin')));
    await until(tester, () => exchanges == previousExchanges + 1);
    expect(exchanges, previousExchanges + 1);
    expect(directBackend.attempts.length, 0);
  }

  Future<void> login(WidgetTester tester) async {
    await openAndPrepare(tester);
    final key = hasPriorConsent ? _existingKey : _consentKey;
    await until(tester, () => find.byKey(key).evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.byType(CommunityConfirmDialog), findsNothing);
    expect(tester.takeException(), isNull);
  }

  for (final count in [0, 1, 2]) {
    testWidgets(
      count == 2
          ? 'existing grant waits for confirmation and sends no new consent'
          : 'first share with $count private observation stays a candidate until consent',
      (tester) async {
        hasPriorConsent = count == 2;
        if (count == 1) {
          await tester.runAsync(() async {
            const source = 'private-report';
            final detail = <String, dynamic>{
              'C_NO': source,
              'STTEMNT_NO': 'SPP-2611-1000001',
              'C_NOW': 10,
              'C_A_TITLE': '(자동차·교통위반) 신호위반',
              'C_DATE': '2026-11-01 09:00:00',
              'C_A_CONTENTS': '시험 신고',
              'answers': [
                {
                  'C_MANAGER_TYPE_NM': '수용',
                  'C_MANAGE_CONTENTS': '시험 답변',
                  'C_MANAGE_ORG_NAME': '시험기관',
                  'C_DATE': '2026-11-03',
                },
              ],
            };
            final saved = await SyncEngine.captureAndSaveDetail(
              cNo: source,
              item: {},
              detail: detail,
              envelope: {'result': detail},
              trigger: 'realtime',
              tracker: CaptureTracker(),
              communityStore: store,
              retryFile: File('${dir.path}/community_capture_retry.json'),
              projectNamespace: projectNamespace(auth.config.supabaseUrl),
              rawFileDir: dir,
            );
            expect(saved.rawReady, isTrue);
            expect(await store.db.query('detail_status'), hasLength(1));
            expect(await store.db.query('source_journal'), isEmpty);
          });
        }
        await tester.pumpWidget(app());
        await login(tester);
        final button = hasPriorConsent ? _existingKey : _consentKey;
        expect(find.byKey(button), findsOneWidget);
        expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
        expect(
          await storage.read(key: CommunityAuthService.sessionKey),
          isNull,
        );
        expect(await sharing.isSharingSelected(), false);
        expect(connectedBeforeConfirmation, false);
        expect(candidateStatusCalls, 1);
        expect(server.count('/policy'), hasPriorConsent ? 0 : 1);
        expect(server.count('/consent'), 0);
        expect(server.count('/connections'), 0);
        expect(started, isEmpty);
        expect(sent, isEmpty);
        expect(channelCalls, 0);
        if (!hasPriorConsent) {
          await tester.tap(find.byType(CheckboxListTile));
          await tester.pump();
        }
        confirmedInUi = true;
        final consent = tester.widget<FilledButton>(find.byKey(button));
        // Keep the host-backed consent action in the real async zone until
        // the authenticated transition and writer check actually finish.
        await tester.runAsync(consent.onPressed! as Future<void> Function());
        // The collector can report before the fixture's post-start DB read.
        await until(
          tester,
          () =>
              (started.isNotEmpty && sent.isNotEmpty) ||
              find
                  .textContaining('공유 시작을 마치지 못했어요. 다시 시도해 주세요.')
                  .evaluate()
                  .isNotEmpty,
        );
        expect(
          candidateStatusCalls,
          1,
          reason: 'only the initial candidate status',
        );
        expect(server.count('/consent'), hasPriorConsent ? 0 : 1);
        expect(proofCalls, hasPriorConsent ? 0 : 1);
        expect(connectedBeforeConfirmation, false);
        expect(auth.state.value.phase, CommunityAccountPhase.connected);
        expect(await sharing.isSharingSelected(), true);
        expect(channelCalls, greaterThan(0));
        expect(server.count('/connections'), 1, reason: 'gate: ${gate.state.state}');
        expect(
          started,
          hasLength(1),
          reason: "starter error: $starterError, gate: ${gate.state.state}",
        );
        expect(sent, started);
        expect(gate.hasConfirmedCaptureWriter, isTrue);
        final scopedReads = server.requests.where((request) =>
            request.url.path.endsWith('/status') &&
            (jsonDecode(request.body) as Map)['connection_id'] == 'conn-1');
        expect(scopedReads, isNotEmpty);
        expect(scopedReads.every(
          (request) => request.headers['cache-control'] == 'no-cache, no-store',
        ), isTrue);
        expect(find.byType(CommunityConfirmDialog), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.runAsync(() async {
          await jobService!.idle();
        });
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
      timeout: const Timeout(Duration(seconds: 80)),
    );
  }

  testWidgets(
    'the connection gate blocks sharing when the existing grant was revoked',
    (tester) async {
      hasPriorConsent = true;
      revokedOnConfirmation = true;
      await tester.pumpWidget(app());
      await login(tester);
      expect(find.byKey(_existingKey), findsOneWidget);
      expect(auth.state.value.phase, CommunityAccountPhase.confirmRequired);
      expect(server.count('/connections'), 0);
      expect(sent, isEmpty);

      confirmedInUi = true;
      final confirm = tester.widget<FilledButton>(find.byKey(_existingKey));
      await tester.runAsync(() async {
        confirm.onPressed!();
      });
      await until(
        tester,
        () =>
            gate.state.state == 'consent_required' &&
            tester
                .widgetList<FilledButton>(find.byKey(_existingKey))
                .any((button) => button.onPressed != null),
      );
      expect(auth.state.value.phase, CommunityAccountPhase.connected);
      expect(gate.state.state, 'consent_required');
      expect(gate.canEnter, isFalse);
      expect(
        tester.widget<FilledButton>(find.byKey(_existingKey)).onPressed,
        isNotNull,
      );
      expect(candidateStatusCalls, 1);
      expect(server.count('/consent'), 0);
      expect(proofCalls, 0);
      expect(server.count('/connections'), 0);
      expect(started, isEmpty);
      expect(sent, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
    timeout: const Timeout(Duration(seconds: 80)),
  );

  testWidgets(
    'withdrawal after the consent request wins before the reset starts',
    (tester) async {
      server.beforeConsentReply = () => bumpSharingRevocation(store: store);
      await tester.pumpWidget(app());
      await login(tester);
      await tester.tap(find.byType(CheckboxListTile));
      await tester.pump();
      confirmedInUi = true;
      final button = tester.widget<FilledButton>(find.byKey(_consentKey));
      await tester.runAsync(button.onPressed! as Future<void> Function());
      await tester.pump();
      expect(server.count('/consent'), 1);
      await tester.runAsync(() async {
        expect(await store.meta('revoke_pending'), isNull);
        expect(await readStoredRevocationRevision(store.db), 1);
        expect((await sharing.readLocalCaptureOrigin()).kind, LocalCaptureOriginKind.none);
      });
      expect(started, isEmpty);
      expect(sent, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(seconds: 80)),
  );

  Future<void> waitUntilSignedOut(WidgetTester tester, int logouts) async {
    await until(
      tester,
      () =>
          candidateLogouts == logouts &&
          auth.state.value.phase == CommunityAccountPhase.disconnected,
    );
    expect(auth.state.value.phase, CommunityAccountPhase.disconnected);
    expect(auth.state.value.candidate, isNull);
    expect(candidateLogouts, logouts);
    var idle = false;
    unawaited(gate.idleForTest().then((_) => idle = true));
    await until(tester, () => idle);
    expect(idle, isTrue);
  }

  testWidgets(
    'Back discards the owned candidate and the next map entry logs in',
    (tester) async {
      await tester.pumpWidget(app());
      await login(tester);
      final first = auth.state.value.candidate;
      await tester.pageBack();
      await tester.pumpAndSettle();
      await waitUntilSignedOut(tester, 1);

      await login(tester);
      expect(auth.state.value.candidate, isNot(same(first)));
      expect(await sharing.isSharingSelected(), isFalse);
      expect(await storage.read(key: CommunityAuthService.sessionKey), isNull);
      expect(server.count('/consent'), 0);
      expect(server.count('/connections'), 0);
      expect(channelCalls, 0);
      expect(started, isEmpty);
      expect(sent, isEmpty);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await waitUntilSignedOut(tester, 2);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(seconds: 80)),
  );

  testWidgets(
    'owner mismatch closes the owned candidate without a global prompt',
    (tester) async {
      exchangeMember = '54321';
      await tester.pumpWidget(app());
      await openAndPrepare(tester);
      final warning = find.text('지금 로그인한 카카오 계정은 이 휴대폰에 연결된 계정과 달라요.');

      await until(tester, () => warning.evaluate().isNotEmpty);
      await waitUntilSignedOut(tester, 1);
      expect(warning, findsOneWidget);
      expect(find.byType(CommunityConfirmDialog), findsNothing);
      expect(tester.takeException(), isNull);
      expect(server.count('/status'), 0);
      expect(server.count('/binding-check'), 0);
      expect(server.count('/consent'), 0);
      expect(server.count('/connections'), 0);
      expect(await storage.read(key: CommunityAuthService.sessionKey), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    timeout: const Timeout(Duration(seconds: 80)),
  );
}
