import 'sharing_fixture.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'ownership/common_status_test.dart' as ownership_wire;
// Real legacy uploader + auth authority + complete ownership snapshot. Only the
// external principal store, personal-DB binding and HTTP peer are fixtures.
import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/capture/community_capture.dart';
import 'package:safetyreport/community/capture/raw_ingest.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/gate/access_evidence.dart';
import 'package:safetyreport/community/gate/status_verification.dart';
import 'package:safetyreport/community/ownership/common_status.dart';
import 'package:safetyreport/community/ownership/upload_gate.dart';
import 'package:safetyreport/community/upload/community_schedule.dart';
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/models/app_mode.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'uploader_test.dart' as u;
import 'ownership/support_summary_test.dart' show blocked;
import 'package:safetyreport/community/v3/wire.dart' show v3SourceKey;

final _dataset = 'a' * 64;
const owner = '33333333-3333-4333-8333-333333333333';
Map<String, Object?> control(String revision) => {
  'state': 'allowed',
  'reason': null,
  'inquiry_id': null,
  'revision': revision,
  'blocked_at': null,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CommunityStore store;
  late SharedPreferences prefs;
  late DateTime clock;
  late AccessBinding binding;
  late OwnershipUploadGate ownership;
  late String event;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'v': 1,
        'state': 'active',
        'user_id': owner,
        'login_instance': 'login-1',
        'access_token': 'synthetic',
        'refresh_token': 'synthetic',
        'expires_at': 9999999999,
        'connected_at': '2026-11-08T00:00:00Z',
        'kakao_id': 'synthetic-member',
      }),
    });
    clock = DateTime.now().toUtc();
    store = await u.openStore();
    var ctx = (await store.context())!;
    await store.setContext({
      for (final key in contextFields) key: ctx[key],
      'contributor_fingerprint': await CommunityAuthService.instance
          .sessionFingerprint(),
      'dataset_key': _dataset,
    });
    ctx = (await store.context())!;
    await store.setMeta('db_incarnation', 'fallback-db');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'fallback-db',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': owner,
      'login_instance': 'login-1',
    });
    prefs = await SharedPreferences.getInstance();
    binding = AccessBinding(
      namespace: u.kNs,
      owner: ctx['contributor_fingerprint'] as String,
      memberKey: 'synthetic',
      dataset: _dataset,
      local: await store.localDatasetId(),
      database: 'fallback-db',
      login: 'login-1',
      configuration: 0,
      context: ctx,
    );
    final evidence = AccessEvidence(store, prefs);
    expect(
      await evidence.confirm(
        binding,
        await evidence.begin(),
        clock.subtract(const Duration(hours: 12)),
        current: () async => true,
        uploadVerified: true,
      ),
      true,
    );
    ownership = (await OwnershipUploadGate.forStore(
      store,
      clock: () => clock.subtract(const Duration(minutes: 30)),
    ))!;
    expect(
      await ownership.acceptSnapshot(
        OwnershipSnapshot('3', control('3'), [], []),
      ),
      true,
    );
    await store.setMeta(
      'ingest_status',
      jsonEncode({
        'consent': {
          'state': 'active',
          'grant_id': ctx['consent_grant_id'],
          'policy_version': ctx['policy_version'],
        },
        'ingest': {
          'contracts': [1, 2],
          'raw_policy_version': ctx['policy_version'],
        },
      }),
    );
    final cap = await capture(
      u.adapter('수용'),
      scope: await UploadScope.read(projectNamespace: u.kNs, store: store),
      sourceReportId: 'synthetic-report',
      trigger: 'realtime',
      store: store,
      rawDetailSnapshot: rawSnapshot(
        '{"result":{"C_NO":"synthetic-report"}}',
        '2026-11-08T00:00:00Z',
        'synthetic',
        {},
      ),
    );
    event = cap.eventId!;
    await markPersonalSave(event, true, store: store);
    CommunityUploader.stagingBranchForTest = false;
    CloudAvailability.shared = CloudAvailability(
      store,
      'https://example.supabase.co',
    );
  });
  tearDown(() async {
    CommunityUploader.stagingBranchForTest = null;
    CloudAvailability.shared = null;
    await u.closeStore(store);
  });

  test(
    'ordinary headless checks repair an old false proof and store both new uploads',
    () async {
      final context = binding.context;
      final storedConnection = context['connection_id'] as String;
      const storage = FlutterSecureStorage();
      await storage.write(
        key: 'community_connection_v1',
        value: jsonEncode({
          'v': 1,
          'connection_id': storedConnection,
          'connection_secret': 'synthetic',
          'dataset_key': _dataset,
          'writer_epoch': context['writer_epoch'],
        }),
      );
      final evidence = AccessEvidence(store, prefs);
      expect(
        await evidence.confirm(
          binding,
          await evidence.begin(),
          clock.subtract(const Duration(minutes: 11)),
          current: () async => true,
          uploadVerified: false,
        ),
        isTrue,
      );
      expect(
        AccessEvidence.decode(
          prefs.getString(processingIdentityKey),
        )?['upload_verified'],
        isFalse,
      );
      final config = CommunityAuthConfig.validate(
        url: 'https://example.supabase.co',
        key: 'synthetic',
      );
      final status = {
        'protocol': 1,
        'gate': {'kakao': true},
        'contributor': {'status': 'active'},
        'account': {'fingerprint': binding.owner},
        'official_account': {'dataset_key': _dataset},
        'connection': {
          'status': 'active',
          'bound_to_current_session': true,
          'writer_epoch': context['writer_epoch'],
        },
        'consent': {
          'state': 'active',
          'grant_id': context['consent_grant_id'],
          'policy_version': context['policy_version'],
          'consent_text_sha256': context['consent_text_sha256'],
        },
        'policy': {
          'required_version': context['policy_version'],
          'consent_text_sha256': context['consent_text_sha256'],
        },
        'account_upload': control('3'),
        'ingest': {
          'contracts': [1, 2],
          'raw_policy_version': context['policy_version'],
        },
      };
      final requested = <http.Request>[];
      final account = CommunityAccountClient(
        supabaseUrl: config.supabaseUrl,
        publishableKey: config.publishableKey,
        statusReads: StatusReadCache(now: () => clock),
        client: MockClient((request) async {
          if (request.url.path.endsWith('/community-ingest-v3/ownership-status')) {
            return http.Response(jsonEncode({
              ...ownership_wire.page(rev: '3', account: control('3')),
              'latest_resolution': null,
            }), 200);
          }
          expect(request.url.path, endsWith('/community-account/status'));
          requested.add(request);
          return http.Response(jsonEncode(status), 200);
        }),
      );
      final stored = <String>[];
      final gate = CacheGateCheck(
        store: store,
        background: true,
        now: () => clock,
        readBinding: () async => binding,
      );
      final uploader = CommunityUploader(
        sharing: AllowedSharing(),
        gate: gate,
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: config.supabaseUrl,
        publishableKey: config.publishableKey,
        clientVersion: '2.7.9',
        openStore: () async => store,
        now: () => clock,
        sleep: (_) async {},
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/community-account/status')) {
            return http.Response(jsonEncode(status), 200);
          }
          expect(request.url.path, endsWith('/community-ingest'));
          stored.add(event);
          return http.Response(
            jsonEncode({
              'protocol': 2,
              'request_id': 'synthetic',
              'results': [u.ackFor(event, 'stored')],
            }),
            200,
          );
        }),
      );

      for (var round = 0; round < 2; round++) {
        clock = clock.add(const Duration(seconds: 601));
        if (round == 1) {
          final cap = await capture(
            u.adapter('수용'),
            scope: await UploadScope.read(
              projectNamespace: u.kNs,
              store: store,
            ),
            sourceReportId: 'synthetic-report-2',
            trigger: 'realtime',
            store: store,
            rawDetailSnapshot: rawSnapshot(
              '{"result":{"C_NO":"synthetic-report-2"}}',
              '2026-11-08T00:00:00Z',
              'synthetic',
              {},
            ),
          );
          event = cap.eventId!;
          await markPersonalSave(event, true, store: store);
        }
        expect(
          await refreshGateHeadless(
            store,
            sharing: AllowedSharing(),
            config: config,
            client: account,
            tokens: u.FakeTokens(),
            secureStorage: storage,
            prefs: prefs,
            now: () => clock,
            readBinding: () async => binding,
          ),
          HeadlessGate.ok,
        );
        expect(
          AccessEvidence.decode(
            prefs.getString(processingIdentityKey),
          )?['upload_verified'],
          isTrue,
        );
        expect(await gate.requireFresh(), isTrue);
        final result = await uploader.requestCommunityUpload('recovery');
        expect(result.errorCode, isNull);
        final row = (await store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [event],
        )).single;
        expect(row['ack_status'], 'stored');
      }
      expect(stored.toSet(), hasLength(2));
      expect(requested, hasLength(2));
      for (final request in requested) {
        expect(jsonDecode(request.body)['connection_id'], storedConnection);
        expect(request.headers['cache-control'], 'no-cache, no-store');
        expect(request.followRedirects, isFalse);
      }
    },
  );

  for (final status in [500, 403]) {
    test(
      'status $status: legacy sender holds its queue before submitting a batch',
      () async {
        final gate = CacheGateCheck(
          store: store,
          background: true,
          now: () => clock,
          readBinding: () async => binding,
        );
        var discoveries = 0, ingests = 0;
        final client = MockClient((request) async {
          if (request.url.path.endsWith('/community-account/status')) {
            discoveries++;
            return http.Response(
              jsonEncode({
                'error': {
                  'code': status == 403 ? 'consent_revoked' : 'server_error',
                  'retryable': status == 500,
                },
              }),
              status,
            );
          }
          if (request.url.path.endsWith('/community-ingest')) {
            ingests++;
            final body =
                jsonDecode(
                      utf8.decode(
                        request.headers['content-encoding'] == 'gzip'
                            ? gzip.decode(request.bodyBytes)
                            : request.bodyBytes,
                      ),
                    )
                    as Map;
            expect(body['account_control_revision'], '3');
            return http.Response(
              jsonEncode({
                'protocol': 2,
                'request_id': 'synthetic',
                'results': [u.ackFor(event, 'stored')],
              }),
              200,
            );
          }
          throw StateError('unexpected fixture route');
        });
        final uploader = CommunityUploader(sharing: AllowedSharing(),
          gate: gate,
          tokens: u.FakeTokens(),
          appMode: () async => AppMode.standalone,
          supabaseUrl: 'https://example.supabase.co',
          publishableKey: 'synthetic',
          clientVersion: '2.7.0',
          httpClient: client,
          openStore: () async => store,
          now: () => clock,
          sleep: (_) async {},
        );
        await uploader.requestCommunityUpload('recovery');
        await gate.flush();
        expect(discoveries, greaterThan(0));
        expect(ingests, 0);
        final row = (await store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [event],
        )).single;
        expect(row['ack_status'], isNull);
        expect(await store.db.query('outbox'), isNotEmpty);
        expect(await CloudAvailability.shared!.coolingDown(), false);
        expect(await gate.requireFresh(), false);
        if (status == 500) {
          expect(await hasPendingStatusVerification(store.db), isTrue);
          expect(await store.activeContext(), binding.context);
          expect(await store.meta('access_explicit_denial_v1'), isNull);
          expect(await ownership.signingRevision(), '3');
        } else {
          expect(await store.meta('access_explicit_denial_v1'), 'consent_revoked');
        }
      },
    );
  }

  for (final code in [429, 503, 500]) {
    test('headless HTTP $code preserves writer and blocks other cache senders', () async {
      final previous = prefs.getString(processingIdentityKey);
      final config = CommunityAuthConfig.validate(
        url: 'https://example.supabase.co', key: 'synthetic',
      );
      final stored = const FlutterSecureStorage();
      await stored.write(key: 'community_connection_v1', value: jsonEncode({
        'v': 1, 'connection_id': binding.context['connection_id'],
        'connection_secret': 'fixture',
        'dataset_key': binding.dataset, 'writer_epoch': binding.context['writer_epoch'],
      }));
      var submitted = 0;
      final client = CommunityAccountClient(
        supabaseUrl: config.supabaseUrl, publishableKey: config.publishableKey,
        client: MockClient((request) async {
          submitted++;
          return http.Response('{"error":{"code":"server_error"}}', code,
              headers: {'retry-after': '600'});
        }),
      );
      HeadlessObservation? observed;
      Future<HeadlessGate> check() => refreshGateHeadless(
        store, sharing: AllowedSharing(), config: config, client: client,
        tokens: u.FakeTokens(), prefs: prefs, observe: (value) => observed = value,
      );
      expect(await check(), HeadlessGate.transient);
      expect(submitted, 1);
      expect(observed?.actualHttp, isTrue);
      expect(observed?.httpStatus, code);
      expect(await store.activeContext(), binding.context);
      expect(await store.meta('access_explicit_denial_v1'), isNull);
      expect(prefs.getString(processingIdentityKey), previous);
      final cache = CacheGateCheck(
        store: store, background: true, now: () => clock,
        readBinding: () async => binding,
      );
      expect(await cache.allowStatusFailure(), isFalse);
      expect(await cache.permitsV3(), isFalse);
      if (code != 500) {
        expect(await check(), HeadlessGate.transient);
        expect(submitted, 1);
        expect(observed?.actualHttp, isFalse);
      }
    });
  }

  test('timeout after submission records a hold and preserves scope', () async {
    final config = CommunityAuthConfig.validate(
      url: 'https://example.supabase.co', key: 'synthetic',
    );
    await const FlutterSecureStorage().write(
      key: 'community_connection_v1',
      value: jsonEncode({
        'v': 1, 'connection_id': binding.context['connection_id'],
        'connection_secret': 'fixture', 'dataset_key': binding.dataset,
        'writer_epoch': binding.context['writer_epoch'],
      }),
    );
    final inFlight = Completer<http.Response>();
    final sent = Completer<void>();
    final logs = <String>[];
    final oldSink = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = logs.add;
    addTearDown(() => RuntimeDiagnostics.sink = oldSink);
    Future<http.Response>? actual;
    HeadlessObservation? observed;
    final check = refreshGateHeadless(
      store, sharing: AllowedSharing(), config: config, prefs: prefs,
      tokens: u.FakeTokens(), observe: (value) => observed = value,
      client: CommunityAccountClient(
        supabaseUrl: config.supabaseUrl, publishableKey: config.publishableKey,
        timeout: const Duration(milliseconds: 200),
        onActualRequest: (future) => actual = future,
        client: MockClient((_) {
          sent.complete();
          return inFlight.future;
        }),
      ),
    );
    await sent.future;
    try {
      expect(await check, HeadlessGate.transient);
      expect(observed?.actualHttp, isTrue);
      expect(observed?.httpStatus, isNull);
      expect(logs, contains(contains('"reason":"status_timeout","actual_http":true')));
      expect(await store.activeContext(), binding.context);
      expect(await hasPendingStatusVerification(store.db), isTrue);
    } finally {
      inFlight.complete(http.Response('{}', 200));
      await actual;
    }
  });

  test(
    'pre-submit cloud.admit delay exceeding timeout still logs status_submitted then status_timeout and preserves actual response',
    () async {
      final config = CommunityAuthConfig.validate(
        url: 'https://example.supabase.co',
        key: 'synthetic',
      );
      await const FlutterSecureStorage().write(
        key: 'community_connection_v1',
        value: jsonEncode({
          'v': 1,
          'connection_id': binding.context['connection_id'],
          'connection_secret': 'fixture',
          'dataset_key': binding.dataset,
          'writer_epoch': binding.context['writer_epoch'],
        }),
      );
      final inFlight = Completer<http.Response>();
      final sent = Completer<void>();
      final logs = <String>[];
      final oldSink = RuntimeDiagnostics.sink;
      RuntimeDiagnostics.sink = logs.add;
      addTearDown(() => RuntimeDiagnostics.sink = oldSink);
      Future<http.Response>? actual;
      HeadlessObservation? observed;
      var delayedAdmit = false;
      final check = CloudAvailability.withWriteExecutor(
        <T>(body) async {
          if (!delayedAdmit) {
            delayedAdmit = true;
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
          return store.transaction(body);
        },
        () => refreshGateHeadless(
          store,
          sharing: AllowedSharing(),
          config: config,
          prefs: prefs,
          tokens: u.FakeTokens(),
          observe: (value) => observed = value,
          client: CommunityAccountClient(
            supabaseUrl: config.supabaseUrl,
            publishableKey: config.publishableKey,
            timeout: const Duration(milliseconds: 50),
            onActualRequest: (future) => actual = future,
            client: MockClient((_) {
              sent.complete();
              return inFlight.future;
            }),
          ),
        ),
      );
      try {
        expect(await check, HeadlessGate.transient);
        expect(
          sent.isCompleted,
          isTrue,
          reason: 'HTTP submission must occur before response timeout starts',
        );
        expect(observed?.actualHttp, isTrue);
        expect(observed?.httpStatus, isNull);
        final submittedIndex = logs.indexWhere(
          (line) =>
              line.contains('"reason":"status_submitted","actual_http":true'),
        );
        final statusTimeoutIndex = logs.indexWhere(
          (line) =>
              line.contains('"reason":"status_timeout","actual_http":true'),
        );
        final timeoutIndex = logs.indexWhere(
          (line) => line.contains('"reason":"timeout","actual_http":true'),
        );
        expect(submittedIndex, greaterThanOrEqualTo(0), reason: 'logs=$logs');
        expect(
          statusTimeoutIndex,
          greaterThan(submittedIndex),
          reason: 'logs=$logs',
        );
        expect(
          timeoutIndex,
          greaterThan(statusTimeoutIndex),
          reason: 'logs=$logs',
        );
        expect(await store.activeContext(), binding.context);
        expect(await hasPendingStatusVerification(store.db), isTrue);
        expect(actual, isNotNull);
        inFlight.complete(http.Response('{"ok":true}', 200));
        final actualResponse = await actual!;
        expect(actualResponse.statusCode, 200);
        expect(actualResponse.body, '{"ok":true}');
      } finally {
        if (!inFlight.isCompleted) {
          inFlight.complete(http.Response('{}', 200));
        }
        if (actual != null) {
          await actual;
        }
      }
    },
  );

  test(
    'pre-submit stall times out without waiting forever, logs actual_http:false, blocks zombie HTTP, and releases probe lease',
    () async {
      final unhandled = <Object>[];
      Object? bodyError;
      StackTrace? bodyStack;
      final done = Completer<void>();
      runZonedGuarded(
        () async {
          try {
            final config = CommunityAuthConfig.validate(
              url: 'https://example.supabase.co',
              key: 'synthetic',
            );
            await const FlutterSecureStorage().write(
              key: 'community_connection_v1',
              value: jsonEncode({
                'v': 1,
                'connection_id': binding.context['connection_id'],
                'connection_secret': 'fixture',
                'dataset_key': binding.dataset,
                'writer_epoch': binding.context['writer_epoch'],
              }),
            );
            final logs = <String>[];
            final oldSink = RuntimeDiagnostics.sink;
            RuntimeDiagnostics.sink = logs.add;
            addTearDown(() => RuntimeDiagnostics.sink = oldSink);

            final admitGate = Completer<void>();
            var stalledAdmit = false;
            var httpCalls = 0;
            Future<http.Response>? actual;
            HeadlessObservation? observed;
            try {
              final check = CloudAvailability.withWriteExecutor(
                <T>(body) async {
                  if (!stalledAdmit) {
                    stalledAdmit = true;
                    await admitGate.future;
                  }
                  return store.transaction(body);
                },
                () => refreshGateHeadless(
                  store,
                  sharing: AllowedSharing(),
                  config: config,
                  prefs: prefs,
                  tokens: u.FakeTokens(),
                  observe: (value) => observed = value,
                  client: CommunityAccountClient(
                    supabaseUrl: config.supabaseUrl,
                    publishableKey: config.publishableKey,
                    timeout: const Duration(milliseconds: 200),
                    preSubmitTimeout: const Duration(milliseconds: 50),
                    onActualRequest: (future) => actual = future,
                    client: MockClient((_) async {
                      httpCalls++;
                      return http.Response('{}', 200);
                    }),
                  ),
                ),
              );

              expect(
                await check.timeout(const Duration(seconds: 5)),
                HeadlessGate.transient,
              );
              expect(observed?.actualHttp, isFalse);
              expect(observed?.httpStatus, isNull);
              expect(
                logs,
                contains(
                  contains('"reason":"status_timeout","actual_http":false'),
                ),
                reason: 'logs=$logs',
              );
              expect(
                logs,
                contains(contains('"reason":"timeout","actual_http":false')),
                reason: 'logs=$logs',
              );
              expect(
                logs.where((line) => line.contains('"status_submitted"')),
                isEmpty,
                reason: 'logs=$logs',
              );

              // Release the stalled cloud.admit late: must not issue a zombie HTTP
              // request and must abandon the acquired probe lease immediately.
              admitGate.complete();
              expect(actual, isNotNull);
              await expectLater(actual!, throwsA(isA<TimeoutException>()));
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(
                httpCalls,
                0,
                reason:
                    'late cloud.admit completion must never send zombie HTTP',
              );
              expect(
                logs.where((line) => line.contains('"status_submitted"')),
                isEmpty,
                reason: 'logs=$logs',
              );

              // Immediately run another status check: probe lease must be free
              // (never blocked by status_probe_busy).
              final context = binding.context;
              final okStatus = {
                'protocol': 1,
                'gate': {'kakao': true},
                'contributor': {'status': 'active'},
                'account': {'fingerprint': binding.owner},
                'official_account': {'dataset_key': _dataset},
                'connection': {
                  'status': 'active',
                  'bound_to_current_session': true,
                  'writer_epoch': context['writer_epoch'],
                },
                'consent': {
                  'state': 'active',
                  'grant_id': context['consent_grant_id'],
                  'policy_version': context['policy_version'],
                  'consent_text_sha256': context['consent_text_sha256'],
                },
                'policy': {
                  'required_version': context['policy_version'],
                  'consent_text_sha256': context['consent_text_sha256'],
                },
                'account_upload': control('3'),
                'ingest': {
                  'contracts': [1, 2],
                  'raw_policy_version': context['policy_version'],
                },
              };
              var followUpHttpCalls = 0;
              HeadlessObservation? followUpObserved;
              final followUpLogStart = logs.length;
              final followUp = await refreshGateHeadless(
                store,
                sharing: AllowedSharing(),
                config: config,
                prefs: prefs,
                tokens: u.FakeTokens(),
                now: () => clock,
                readBinding: () async => binding,
                observe: (value) => followUpObserved = value,
                client: CommunityAccountClient(
                  supabaseUrl: config.supabaseUrl,
                  publishableKey: config.publishableKey,
                  client: MockClient((request) async {
                    followUpHttpCalls++;
                    if (request.url.path.endsWith(
                      '/community-ingest-v3/ownership-status',
                    )) {
                      return http.Response(
                        jsonEncode({
                          ...ownership_wire.page(
                            rev: '3',
                            account: control('3'),
                          ),
                          'latest_resolution': null,
                        }),
                        200,
                      );
                    }
                    return http.Response(jsonEncode(okStatus), 200);
                  }),
                ),
              );
              final followUpLogs = logs.sublist(followUpLogStart);
              expect(
                followUp,
                HeadlessGate.ok,
                reason: 'followUpLogs=$followUpLogs',
              );
              expect(followUpHttpCalls, greaterThanOrEqualTo(1));
              expect(followUpObserved?.actualHttp, isTrue);
              expect(
                followUpLogs.where((line) => line.contains('status_probe_busy')),
                isEmpty,
                reason: 'probe lease must have been abandoned: $followUpLogs',
              );
            } finally {
              if (!admitGate.isCompleted) {
                admitGate.complete();
              }
            }
          } catch (error, stack) {
            bodyError = error;
            bodyStack = stack;
          } finally {
            done.complete();
          }
        },
        (error, _) => unhandled.add(error),
      );
      await done.future;
      if (bodyError != null) {
        Error.throwWithStackTrace(bodyError!, bodyStack!);
      }
      expect(unhandled, isEmpty);
    },
  );

  test(
    'twelve-hour access evidence cannot renew the one-hour ownership view',
    () async {
      final expired = (await OwnershipUploadGate.forStore(
        store,
        clock: () => clock.subtract(const Duration(hours: 2)),
      ))!;
      expect(
        await expired.acceptSnapshot(
          OwnershipSnapshot('4', control('4'), [], []),
        ),
        true,
      );
      final gate = CacheGateCheck(
        store: store,
        background: true,
        now: () => clock,
        readBinding: () async => binding,
      );
      var ingests = 0;
      final uploader = CommunityUploader(sharing: AllowedSharing(),
        gate: gate,
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'synthetic',
        clientVersion: '2.7.0',
        openStore: () async => store,
        now: () => clock,
        sleep: (_) async {},
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/community-ingest')) ingests++;
          return http.Response(
            '{"error":{"code":"server_error","retryable":true}}',
            500,
          );
        }),
      );
      await uploader.requestCommunityUpload('recovery');
      expect(ingests, 0);
      expect(
        (await store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [event],
        )).single['ack_status'],
        isNull,
      );
      expect(await store.db.query('outbox'), isNotEmpty);
    },
  );
  for (final kind in ['blocked_control', 'excluded_report']) {
    test('24h fallback preserves existing ownership $kind', () async {
      if (kind == 'blocked_control') {
        await ownership.accept({
          'account_upload': blocked(),
        }, OwnershipControlSource.denial);
      } else {
        await ownership.acceptSnapshot(
          OwnershipSnapshot('4', control('4'), [
            OwnershipExclusion.parse({
              'exclusion_id': '44444444-4444-4444-8444-444444444441',
              'report_ref': {
                'source_system': 'safetyreport',
                'source_report_key': v3SourceKey('synthetic-report'),
                'report_number': 'SPP-202611-00000001',
              },
              'reason': 'operator_excluded',
              'revision': '1',
              'created_at': clock.toIso8601String(),
            }),
          ], []),
        );
      }
      final gate = CacheGateCheck(
        store: store,
        background: true,
        now: () => clock,
        readBinding: () async => binding,
      );
      var ingests = 0;
      final uploader = CommunityUploader(sharing: AllowedSharing(),
        gate: gate,
        tokens: u.FakeTokens(),
        appMode: () async => AppMode.standalone,
        supabaseUrl: 'https://example.supabase.co',
        publishableKey: 'synthetic',
        clientVersion: '2.7.0',
        openStore: () async => store,
        now: () => clock,
        sleep: (_) async {},
        httpClient: MockClient((request) async {
          if (request.url.path.endsWith('/community-ingest')) ingests++;
          return http.Response(
            '{"error":{"code":"server_error","retryable":true}}',
            500,
          );
        }),
      );
      await uploader.requestCommunityUpload('recovery');
      expect(ingests, 0);
      expect(
        (await store.db.query(
          'source_journal',
          where: 'event_id=?',
          whereArgs: [event],
        )).single['ack_status'],
        isNull,
      );
      expect(await store.db.query('outbox'), isNotEmpty);
    });
  }
}
