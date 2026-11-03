import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart' as auth;
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/campaign/slice/product_slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_unit_registry.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/campaign/slice/slice_auth_services.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/upload_pause.dart';
import 'dart:convert';
import '../../../support/product_unit_harness.dart';
import '../../../support/campaign_sql_fixture.dart';
import '../campaign_lane_test.dart' as data;

class _Io extends SliceProductIo {
  late http.Client client;
  late Map<String, Object?> snapshot;
  late List<http.Request> requests;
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Actual core+SQLite and native lifecycle, six prepared contexts per slice.
  // No HTTP/SQL body or assertions are skipped to meet a wall-clock budget.
  tearDown(() {
    ConsentCatchup.protocolResolver = null;
    ConsentCatchup.directiveProvider = null;
    uninstallQuarantineQuotaAdmission();
  });
  Future<({ProductUnitHarness h, _Io io, CampaignRunKey key})> setup() async {
    final h = ProductUnitHarness();
    final lane = await data.openLane(
      intercept: (_) async {
        expect(core.AuthWriteContext.current, isNull);
        expect(await h.native.count('permit', where: "state='inUse'"), 0);
        return null;
      },
    );
    await h.openBorrowed(
      lane.store.db,
      owner: lane.key.accountId,
      context: data.liveCtx(),
      local: lane.key.localDatasetId,
    );
    addTearDown(h.close);
    h.native.wall = DateTime.now().millisecondsSinceEpoch;
    await lane.store.db.update('source_journal', {
      'personal_save_state': 'saved',
    });
    final campaign = campaignSqlFixture(lane.store.db);
    await campaign.init();
    await campaign.observeSignal(
      lane.key,
      now: DateTime.now().subtract(const Duration(days: 3)),
      binding: {
        'connection_id': data.liveCtx()['connection_id'],
        'consent_grant_id': data.liveCtx()['consent_grant_id'],
        'writer_epoch': 7,
        'contributor_fingerprint': 'fp1',
      },
    );
    final io = _Io()
      ..client = lane.mockClient
      ..snapshot = lane.snapshot
      ..requests = lane.requests;
    ConsentCatchup.protocolResolver = (_) async => CatchupProtocol.v3;
    ConsentCatchup.directiveProvider = (_) async => CatchupDirective(
      key: lane.key,
      status: const CampaignStatusInput(
        generation: 1,
        state: 'pending',
        operation: 'collect',
        uploadAllowed: 'allowed',
      ),
      advertisement: const {
        'ingest': {
          'contracts': [3],
        },
      },
    );
    return (h: h, io: io, key: lane.key);
  }

  Future<SliceResult> slice(
    ProductUnitHarness h,
    List<SliceUnit> units, {
    bool network = true,
  }) => CampaignSliceRunner(
    client: h.client,
    units: units,
    dbUuid: () async => 'dbA',
    localDbUuid: () => h.store.meta('db_incarnation'),
    authFence: h.auth.authority,
    sessionReader: h.auth.reader,
    wallMs: () => h.native.wall,
    newId: h.native.req,
    networkAllowed: () async => network,
  ).runSlice('D71-real-registry');

  // D77 adds one authenticated status read before the raw batch. Keep the
  // product maxRequests=4: ACK+receipt+manifest consume this slice; commit is
  // resumed in the next slice from the SAME frozen identity/evidence.
  Future<SliceResult> commitAcrossBudgetedSlices(
    ProductUnitHarness h,
    _Io io,
    CampaignRunKey key,
    List<SliceUnit> units,
  ) async {
    final requestStart = io.requests.length;
    final first = await slice(h, units);
    expect(first.status, SliceStatus.ran);
    final partial = (await CampaignStore(h.store.db).loadRun(key))!;
    expect(partial.checkpoint['commit_acked'], isNot(true));
    expect(partial.checkpoint['next_page'], partial.checkpoint['total_pages']);
    final fixed = Map<String, Object?>.from(partial.checkpoint);
    final evidence = await h.store.db.rawQuery(
      "SELECT scope,key,value FROM v3_client_state WHERE key LIKE 'ack:%' OR key LIKE 'receipt:%' ORDER BY scope,key",
    );
    expect(
      evidence.where((r) => (r['key'] as String).startsWith('ack:')),
      hasLength(1),
    );
    expect(
      evidence.where((r) => (r['key'] as String).startsWith('receipt:')),
      hasLength(1),
    );
    final firstHttp = io.requests.sublist(requestStart);
    // D88 R2-P2-A: 4 budgeted + 1 uncounted ownership-status read.
    expect(firstHttp.length, lessThanOrEqualTo(5));
    expect(
      firstHttp.where((r) => r.url.path.endsWith('/community-ingest-v3')),
      hasLength(1),
    );
    expect(
      firstHttp.where((r) => r.url.path.endsWith('/receipts')),
      hasLength(1),
    );
    expect(
      firstHttp.where((r) => r.url.path.endsWith('/campaign/manifest')),
      hasLength(1),
    );
    expect(
      firstHttp.where((r) => r.url.path.endsWith('/campaign/manifest/commit')),
      isEmpty,
    );
    expect(
      (await h.native.l.rows(
        'participant',
      )).every((p) => p['state'] == 'ended'),
      isTrue,
    );
    expect(
      (await h.native.l.rows('permit')).every((p) => p['state'] == 'closed'),
      isTrue,
    );
    expect(partial.nextRetryAt, isNotNull);
    h.native.wall = partial.nextRetryAt!.millisecondsSinceEpoch + 1;
    final secondStart = io.requests.length;
    final second = await slice(h, units);
    expect(second.status, SliceStatus.ran);
    final complete = (await CampaignStore(h.store.db).loadRun(key))!;
    expect(complete.checkpoint['commit_acked'], isTrue);
    for (final key in [
      'run_id',
      'manifest_version',
      'manifest_sha256',
      'page_shas',
      'page_request_ids',
      'commit_request_id',
      'reserved_sequences',
    ]) {
      expect(
        complete.checkpoint[key],
        fixed[key],
        reason: 'frozen $key survives the slice boundary',
      );
    }
    expect(
      await h.store.db.rawQuery(
        "SELECT scope,key,value FROM v3_client_state WHERE key LIKE 'ack:%' OR key LIKE 'receipt:%' ORDER BY scope,key",
      ),
      evidence,
    );
    final secondHttp = io.requests.sublist(secondStart);
    expect(secondHttp.length, lessThanOrEqualTo(5));
    expect(
      secondHttp.where((r) => r.url.path.endsWith('/community-ingest-v3')),
      isEmpty,
    );
    expect(secondHttp.where((r) => r.url.path.endsWith('/receipts')), isEmpty);
    expect(
      secondHttp.where((r) => r.url.path.endsWith('/campaign/manifest')),
      isEmpty,
    );
    final commits = secondHttp
        .where((r) => r.url.path.endsWith('/campaign/manifest/commit'))
        .toList();
    expect(
      commits,
      hasLength(1),
      reason: 'one commit effect, no raw/receipt/manifest replay',
    );
    final body = data.decodeBody(commits.single);
    expect(body['request_id'], fixed['commit_request_id']);
    expect(body['run_id'], fixed['run_id']);
    expect(body['manifest_version'], fixed['manifest_version']);
    expect(body['manifest_sha256'], fixed['manifest_sha256']);
    expect(body['sequence'], (fixed['reserved_sequences'] as List).last);
    return second;
  }

