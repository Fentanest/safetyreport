import 'dart:async';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/app_storage_scope.dart'
    show isStagingBuild;
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/campaign_activation.dart';
import 'package:safetyreport/community/campaign/slice/product_slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/ownership/admission.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/services/background_login_check.dart';
import '../../../support/product_unit_harness.dart';
import '../../../support/campaign_sql_fixture.dart';
import 'fake_native.dart';
import '../campaign_lane_test.dart' as data;

class _ProductIo extends SliceProductIo {
  late http.Client client;
  late Map<String, Object?> snapshot;
  int sessions = 0, signs = 0;
  int next = 0;
  @override
  http.Client openClient() => client;
  @override
  Future<auth.AuthSessionIdentity?> identity() async =>
      const auth.AuthSessionIdentity(
        owner: '33333333-3333-4333-8333-333333333333',
        loginInstance: 'A-1',
      );
  @override
  Future<String?> token({String? rejected}) async => 'test';
  @override
  V3Http api(http.Client client, Future<bool> Function() current) => V3Http(
    origin: 'https://registry.invalid',
    publicKey: 'test',
    client: client,
    token: token,
    current: current,
  );
  @override
  Future<RawSnapshotLoad> loadRaw(String id) async =>
      RawSnapshotLoad(RawSnapshotState.ready, snapshot);
  @override
  Future<Uint8List> sign(Uint8List bytes) async {
    expect(core.AuthWriteContext.current, isNull);
    signs++;
    return data.fakeDer();
  }

  @override
  Future<int> sequence(String sessionId) async => ++next;
  @override
  Future<IssuedUploadSession> issue({
    required CommunityStore store,
    required auth.UnitAuthSession unit,
    required CampaignRunKey key,
    required Map<String, Object?> context,
    required http.Client client,
    required V3Http api,
    required Future<bool> Function() current,
  }) async {
    expect(core.AuthWriteContext.current, isNull);
    expect(await current(), isTrue);
    sessions++;
    return data.testSession();
  }
}

class _Status implements CampaignStatusSource {
  _Status(this.h);
  final ProductUnitHarness h;
  Map<String, Object?>? response;
  Future<void> Function()? during;
  int calls = 0;
  @override
  Future<Map<String, Object?>?> read(String connection) async {
    calls++;
    expect(connection, data.liveCtx()['connection_id']);
    expect(core.AuthWriteContext.current, isNull);
    // The real product registration is used, and first status I/O is below a
    // Running native owner. No protocol/directive callback is installed here.
    expect(
      await h.native.count('participant', where: "state='running'"),
      greaterThan(0),
    );
    await during?.call();
    return response;
  }
}

class _Reads implements auth.AuthSessionReader {
  _Reads(this.inner);
  final auth.AuthSessionReader inner;
  int calls = 0;
  @override
  Future<auth.AuthSessionIdentity?> readIdentity() {
    calls++;
    return inner.readIdentity();
  }
}

class _DelayedStatusClient extends http.BaseClient {
  final entered = Completer<void>(),
      closed = Completer<void>(),
      release = Completer<void>();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    entered.complete();
    await release.future;
    return http.StreamedResponse(
      Stream.value(utf8.encode('{}')),
      200,
      request: request,
    );
  }

  @override
  void close() {
    if (!closed.isCompleted) closed.complete();
  }
}

