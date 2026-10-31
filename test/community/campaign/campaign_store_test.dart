// A2-1 store/coordinator state machine tests (stage 1, offline only).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

CampaignRunKey keyOf({String account = 'a1', String local = 'local-1', int generation = 1}) =>
    CampaignRunKey(
      accountId: account,
      datasetKey: 'd' * 64,
      localDatasetId: local,
      generation: generation,
    );

void main() {
  sqfliteFfiInit();

  group('CampaignStore', () {
    late Directory dir;
    late String path;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('campaign_store_');
      path = '${dir.path}/campaign.db';
    });

    tearDown(() async {
      await dir.delete(recursive: true);
    });

    Future<CampaignStore> open() async {
      final db = await databaseFactoryFfi.openDatabase(path);
      final store = CampaignStore(db);
      await store.init();
      return store;
    }

    test('duplicate signal is idempotent, old generation ignored', () async {
      final store = await open();
      final now = DateTime.utc(2026, 10, 31, 12);
      final key = keyOf();
      expect(await store.observeSignal(key, now: now), CampaignSignalOutcome.acceptedNew);
      expect(await store.observeSignal(key, now: now), CampaignSignalOutcome.duplicateIgnored);
      expect(
        await store.observeSignal(keyOf(generation: 1), now: now),
        CampaignSignalOutcome.duplicateIgnored,
      );
      // Newer generation supersedes the old row and carries unmet goals.
      await store.writeCheckpoint(key, {'unmet_marker': true}, now: now);
      final next = keyOf(generation: 2);
      expect(await store.observeSignal(next, now: now), CampaignSignalOutcome.supersededPrevious);
      // A generation never stored but older than the max is stale.
      expect(await store.observeSignal(keyOf(generation: 1), now: now), CampaignSignalOutcome.duplicateIgnored);
      final unseen = CampaignRunKey(accountId: 'fresh', datasetKey: 'd' * 64, localDatasetId: 'fresh-local', generation: 1);
      expect(await store.observeSignal(unseen, now: now), CampaignSignalOutcome.acceptedNew);
      final unseenNext = CampaignRunKey(accountId: 'fresh', datasetKey: 'd' * 64, localDatasetId: 'fresh-local', generation: 3);
      expect(await store.observeSignal(unseenNext, now: now), CampaignSignalOutcome.supersededPrevious);
      final staleGap = CampaignRunKey(accountId: 'fresh', datasetKey: 'd' * 64, localDatasetId: 'fresh-local', generation: 2);
      expect(await store.observeSignal(staleGap, now: now), CampaignSignalOutcome.staleIgnored);
      final old = await store.loadRun(key);
      expect(old!.state, CampaignStates.superseded);
      await store.db.close();
    });

    test('restart keeps durable state (close/reopen)', () async {
      var store = await open();
      final now = DateTime.utc(2026, 10, 31, 12);
      final key = keyOf();
      await store.observeSignal(key, now: now);
      await store.writeCheckpoint(key, {'cursor': 'abc', 'state': CampaignStates.active}, now: now);
      await store.setNextRetry(key, now.add(const Duration(minutes: 15)), now: now);
      await store.db.close();

      store = await open();
      final loaded = await store.loadRun(key);
      expect(loaded, isNotNull);
      expect(loaded!.state, CampaignStates.active);
      expect(loaded.checkpoint['cursor'], 'abc');
      expect(loaded.nextRetryAt, now.add(const Duration(minutes: 15)));
      await store.db.close();
    });

    test('account change isolates runs; soft reset starts a new run', () async {
      final store = await open();
      final now = DateTime.utc(2026, 10, 31, 12);
      await store.observeSignal(keyOf(account: 'a1'), now: now);
      expect(await store.observeSignal(keyOf(account: 'a2'), now: now), CampaignSignalOutcome.acceptedNew);
      final a1 = await store.loadRun(keyOf(account: 'a1'));
      final a2 = await store.loadRun(keyOf(account: 'a2'));
      expect(a1, isNotNull);
      expect(a2, isNotNull);
      expect(a1!.key.stableId, isNot(a2!.key.stableId));
      // Soft reset = new local dataset identity -> separate run row.
      expect(await store.observeSignal(keyOf(local: 'local-2'), now: now), CampaignSignalOutcome.acceptedNew);
      await store.db.close();
    });

    test('writer scope change (dataset_key) isolates runs', () async {
      final store = await open();
      final now = DateTime.utc(2026, 10, 31, 12);
      final first = CampaignRunKey(accountId: 'a1', datasetKey: 'd' * 64, localDatasetId: 'local-1', generation: 1);
      final rotated = CampaignRunKey(accountId: 'a1', datasetKey: 'e' * 64, localDatasetId: 'local-1', generation: 1);
      expect(await store.observeSignal(first, now: now), CampaignSignalOutcome.acceptedNew);
      expect(await store.observeSignal(rotated, now: now), CampaignSignalOutcome.acceptedNew);
      await store.db.close();
    });

    test('7-day lapse never auto-completes; completion needs certificate', () async {
      final store = await open();
      final created = DateTime.utc(2026, 10, 1);
      final now = created.add(const Duration(days: 8));
      final key = keyOf();
      await store.observeSignal(key, now: created);
      expect(CampaignStore.autoCompleteAllowed(created, now), isFalse);
      final loaded = await store.loadRun(key);
      expect(loaded!.state, isNot(CampaignStates.complete));
      await expectLater(
        store.markCompleteCertified(key, certificateId: '', certificateVerified: false, now: now),
        throwsArgumentError,
      );
      await store.markCompleteCertified(
        key,
        certificateId: '11111111-1111-4111-8111-111111111111',
        certificateVerified: true,
        now: now,
      );
      expect((await store.loadRun(key))!.state, CampaignStates.complete);
      await store.db.close();
    });

    test('lease is exclusive; checkpoint cannot complete', () async {
      final store = await open();
      final now = DateTime.utc(2026, 10, 31, 12);
      final key = keyOf();
      await store.observeSignal(key, now: now);
      expect(await store.acquireLease(key, 'owner-a', const Duration(minutes: 5), now: now), isTrue);
      expect(await store.acquireLease(key, 'owner-b', const Duration(minutes: 5), now: now), isFalse);
      // Same owner may renew.
      expect(await store.acquireLease(key, 'owner-a', const Duration(minutes: 5), now: now), isTrue);
      await expectLater(
        store.writeCheckpoint(key, {'state': CampaignStates.complete}, now: now),
        throwsArgumentError,
      );
      await store.db.close();
    });

    test('transaction executor pass-through has no deadlock (real ffi)', () async {
      final store = await open();
      final now = DateTime.utc(2026, 10, 31, 12);
      final key = keyOf();
      await store.transaction((tx) async {
        expect(await store.observeSignal(key, now: now, executor: tx), CampaignSignalOutcome.acceptedNew);
        await store.writeCheckpoint(key, {'cursor': 't1', 'state': CampaignStates.active}, now: now, executor: tx);
        await store.setNextRetry(key, now.add(const Duration(minutes: 5)), now: now, executor: tx);
        expect(await store.acquireLease(key, 'owner-tx', const Duration(minutes: 5), now: now, executor: tx), isTrue);
        final loaded = await store.loadRun(key, tx);
        expect(loaded!.checkpoint['cursor'], 't1');
      }).timeout(const Duration(seconds: 10));
      final loaded = await store.loadRun(key);
      expect(loaded!.leaseOwner, 'owner-tx');
      await store.db.close();
    });
  });

  group('CampaignCoordinator', () {
    late Directory dir;
    late String path;

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('campaign_coord_');
      path = '${dir.path}/campaign.db';
    });

    tearDown(() async {
      await dir.delete(recursive: true);
    });

    Future<(CampaignStore, CampaignCoordinator, RecordingCampaignSideEffects, FakeCampaignRunIdResolver)> setup() async {
      final db = await databaseFactoryFfi.openDatabase(path);
      final store = CampaignStore(db);
      await store.init();
      final effects = RecordingCampaignSideEffects();
      final resolver = FakeCampaignRunIdResolver();
      final coordinator = CampaignCoordinator(store: store, resolver: resolver, sideEffects: effects);
      return (store, coordinator, effects, resolver);
    }

    test('deterministic 0..60min dispersion is stable', () async {
      final key = keyOf();
      final first = campaignStartDelay(key);
      expect(first.inSeconds, greaterThanOrEqualTo(0));
      expect(first.inSeconds, lessThan(3600));
      expect(campaignStartDelay(keyOf()), first);
      expect(campaignStartDelay(keyOf(account: 'other')), isNot(first));
    });

    test('launch/resume/periodic share one path; slice budget fixed; no UI calls', () async {
      final (store, coordinator, effects, resolver) = await setup();
      final created = DateTime.utc(2026, 10, 31, 12);
      final kLaunch = keyOf(account: 'launch');
      resolver.bind(kLaunch, '11111111-1111-4111-8111-111111111111');
      final delay = campaignStartDelay(kLaunch);
      // First signal records the run; start is dispersed into the future.
      final early = await coordinator.onAppEvent(CampaignAppEvent.launch, kLaunch, now: created, owner: 'o1');
      expect(early, isNull);
      expect(effects.total, 0);
      final due = created.add(delay).add(const Duration(seconds: 1));
      final plan = await coordinator.onAppEvent(CampaignAppEvent.launch, kLaunch, now: due, owner: 'o1');
      expect(plan, isNotNull);
      expect(plan!.budget.timeBudget, const Duration(seconds: 30));
      expect(plan.budget.maxRequests, 4);
      expect(effects.total, 0);
      // Resume on the same run while the lease is held by another owner: no plan.
      final held = await coordinator.onAppEvent(CampaignAppEvent.resume, kLaunch, now: due, owner: 'o2');
      expect(held, isNull);
      expect(effects.total, 0);
      // Periodic after lease expiry: owner may renew.
      final after = due.add(const Duration(minutes: 6));
      final renewed = await coordinator.onAppEvent(CampaignAppEvent.periodicCheck, kLaunch, now: after, owner: 'o2');
      expect(renewed, isNotNull);
      expect(effects.total, 0);
      await store.db.close();
    });

    test('status check is separated from consent/10-count gate', () {
      expect(
        CampaignCoordinator.evaluateCampaignStatus(
          const CampaignStatusInput(generation: 2, state: 'open', operation: 'sync', uploadAllowed: 'allowed'),
        ),
        'allowed',
      );
      expect(
        CampaignCoordinator.evaluateCampaignStatus(
          const CampaignStatusInput(generation: 2, state: 'open', operation: 'sync', uploadAllowed: 'denied'),
        ),
        'denied',
      );
      expect(CampaignCoordinator.autoCompleteDue(DateTime.utc(2026, 10, 1), DateTime.utc(2026, 10, 31)), isFalse);
    });
  });
}
