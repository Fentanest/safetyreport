// Descriptor/gate isolation through real prepared product/core writers.
// Approved owner entrypoints are exercised separately in product_registry_test.
import '../../../support/algorithm_sql_runner.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import '../../../support/product_unit_harness.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_unit_registry.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'control_harness.dart';
import '../reconcile_gc_r4_fixture.dart' as gc_fixture;
import '../../m1d_m1e_test_support.dart' as combined;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CH nativeStore;
  late CommunityStore store;
  late CampaignControlClient client;
  final reached = <String>[];
  final dueCalls = <String>[];
  var pauseReads = 0;
  late ProductUnitHarness product;
  setUp(() async {
    reached.clear();
    dueCalls.clear();
    pauseReads = 0;
    product = ProductUnitHarness();
    await product.open(
      owner: 'descriptor-owner',
      context: {
        'dataset_key': 'd' * 64,
        'contributor_fingerprint': 'fp',
        'connection_id': 'connection',
        'consent_grant_id': 'grant',
        'writer_epoch': 1,
      },
    );
    nativeStore = product.native;
    store = product.store;
    client = product.client;
    await store.db.execute(
      'CREATE TABLE unit_reach(name TEXT PRIMARY KEY, handle TEXT NOT NULL)',
    );
  });
  tearDown(() => product.close());
  SliceUnit unit(String name) => ClosureUnit(
    name: name,
    runFn: (context, fence, children) async {
      // This assertion precedes the fixture's first business read/write.
      expect(await nativeStore.pstate(fence.handle), 'running');
      reached.add(name);
      await context.authSession!.write<void>((tx, wc) async {
        await tx.insert('unit_reach', {'name': name, 'handle': fence.handle});
      });
      return const UnitRunResult(UnitResultKind.progress);
    },
    dueFn: (_) async {
      dueCalls.add(name);
      return const OwnerDue.noWake();
    },
  );
  SliceUnitRegistry registry() => SliceUnitRegistry(
    normal: unit('U-N'),
    reconcile: unit('U-R'),
    received: unit('U-C.recv'),
    local: unit('U-C.local'),
    gc: unit('U-G'),
    isUploadPaused: () async {
      pauseReads++;
      return await store.meta('fixture_upload_pause') == '1';
    },
  );
  Future<SliceResult> run(SliceUnitRegistry registry, {bool network = true}) =>
      CampaignSliceRunner(
        client: client,
        units: [NetworkGatedUnit(unit('U-M2')), ...registry.units()],
        dbUuid: () async => 'dbA',
        authFence: product.auth.authority,
        sessionReader: product.auth.reader,
        wallMs: () => nativeStore.wall,
        newId: nativeStore.req,
        networkAllowed: () async => network,
      ).runSlice('registry-scaffold');

  test(
    'registration performs no I/O; actual store observes six ordered Running units',
    () async {
      final registered = registry();
      final entries = registered.units();
      expect(entries.map((u) => u.name), SliceUnitRegistry.names);
      expect(pauseReads, 0);
      expect(reached, isEmpty);
      expect(await store.db.query('unit_reach'), isEmpty);
      expect((await run(registered)).status, SliceStatus.ran);
      expect(reached, CampaignSliceRunner.order);
      expect(await store.db.query('unit_reach'), hasLength(6));
      expect(await nativeStore.count('permit', where: "state='closed'"), 6);
      expect(
        await nativeStore.count('participant', where: "state!='ended'"),
        0,
      );
    },
  );
  test(
    'D54 paused U-R body/due are zero; other unit store writes progress',
    () async {
      await store.setMeta('fixture_upload_pause', '1');
      expect((await run(registry())).status, SliceStatus.ran);
      expect(reached, CampaignSliceRunner.order.where((u) => u != 'U-R'));
      expect(dueCalls, isNot(contains('U-R')));
      expect(
        await store.db.query('unit_reach', where: 'name=?', whereArgs: ['U-R']),
        isEmpty,
      );
      expect(await store.db.query('unit_reach'), hasLength(5));
    },
  );
  test(
    'network closure blocks N/R/recv; actual local and GC fixture writes remain reachable',
    () async {
      expect((await run(registry(), network: false)).status, SliceStatus.ran);
      expect(reached, ['U-C.local', 'U-G']);
      expect(await store.db.query('unit_reach'), hasLength(2));
      expect(dueCalls, isNot(contains('U-R')));
    },
  );
  test('stop before admission prevents every fixture business write', () async {
    await client.status();
    await client.acquireStop(ownerId: 'stopper', ttlMs: 5000);
    expect((await run(registry())).status, SliceStatus.waiting);
    expect(reached, isEmpty);
    expect(await store.db.query('unit_reach'), isEmpty);
  });
  test('registry rejects misnamed owner units before any I/O', () {
    expect(
      () => SliceUnitRegistry(
        normal: unit('wrong'),
        reconcile: unit('U-R'),
        received: unit('U-C.recv'),
        local: unit('U-C.local'),
        gc: unit('U-G'),
        isUploadPaused: () async => false,
      ),
      throwsArgumentError,
    );
    expect(reached, isEmpty);
  });

  test(
    'D7 missing disposition retains an otherwise collectible real qack/qbatch',
    () async {
      final x = combined.CombinedScene();
      await x.open();
      try {
        await x.prepare();
        await x.reopen();
        final before = await x.payloads();
        final guard = gc_fixture.AuthorizedGuard(x.scope);
        final noGate = ReconcileGc(
          writeRunner: algorithmSqlRunner((x.source.h.store).db),
          store: x.source.h.store,
          executionGuard: guard,
          clock: () => x.source.now,
          challengePolicy: GcChallengePolicy.requireDisposition,
        );
        final withheld = await noGate.gcStep(
          budgetTime: const Duration(minutes: 1),
        );
        expect(withheld.deleted, 0);
        expect(withheld.decisions.any((d) => d.rule == 'D7'), isTrue);
        final configured = SliceUnitRegistry.collector(
          writeRunner: algorithmSqlRunner((x.source.h.store).db),
          store: x.source.h.store,
          guard: guard,
          clock: () => x.source.now,
        );
        expect(
          configured.challengePolicy,
          GcChallengePolicy.requireDisposition,
        );
        expect(configured.chdispGate, isNotNull);
        final missing = await configured.gcStep(
          budgetTime: const Duration(minutes: 1),
        );
        expect(missing.deleted, 0);
        expect(missing.decisions.any((d) => d.rule == 'D7'), isTrue);
        expect(await x.payloads(), before);
      } finally {
        await x.close();
      }
    },
  );
  test(
    'configured D7 gate admits a genuine bound disposition after original GC proof/reopen',
    () async {
      final x = combined.CombinedScene();
      await x.open();
      try {
        await x.putRaw(
          'qack:${combined.eventId}',
          combined.encode({'protocol': 3, 'challenge': null}),
        );
        await x.record();
        await x.prepare();
        await x.reopen();
        final configured = SliceUnitRegistry.collector(
          writeRunner: algorithmSqlRunner((x.source.h.store).db),
          store: x.source.h.store,
          guard: gc_fixture.AuthorizedGuard(x.scope),
          clock: () => x.source.now,
        );
        final result = await configured.gcStep(
          budgetTime: const Duration(minutes: 1),
        );
        expect(result.deleted, 1);
        expect(result.decisions.any((d) => d.rule == 'D9'), isTrue);
        expect(await x.state.read('qevidence:${combined.eventId}'), isNotNull);
        expect(await x.state.read('qbatch:${combined.eventId}'), isNull);
      } finally {
        await x.close();
      }
    },
  );
}