Map<String, Object?> advertised(List<int> contracts) => {
  'consent': {'grant_id': data.liveCtx()['consent_grant_id']},
  'account': {'fingerprint': 'fp1'},
  'connection': {
    'status': 'active',
    'writer_epoch': 7,
    'bound_to_current_session': true,
  },
  'official_account': {'dataset_key': 'a' * 64},
  'ingest': {'contracts': contracts, 'paused': false},
  'capability': {'state': 'available', 'contracts': contracts},
  'campaign': {
    'generation': 1,
    'started_at': '2026-11-01T00:00:00Z',
    'state': 'active',
    'purpose': 'campaign',
  },
  'upload_allowed': {
    'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
  },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProductUnitHarness h;
  late _ProductIo io;
  late _Status source;
  late CampaignRunKey key;
  late List<http.Request> dataRequests;
  String getActivationKey() =>
      'v3_activation:${key.accountId}/${key.datasetKey}';
  setUp(() async {
    h = ProductUnitHarness();
    final lane = await data.openLane();
    key = lane.key;
    dataRequests = lane.requests;
    await h.openBorrowed(
      lane.store.db,
      owner: key.accountId,
      context: data.liveCtx(),
      local: key.localDatasetId,
    );
    h.native.wall = DateTime.now().millisecondsSinceEpoch;
    await h.store.setMeta(
      ownershipUploadKey('dbA', key.accountId),
      jsonEncode({
        'state': 'allowed',
        'reason': null,
        'inquiry_id': null,
        'revision': '0', // fixture: equals the mock own-snapshot control (D95: a snapshot below the known control is not Ready)
        'blocked_at': null,
      }),
    );
    io = _ProductIo()
      ..client = lane.mockClient
      ..snapshot = lane.snapshot;
    source = _Status(h)..response = advertised([3]);
    await h.store.db.update('source_journal', {'personal_save_state': 'saved'});
    final campaign = campaignSqlFixture(h.store.db);
    await campaign.init();
    await campaign.observeSignal(
      key,
      now: DateTime.now().subtract(const Duration(days: 3)),
      binding: {
        'connection_id': data.liveCtx()['connection_id'],
        'consent_grant_id': data.liveCtx()['consent_grant_id'],
        'writer_epoch': 7,
        'contributor_fingerprint': 'fp1',
      },
    );
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.invoker = FakeNative(h.native).invoke;
    core.AuthCommitFenceBindings.sessionTransitions = null;
    core.AuthCommitFenceBindings.businessUnits = null;
    registerM1fAuthProduct(openStore: () async => h.store);
    registerAuthProductConsumers(
      sessionReader: h.auth.reader,
      campaignStatusSource: source,
      campaignIo: io,
    );
  });
  tearDown(() async {
    CampaignSliceWiring.activationPolicy = null;
    CampaignSliceWiring.productIo = null;
    CampaignSliceWiring.invoker = null;
    ConsentCatchup.protocolResolver = null;
    ConsentCatchup.directiveProvider = null;
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
    ConsentCatchup.standaloneAuthEntry = null;
    core.AuthCommitFenceBindings.sessionTransitions = null;
    core.AuthCommitFenceBindings.businessUnits = null;
    core.AuthCommitFenceBindings.productBootstrap = null;
    await h.close();
  });

  test(
    'explicit scheduling disable stays a no-op without removing auth bootstrap',
    () async {
      CampaignSliceWiring.enabled = false;
      final out = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(out, isNull);
      expect(source.calls, 0);
      expect(core.AuthCommitFenceBindings.productBootstrap, isNotNull);
    },
  );
  if (isStagingBuild) {
    test(
      'D24 registered staging keeps v3 with a v2-only advertisement',
      () async {
        source.response = advertised([2]);
        final out = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          'foreground',
        );
        expect(out!.status, SliceStatus.ran, reason: '$out');
        expect(out.trace.where((t) => t.startsWith('run:')), [
          for (final unit in CampaignSliceRunner.order) 'run:$unit',
        ]);
        // D108-1 (INT7-P2-A): same two-slice flow as the default trigger tests.
        // The first slice spends its 4 business requests on status, ACK,
        // receipt and manifest: one session, commit pending, retry scheduled,
        // every native participant ended.
        final first = (await CampaignStore(h.store.db).loadRun(key))!;
        expect(first.checkpoint['commit_acked'], isNot(true));
        expect(first.nextRetryAt, isNotNull);
        expect(io.sessions, 1);
        expect(await h.native.count('participant', where: "state!='ended'"), 0);
        // only the retry gate elapses; the SAME frozen run is resumed
        await h.store.db.update('campaign_runs', {'next_retry_ms': null});
        final second = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          'foreground',
        );
        expect(second!.status, SliceStatus.ran, reason: '$second');
        expect(
          (await CampaignStore(
            h.store.db,
          ).loadRun(key))!.checkpoint['commit_acked'],
          isTrue,
        );
        expect(io.sessions, 2);
        expect(await h.native.count('participant', where: "state!='ended'"), 0);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
    test(
      'D24 unknown staging status never falls through to legacy; local owners remain',
      () async {
        source.response = null;
        final out = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          'foreground',
        );
        expect(out!.status, SliceStatus.ran, reason: '$out');
        expect(out.trace.where((t) => t.startsWith('run:')), [
          'run:U-C.local',
          'run:U-G',
        ]);
        expect(io.sessions, 0);
      },
    );
    return;
  }
  for (final trigger in ['foreground', 'resume', 'periodic']) {
    test(
      'registered product $trigger with v3 reaches all six actual owners',
      () async {
        expect(CampaignSliceWiring.enabled, isFalse);
        expect(CampaignSliceWiring.available, isTrue);
        expect(source.calls, 0);
        final result = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          trigger,
        );
        expect(result!.status, SliceStatus.ran, reason: '$result');
        expect(result.trace.where((v) => v.startsWith('run:')), [
          for (final u in CampaignSliceRunner.order) 'run:$u',
        ]);
        expect(
          source.calls,
          1,
          reason: 'gates/due must not refetch or mint status',
        );
        // D108-1 (int 7): the ownership per-batch status read is one of the
        // slice's maxRequests=4 requests (status, ACK, receipt, manifest), so
        // the commit is resumed by the NEXT slice from the SAME frozen run —
        // the same two-slice flow as product_registry_test's
        // commitAcrossBudgetedSlices. Everything else is asserted as before.
        final first = (await CampaignStore(h.store.db).loadRun(key))!;
        expect(first.checkpoint['commit_acked'], isNot(true));
        expect(first.nextRetryAt, isNotNull);
        expect(await h.store.meta(getActivationKey()), isNotNull);
        expect(io.sessions, 1);
        expect(await h.native.count('participant', where: "state!='ended'"), 0);
        // the retry gate (15 min) elapses; nothing else is touched
        await h.store.db.update('campaign_runs', {'next_retry_ms': null});
        final second = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          trigger,
        );
        expect(second!.status, SliceStatus.ran, reason: '$second');
        expect(
          source.calls,
          2,
          reason: 'one status read per slice; none inside a slice',
        );
        expect(
          (await CampaignStore(
            h.store.db,
          ).loadRun(key))!.checkpoint['commit_acked'],
          isTrue,
        );
        expect(io.sessions, 2);
        expect(await h.native.count('participant', where: "state!='ended'"), 0);
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
  test(
    'registered claimed wake reaches all six via actual dispatcher and retains completion proof',
    () async {
      await h.client.status();
      final reserved = await h.client.enterOrCoalesceDriver('dbA');
      final result = await dispatchCampaignWake({
        'campaignControl': {'handle': reserved.data['handle']},
      }, openStore: () async => h.store);
      expect(result, isA<OwnedTerminal>());
      final participants = await h.native.l.rows('participant');
      expect(
        participants.map((p) => p['unit']),
        containsAll(CampaignSliceRunner.order.skip(1)),
      );
      expect(source.calls, 1);
      // D108-1: one slice issues the first session; the commit slice (second
      // session) is asserted by the trigger tests above.
      expect(io.sessions, 1);
      expect(participants.every((p) => p['state'] == 'ended'), isTrue);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  for (final contracts in [
    <int>[2],
    <int>[],
    <int>[1],
  ]) {
    test(
      'inactive product $contracts is a business no-op and keeps legacy protocol',
      () async {
        source.response = advertised(contracts);
        final result = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          'foreground',
        );
        expect(result!.status, SliceStatus.ran, reason: '$result');
        expect(result.trace.where((v) => v.startsWith('run:')), isEmpty);
        expect(io.sessions, 0);
        expect(await h.store.meta(getActivationKey()), isNull);
        expect(await h.native.count('permit'), 0);
      },
    );
  }
  test(
    'D23 inactive fetch failure stays legacy, active fetch failure is capability_unavailable',
    () async {
      source.response = null;
      final inactive = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(inactive!.status, SliceStatus.ran);
      expect(inactive.trace.where((v) => v.startsWith('run:')), isEmpty);
      await h.store.setMeta(
        getActivationKey(),
        jsonEncode({'contributor_fingerprint': 'fp1'}),
      );
      source.during = () async =>
          throw TimeoutException('synthetic status timeout');
      final active = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'resume',
      );
      expect(active!.status, SliceStatus.waiting);
      expect(active.reason, 'capability_unavailable');
      expect(io.sessions, 0);
      expect(await h.native.count('permit'), 0);
      expect(await h.store.meta(getActivationKey()), isNotNull);
    },
  );
  for (final contracts in [
    <int>[],
    <int>[2],
  ]) {
    test(
      'D23 active $contracts is ingest_stopped with legacy sealed',
      () async {
        await h.store.setMeta(
          getActivationKey(),
          '{"contributor_fingerprint":"fp1"}',
        );
        source.response = advertised(contracts);
        final out = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          'foreground',
        );
        expect(out!.reason, 'ingest_stopped');
        expect(io.sessions, 0);
        expect(
          await h.store.meta(getActivationKey()),
          '{"contributor_fingerprint":"fp1"}',
        );
      },
    );
  }
  test(
    'status binding changes during HTTP cannot be adopted by new captures',
    () async {
      source.during = () => h.store.setContext({
        ...data.liveCtx(),
        'consent_grant_id': 'new-grant',
      });
      final out = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(out!.reason, 'stale_auth');
      expect(io.sessions, 0);
      expect(await h.native.count('permit'), 0);
      expect(await h.store.meta(getActivationKey()), isNull);
    },
  );
  test(
    'server response binding mismatch never grants the stable local subject',
    () async {
      (source.response!['connection'] as Map)['writer_epoch'] = 8;
      final result = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(result!.reason, 'stale_auth');
      expect(await h.native.count('permit'), 0);
      expect(io.sessions, 0);
    },
  );
  test(
    'paused campaign does not become a new N send or prevent existing local owners',
    () async {
      (source.response!['campaign'] as Map)['state'] = 'paused';
      final result = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(result!.status, SliceStatus.ran, reason: '$result');
      expect(result.trace, contains('run:U-G'));
      expect(result.trace, contains('run:U-C.local'));
      expect(io.sessions, 0);
    },
  );
  test(
    'known server ingest pause closes network callers with local owners reachable',
    () async {
      (source.response!['ingest'] as Map)['paused'] = true;
      final result = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(result!.status, SliceStatus.ran, reason: '$result');
      expect(result.trace.where((v) => v.startsWith('run:')), [
        'run:U-C.local',
        'run:U-G',
      ]);
      expect(io.sessions, 0);
    },
  );
  test(
    'real v3 progress seals the scope before later lookup failure and local rotation',
    () async {
      final first = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(first!.status, SliceStatus.ran);
      final seal = await h.store.meta(getActivationKey());
      expect(seal, isNotNull);
      final before = await h.store.db.query('source_journal');
      final sessions = io.sessions;
      await h.store.setMeta('local_dataset_id', 'rotated-local');
      source.response = null;
      final next = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'resume',
      );
      expect(next!.reason, 'capability_unavailable');
      expect(await h.store.meta(getActivationKey()), seal);
      expect(await h.store.db.query('source_journal'), before);
      expect(io.sessions, sessions);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  test(
    'registered inactive standalone dispatch retains the original legacy closures',
    () async {
      source.response = advertised([2]);
      await ConsentCatchup(h.store).schedule(data.liveCtx());
      final calls = <String>[];
      await ConsentCatchup(h.store).dispatch(
        verify: () async {
          calls.add('verify');
          return true;
        },
        manifest: () async {
          calls.add('manifest');
          return true;
        },
        collectAll: () async {
          calls.add('collect');
          return true;
        },
      );
      expect(calls, ['verify', 'manifest', 'collect']);
      expect(await h.store.meta(getActivationKey()), isNull);
    },
  );
  test(
    'status timeout retains the original wire read/native owner until actual completion',
    () async {
      final client = _DelayedStatusClient();
      final reader = _Reads(h.auth.reader);
      final productSource = ProductCampaignStatusSource(
        config: CommunityAuthConfig.validate(
          url: 'https://status.invalid',
          key: 'test',
        ),
        readToken: () async => 'synthetic',
        openClient: () => client,
        timeout: const Duration(milliseconds: 5),
      );
      registerAuthProductConsumers(
        sessionReader: reader,
        campaignStatusSource: productSource,
        campaignIo: io,
      );
      await h.store.setMeta(
        getActivationKey(),
        '{"contributor_fingerprint":"fp1"}',
      );
      var ended = false;
      final actual =
          CampaignSliceWiring.runSliceFromTrigger(h.store, 'foreground').then((
            value,
          ) {
            ended = true;
            return value;
          });
      addTearDown(() async {
        if (!client.release.isCompleted) client.release.complete();
        await actual;
      });
      await client.entered.future;
      await client.closed.future; // logical HTTP timeout has already happened
      // Drain this turn's microtasks. A timeout-only wrapper would already
      // advance into the second subject read, independent of native/DB speed.
      await Future<void>.delayed(Duration.zero);
      expect(reader.calls, 1);
      expect(ended, isFalse);
      expect(
        await h.native.count('participant', where: "state='running'"),
        greaterThan(0),
      );
      expect(await h.native.count('permit'), 0);
      client.release.complete();
      final result = await actual;
      expect(result!.reason, 'capability_unavailable');
      expect(await h.native.count('participant', where: "state!='ended'"), 0);
      expect(io.sessions, 0);
    },
  );
  test(
    'auth/native failure is never downgraded to an inactive legacy decision',
    () async {
      source.during = () async =>
          throw const auth.AuthUnavailable('native_auth_unavailable');
      final result = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(result!.status, SliceStatus.waiting);
      expect(result.reason, 'native_auth_unavailable');
      expect(await h.store.meta(getActivationKey()), isNull);
      expect(await h.native.count('permit'), 0);
      expect(io.sessions, 0);
    },
  );
  test(
    'standalone active lookup failure is a bounded wait with every legacy caller zero',
    () async {
      await h.store.setMeta(
        getActivationKey(),
        '{"contributor_fingerprint":"fp1"}',
      );
      await ConsentCatchup(h.store).schedule(data.liveCtx());
      source.response = null;
      final calls = <String>[];
      final done = await ConsentCatchup(h.store).dispatch(
        verify: () async {
          calls.add('verify');
          return true;
        },
        manifest: () async {
          calls.add('manifest');
          return true;
        },
        collectAll: () async {
          calls.add('collect');
          return true;
        },
      );
      expect(done, isFalse);
      expect(calls, isEmpty);
      expect(source.calls, 1);
      expect(await h.native.count('participant', where: "state!='ended'"), 0);
      expect(await h.native.count('permit'), 0);
    },
  );
  test(
    'standalone coalesced read does not end or adopt the original driver',
    () async {
      await h.client.status();
      final original = await h.client.enterOrCoalesceDriver('dbA');
      final handle = original.data['handle'] as String;
      await ConsentCatchup(h.store).schedule(data.liveCtx());
      var legacy = 0;
      final done = await ConsentCatchup(h.store).dispatch(
        verify: () async => true,
        manifest: () async {
          legacy++;
          return true;
        },
        collectAll: () async {
          legacy++;
          return true;
        },
      );
      expect(done, isFalse);
      expect(legacy, 0);
      expect(source.calls, 0);
      expect(await h.native.pstate(handle), 'reserved');
      expect(await h.native.count('permit'), 0);
    },
  );
  test(
    'concrete status HTTP client preserves server extension and drives registered owners',
    () async {
      var statusCalls = 0;
      final client = MockClient((request) async {
        statusCalls++;
        expect(request.url.path, '/functions/v1/community-account/status');
        expect(
          (jsonDecode(request.body) as Map)['connection_id'],
          data.liveCtx()['connection_id'],
        );
        expect(
          await h.native.count('participant', where: "state='running'"),
          greaterThan(0),
        );
        return http.Response(jsonEncode(advertised([3])), 200);
      });
      registerAuthProductConsumers(
        sessionReader: h.auth.reader,
        campaignIo: io,
        campaignStatusSource: ProductCampaignStatusSource(
          config: CommunityAuthConfig.validate(
            url: 'https://status.invalid',
            key: 'test',
          ),
          readToken: () async => 'synthetic',
          openClient: () => client,
        ),
      );
      final out = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      expect(out!.status, SliceStatus.ran, reason: '$out');
      expect(out.trace.where((v) => v.startsWith('run:')), [
        for (final unit in CampaignSliceRunner.order) 'run:$unit',
      ]);
      expect(statusCalls, 1);
      // D108-1: the commit (second session) belongs to the next slice.
      expect(io.sessions, 1);
      expect(await h.store.meta(getActivationKey()), isNotNull);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  for (final scenario in [
    'ownershipBlocked',
    'statusUnknown',
    'controlInvalid',
  ]) {
    test(
      'ownership $scenario prevents server-mutation entry and records reasons while local units run',
      () async {
        final controlKey = ownershipUploadKey('dbA', key.accountId);
        if (scenario == 'ownershipBlocked') {
          await h.store.setMeta(
            controlKey,
            jsonEncode({
              'state': 'blocked',
              'reason': 'ownership_conflict',
              'inquiry_id': 'OB1-AAAAAAAAAAAAAAAAAAAAAAAAAA',
              'revision': '2',
              'blocked_at': '2026-11-03T00:00:00Z',
            }),
          );
        } else if (scenario == 'statusUnknown') {
          await h.store.db.delete(
            'meta',
            where: 'key=?',
            whereArgs: [controlKey],
          );
        } else {
          await h.store.setMeta(controlKey, '{broken');
        }
        final beforeControl = await h.store.meta(controlKey);
        final beforeRuns = await h.store.db.query('campaign_runs');
        final beforeJournal = await h.store.db.query('source_journal');
        final beforeOutbox = await h.store.db.query('outbox');
        final result = await CampaignSliceWiring.runSliceFromTrigger(
          h.store,
          'foreground',
        );
        expect(result!.status, SliceStatus.ran, reason: '$result');
        for (final name in ['U-N', 'U-R', 'U-C.recv']) {
          expect(result.trace, contains('admission:$name:$scenario'));
          expect(result.trace, isNot(contains('run:$name')));
        }
        expect(result.trace, contains('run:U-M2'));
        expect(result.trace, contains('run:U-C.local'));
        expect(result.trace, contains('run:U-G'));
        final participants = await h.native.l.rows('participant');
        expect(participants.map((p) => p['unit']), isNot(contains('U-N')));
        expect(participants.map((p) => p['unit']), isNot(contains('U-R')));
        expect(participants.map((p) => p['unit']), isNot(contains('U-C.recv')));
        expect(dataRequests, isEmpty);
        expect(io.sessions, 0);
        expect(io.signs, 0);
        expect(
          source.calls,
          1,
          reason: 'independent bounded status read remains admitted',
        );
        expect(await h.store.meta(controlKey), beforeControl);
        expect(await h.store.db.query('campaign_runs'), beforeRuns);
        expect(await h.store.db.query('source_journal'), beforeJournal);
        expect(await h.store.db.query('outbox'), beforeOutbox);
        expect(participants.every((p) => p['state'] == 'ended'), isTrue);
      },
    );
  }
  test(
    'explicit scheduling enable cannot bypass a cached ownership block',
    () async {
      await h.store.setMeta(
        ownershipUploadKey('dbA', key.accountId),
        jsonEncode({
          'state': 'blocked',
          'reason': 'ownership_conflict',
          'inquiry_id': 'OB1-AAAAAAAAAAAAAAAAAAAAAAAAAA',
          'revision': '2',
          'blocked_at': '2026-11-03T00:00:00Z',
        }),
      );
      CampaignSliceWiring.enabled = true;
      final out = await CampaignSliceWiring.runSliceFromTrigger(
        h.store,
        'foreground',
      );
      for (final unit in ['U-N', 'U-R', 'U-C.recv']) {
        expect(out!.trace, contains('admission:$unit:ownershipBlocked'));
        expect(out.trace, isNot(contains('run:$unit')));
      }
      expect(dataRequests, isEmpty);
      expect(io.sessions, 0);
      expect(io.signs, 0);
    },
  );
  test(
    'standalone dispatch uses registered protocol and real tracked read/write entries, legacy caller zero',
    () async {
      var manifest = 0, collect = 0;
      await ConsentCatchup(h.store).schedule(data.liveCtx());
      await ConsentCatchup(h.store).dispatch(
        verify: () async => true,
        manifest: () async {
          manifest++;
          return true;
        },
        collectAll: () async {
          collect++;
          return true;
        },
      );
      expect(source.calls, 1);
      expect(manifest, 0);
      expect(collect, 0);
      expect(await h.store.meta(getActivationKey()), isNotNull);
      expect(await h.native.count('participant', where: "state!='ended'"), 0);
      expect(await h.native.count('permit', where: "state!='closed'"), 0);
    },
  );
}
