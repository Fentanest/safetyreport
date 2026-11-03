import 'dart:async';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/campaign/reconcile_lane.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/slice/unit_scope_fence.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import '../../support/product_unit_harness.dart';
import 'reconcile_test_support.dart' as data;

class _Api implements V3Api {
  _Api(this.transport, this.h);
  final data.FakeTransport transport;
  final ProductUnitHarness h;
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  }) async {
    expect(core.AuthWriteContext.current, isNull);
    expect(await h.native.count('permit', where: "state='inUse'"), 0);
    return transport.postReconcile(body);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProductUnitHarness h;
  late data.Harness scene;
  late core.AuthWriteContext? checkedContext;
  setUp(() async {
    h = ProductUnitHarness();
    await h.open(
      owner: data.accountId,
      context: {
        'contributor_fingerprint': 'fp',
        'dataset_key': 'd' * 64,
        'connection_id': data.bindConn,
        'consent_grant_id': data.bindGrant,
        'writer_epoch': 1,
      },
    );
    data.testLocalId = await h.store.localDatasetId();
    scene = data.Harness.fromDb(h.native.dir, h.store.db);
    await scene.initTables();
    final fix = await scene.start();
    scene.transport.handler = (_) async => scene.accountComplete(
      fix,
      device: scene.deviceComplete(fix, [data.item(1), data.item(2)]),
    );
    await h.store.acquireLease(
      'upload',
      'campaign:${data.owner}',
      const Duration(days: 30),
    );
    checkedContext = null;
  });
  tearDown(() async {
    data.testLocalId = 'local-1';
    await h.close();
  });
  Future<StepResult> step() => h.run<StepResult>('U-R', (session, fence) async {
    final scope = session.ticket.scope;
    final snapshot = UploadRunSnapshot(
      runId: data.runId,
      owner: session.ticket.ownerId,
      datasetKey: scope['dataset'] as String,
      localDatasetId: scope['local'] as String,
      campaignGeneration: 1,
      connectionId: scope['connection'],
      consentGrantId: scope['grant'],
      writerEpoch: scope['epoch'],
      contributorFingerprint: scope['fingerprint'],
    );
    final binding = unitReconcileScope(
      session: session,
      snapshot: snapshot,
      key: data.keyOf(),
      leaseToken: data.owner,
      clock: () => scene.clock,
    );
    return runReconcileStep(
      store: h.store,
      writeRunner: session.write,
      key: data.keyOf(),
      expectedAttemptSeq: 1,
      leaseToken: data.owner,
      runId: data.runId,
      uploadPause: false,
      sessionFactory: () async {
        expect(core.AuthWriteContext.current, isNull);
        return IssuedUploadSession.fromJson({
          'protocol': 3,
          'purpose': 'upload',
          ...data.sessionScope,
          'account_id': data.accountId,
          'policy_version': 'test',
          'issued_at': data.t0.toIso8601String(),
          'renew_after': data.t0
              .add(const Duration(minutes: 50))
              .toIso8601String(),
          'expires_at': data.t0.add(const Duration(hours: 1)).toIso8601String(),
          'upload_scope': {
            'account_id': data.accountId,
            'dataset_key': 'd' * 64,
            ...data.sessionScope,
            'policy_version': 'test',
          },
        });
      },
      sign: (bytes) async {
        expect(core.AuthWriteContext.current, isNull);
        return Uint8List.fromList(data.fakeDer(bytes));
      },
      scopeFence: (tx, wc) async {
        expect(identical(tx, wc.executor), isTrue);
        checkedContext = wc;
        return binding(tx, wc);
      },
      current: () async =>
          (await h.client.heartbeat(fence.handle)).code == 'Running',
      guard: UnitDomainGuard(session, fence),
      api: _Api(scene.transport, h),
      sequenceAllocator: () async => ++scene.seq,
    );
  });
  test(
    'real product writer reaches K write-ahead/sent/settlement with original snapshot/lease/attempt',
    () async {
      final out = await step();
      expect(out, isA<StepSettled>());
      expect(checkedContext, isNotNull);
      expect(scene.transport.calls, 1);
      final permits = await h.native.l.rows('permit');
      expect(permits, isNotEmpty);
      expect(
        permits.every(
          (p) => p['holder_handle'] == h.unitHandle && p['state'] == 'closed',
        ),
        isTrue,
      );
      expect(await h.native.count('participant', where: "state!='ended'"), 0);
    },
  );
  test(
    'stop after HTTP sent keeps canonical K and rejects all settlement/backoff SQL',
    () async {
      final called = Completer<void>(), release = Completer<void>();
      final original = scene.transport.handler!;
      scene.transport.handler = (body) async {
        called.complete();
        await release.future;
        return original(body);
      };
      final work = step();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      });
      await called.future;
      final before = await h.store.db.query(
        'campaign_reconcile_rec',
        orderBy: 'rec_key',
      );
      await h.client.revoke(h.unitHandle!);
      expect(await h.native.pstate(h.driverHandle!), 'running');
      release.complete();
      expect(await work, isA<StepFenced>());
      expect(
        await h.store.db.query('campaign_reconcile_rec', orderBy: 'rec_key'),
        before,
      );
      expect(await h.native.count('permit', where: "state!='closed'"), 0);
    },
  );
}