  test(
    'defaultUnits registers all six without I/O; actual slice reaches every owner SQL writer in order',
    () async {
      final x = await setup();
      final h = x.h;
      final services = SliceAuthServices(
        store: h.store,
        dbUuid: 'dbA',
        authority: h.auth.authority,
        sessionReader: h.auth.reader,
      );
      final defaults = CampaignSliceWiring.defaultUnits(
        h.store,
        authServices: services,
      );
      expect(defaults.map((e) => e.name), CampaignSliceRunner.order);
      expect(await h.native.count('permit'), 0);
      expect(x.io.sessions, 0);
      final units = [
        defaults.first,
        ...SliceUnitRegistry.product(h.store, io: x.io).units(),
      ];
      final result = await commitAcrossBudgetedSlices(h, x.io, x.key, units);
      expect(result.status, SliceStatus.ran, reason: '$result');
      final participants = await h.native.l.rows('participant');
      final byHandle = {for (final p in participants) p['handle']: p['unit']};
      final permits = await h.native.l.rows('permit');
      final writers = permits.map((p) => byHandle[p['holder_handle']]).toSet();
      expect(writers, containsAll(SliceUnitRegistry.names));
      expect(permits.every((p) => p['state'] == 'closed'), isTrue);
      expect(participants.every((p) => p['state'] == 'ended'), isTrue);
      final row = (await CampaignStore(h.store.db).loadRun(x.key))!;
      expect(row.checkpoint['commit_acked'], isTrue);
      expect(row.leaseOwner, isNull);
      expect(
        x.io.sessions,
        3,
        reason: 'two budgeted U-N slices and U-R only after committed manifest',
      );
      expect(await h.store.db.query('campaign_reconcile_rec'), isNotEmpty);
      final started = result.trace.where((v) => v.startsWith('run:')).toList();
      expect(started, [
        for (final name in CampaignSliceRunner.order) 'run:$name',
      ]);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'D54 pause blocks U-R caller/session/sign/SQL even with a committed run',
    () async {
      final x = await setup();
      final h = x.h;
      final product = SliceUnitRegistry.product(h.store, io: x.io).units();
      final sent = await commitAcrossBudgetedSlices(h, x.io, x.key, [
        product.first,
      ]);
      expect(sent.status, SliceStatus.ran);
      expect(
        (await CampaignStore(
          h.store.db,
        ).loadRun(x.key))!.checkpoint['commit_acked'],
        isTrue,
      );
      x.io.sessions = 0;
      x.io.signs = 0;
      await h.store.setMeta(UploadPause.metaKey, jsonEncode({'paused': true}));
      final entries = SliceUnitRegistry.product(h.store, io: x.io).units();
      final result = await slice(
        h,
        entries.where((u) => u.name != 'U-N').toList(),
      );
      expect(result.status, SliceStatus.ran, reason: '$result');
      expect(x.io.sessions, 0);
      expect(x.io.signs, 0);
      final participants = await h.native.l.rows('participant');
      final r = participants.singleWhere((p) => p['unit'] == 'U-R');
      final permits = await h.native.l.rows('permit');
      expect(permits.where((p) => p['holder_handle'] == r['handle']), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'network gate skips N/R/recv but actual local recovery and GC SQL remain reachable',
    () async {
      final x = await setup();
      final h = x.h;
      final result = await slice(
        h,
        SliceUnitRegistry.product(h.store, io: x.io).units(),
        network: false,
      );
      expect(result.status, SliceStatus.ran, reason: '$result');
      expect(x.io.sessions, 0);
      expect(x.io.signs, 0);
      final participants = await h.native.l.rows('participant');
      final byHandle = {for (final p in participants) p['handle']: p['unit']};
      final permits = await h.native.l.rows('permit');
      expect(permits.map((p) => byHandle[p['holder_handle']]).toSet(), {
        'U-C.local',
        'U-G',
      });
    },
  );
}
