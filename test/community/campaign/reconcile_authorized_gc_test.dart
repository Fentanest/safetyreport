import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/reconcile_gc.dart';
import 'package:safetyreport/community/campaign/slice/slice_unit_registry.dart';
import 'package:safetyreport/community/campaign/slice/unit_scope_fence.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import '../../support/product_unit_harness.dart';
import 'reconcile_gc_r4_fixture.dart' as fixture;
import 'reconcile_test_support.dart' as data;

class _AfterAudit extends UnitDomainGuard {
  _AfterAudit(super.session, super.fence, this.scope);
  final String scope;
  @override
  Future<bool> valid(DatabaseExecutor tx) async {
    if (!await super.valid(tx)) return false;
    return (await tx.query(
      'v3_client_state',
      where: 'scope=? AND key=?',
      whereArgs: [scope, 'qevidence:${fixture.k}'],
    )).isEmpty;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late fixture.Scene source;
  late ProductUnitHarness h;
  setUp(() async {
    source = fixture.Scene();
    await source.open();
    h = ProductUnitHarness();
    await h.openBorrowed(
      source.h.db,
      owner: data.accountId,
      local: fixture.localId,
      context: {
        'contributor_fingerprint': 'fp',
        'dataset_key': 'd' * 64,
        'connection_id': data.bindConn,
        'consent_grant_id': data.bindGrant,
        'writer_epoch': 1,
      },
    );
    await source.state.write('qack:${fixture.k}', {
      'protocol': 3,
      'challenge': null,
    });
    await h.run<void>('U-C.local', (session, fence) async {
      await session.write<void>((tx, wc) async {
        final state = await authorizedV3State(
          tx: tx,
          writeContext: wc,
          ticket: session.ticket,
          scope: source.scope,
        );
        await V3ChallengeJoin(
          owner: data.accountId,
          liveContext: (ex) => h.store.activeContext(ex),
        ).recordQuarantined(
          state,
          fixture.k,
          (await state.read('qack:${fixture.k}'))!,
        );
      });
    });
  });
  tearDown(() async {
    await h.close();
    await source.close();
  });
  Future<GcResult> step({bool reopen = false, bool postDeny = false}) =>
      h.run<GcResult>('U-G', (session, fence) async {
        final gc = SliceUnitRegistry.collector(
          store: CampaignStore(h.store.db, writeRunner: session.write),
          writeRunner: session.write,
          guard: postDeny
              ? _AfterAudit(session, fence, source.scope)
              : UnitDomainGuard(session, fence),
          clock: () => source.now,
        );
        await gc.initialize();
        if (reopen) await gc.recordReopen();
        return gc.gcStep(budgetTime: const Duration(minutes: 1));
      });
  Future<void> realReopen() async {
    await source.h.reopen();
    h.rebindBorrowed(source.h.db);
  }

  test(
    'actual GC writer preserves original resolution, 14 days and real reopen, then D7 permits D9',
    () async {
      final first = await step(reopen: true);
      expect(first.recorded, 1);
      expect(first.deleted, 0);
      final pin = await source.rawValue('gcres:${fixture.k}');
      source.now = source.now.add(const Duration(days: 15));
      expect(
        (await step()).deleted,
        0,
        reason: 'a new unit is not a database reopen',
      );
      await realReopen();
      final last = await step(reopen: true);
      expect(last.deleted, 1);
      expect(await source.rawValue('gcres:${fixture.k}'), pin);
      expect(await source.state.read('qbatch:${fixture.k}'), isNull);
      expect(await source.state.read('qevidence:${fixture.k}'), isNotNull);
      final permits = await h.native.l.rows(
        'permit',
        where: 'holder_handle=?',
        args: [h.unitHandle],
      );
      expect(permits, isNotEmpty);
      expect(permits.every((p) => p['state'] == 'closed'), isTrue);
    },
  );
  test(
    'post-audit guard denial rolls back audit and both raw copies under the same writer',
    () async {
      await step(reopen: true);
      source.now = source.now.add(const Duration(days: 15));
      await realReopen();
      // Record this actual open before installing the audit-triggered guard.
      await h.run<void>('U-G', (session, fence) async {
        final gc = SliceUnitRegistry.collector(
          store: CampaignStore(h.store.db, writeRunner: session.write),
          writeRunner: session.write,
          guard: UnitDomainGuard(session, fence),
          clock: () => source.now,
        );
        await gc.recordReopen();
      });
      final q = await source.rawValue('qbatch:${fixture.k}'),
          ack = await source.rawValue('qack:${fixture.k}');
      final result = await step(postDeny: true);
      expect(result.deleted, 0);
      expect(result.decisions.any((d) => d.rule == 'D10'), isTrue);
      expect(await source.rawValue('qbatch:${fixture.k}'), q);
      expect(await source.rawValue('qack:${fixture.k}'), ack);
      expect(await source.state.read('qevidence:${fixture.k}'), isNull);
    },
  );
  test(
    'native writer preflight latency cannot starve the first GC event',
    () async {
      await h.run('U-G', (session, fence) async {
        final gc = SliceUnitRegistry.collector(
          store: CampaignStore(h.store.db, writeRunner: session.write),
          writeRunner: <T>(action) async {
            await Future<void>.delayed(const Duration(milliseconds: 150));
            return session.write<T>(action);
          },
          guard: UnitDomainGuard(session, fence),
          clock: () => source.now,
        );
        await gc.initialize();
        await gc.recordReopen(); // first actual opened connection, once
        final out = await gc.gcStep(); // original 100ms/20-event product budget
        expect(out.recorded, 1);
        expect(out.deleted, 0);
      });
      expect(await h.native.count('permit', where: "state!='closed'"), 0);
    },
  );

  test(
    'Fenced child cannot write schema/cursor/quota/reopen even with a Running driver',
    () async {
      final started = Completer<void>(), release = Completer<void>();
      final before = await source.h.db.query(
        'campaign_reconcile_rec',
        orderBy: 'rec_key',
      );
      final work = h.run<void>('U-G', (session, fence) async {
        final gc = SliceUnitRegistry.collector(
          store: CampaignStore(h.store.db, writeRunner: session.write),
          writeRunner: session.write,
          guard: UnitDomainGuard(session, fence),
          clock: () => source.now,
        );
        started.complete();
        await release.future;
        await gc.initialize();
        await gc.recordReopen();
        await gc.gcStep();
      });
      final rejected = expectLater(
        work,
        throwsA(
          isA<core.AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'write_not_granted',
          ),
        ),
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      });
      await started.future;
      await h.client.revoke(h.unitHandle!);
      expect(await h.native.pstate(h.driverHandle!), 'running');
      release.complete();
      await rejected;
      expect(
        await source.h.db.query('campaign_reconcile_rec', orderBy: 'rec_key'),
        before,
      );
    },
  );
}
