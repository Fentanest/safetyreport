import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/background_login_check.dart';
import '../../support/product_unit_harness.dart';
import '../campaign/control/control_harness.dart';
import '../campaign/control/fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final records = <Map<String, Object?>>[];
  const worker = MethodChannel('com.fentanest.mysafetyreport/community_work');
  const secret = '123e4567-e89b-42d3-a456-426614174000';
  setUp(() {
    OwnershipBroker.resetEngineForTest();
    records.clear();
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = (line) => records.add(
      (jsonDecode(line.substring('SR_U2 '.length)) as Map)
          .cast<String, Object?>(),
    );
  });
  tearDown(() {
    RuntimeDiagnostics.enabled = true;
    RuntimeDiagnostics.sink = null;
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.invoker = null;
    core.AuthCommitFenceBindings.productBootstrap = null;
    core.AuthCommitFenceBindings.sessionTransitions = null;
    core.AuthCommitFenceBindings.businessUnits = null;
    ConsentCatchup.authFenceFactory = null;
    ConsentCatchup.authSessionReader = null;
    ConsentCatchup.standaloneAuthEntry = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(worker, null);
  });
  List<Map<String, Object?>> channelRecords() =>
      records.where((r) => r['event'] == 'channel').toList();
  Map<String, Object?> ready() => {
    'code': 'Ready',
    'grant': false,
    'replayed': false,
    'health': 'Ready',
    'boundDbUuid': secret,
    'ledgerEpoch': 'ledger-canary',
    'processEpoch': 'process-canary',
    'engineId': 'engine-canary',
    'lastRecovery': {'participants': 7, 'permits': 3, 'barriers': 1},
  };

  test(
    'client status exposes native lastRecovery observation with masked identity',
    () async {
      final c = CampaignControlClient(
        (_, _) async => ready(),
        newRequestId: () => secret,
      );
      final r = await c.status();
      expect(r.code, 'Ready');
      final rows = channelRecords();
      expect(rows.map((r) => r['stage']), ['call', 'reply']);
      expect(rows.first['call'], rows.last['call']);
      final snapshot = records.singleWhere((r) => r['event'] == 'nativeState');
      expect(snapshot['participants'], 7);
      expect(snapshot['permits'], 3);
      expect(snapshot['barriers'], 1);
      expect(snapshot['db_ref'], matches(r'^h:[0-9a-f]{16}$'));
      expect(jsonEncode(records), isNot(contains(secret)));
      expect(jsonEncode(records), isNot(contains('ledger-canary')));
    },
  );

  test(
    'concurrent channel calls have distinct IDs; reply order is observed not assumed',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final c = CampaignControlClient((method, _) async {
        if (method == 'status') {
          entered.complete();
          await release.future;
        }
        return ready();
      }, newRequestId: () => secret);
      final a = c.status();
      await entered.future.timeout(const Duration(seconds: 10));
      try {
        await c.processIncarnation();
      } finally {
        release.complete();
      }
      await a;
      final rows = channelRecords();
      expect(rows.map((r) => '${r['method']}.${r['stage']}'), [
        'status.call',
        'processIncarnation.call',
        'processIncarnation.reply',
        'status.reply',
      ]);
      expect(rows[0]['call'], rows[3]['call']);
      expect(rows[1]['call'], rows[2]['call']);
      expect(rows[0]['call'], isNot(rows[1]['call']));
    },
  );

  for (final code in [
    'Invalid',
    'Unsupported',
    'UnsupportedProcess',
    'Unavailable',
    'Fault',
    'StorageWait',
    'Stale',
    'Foreign',
    'InvalidTransition',
    'CapacityWait',
    secret,
  ]) {
    test(
      'channel failure $code preserves typed error; never prints message/details',
      () async {
        final c = CampaignControlClient(
          (_, _) async => throw PlatformException(
            code: code,
            message: 'token-canary /data/user/0/secret',
            details: secret,
          ),
          newRequestId: () => secret,
        );
        await expectLater(
          c.processIncarnation(),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', code)),
        );
        expect(channelRecords().map((r) => r['stage']), ['call', 'error']);
        expect(records.last['code'], code == secret ? 'other' : code);
        expect(records.last['error'], 'platform');
        expect(jsonEncode(records), isNot(contains(secret)));
        expect(jsonEncode(records), isNot(contains('token-canary')));
        expect(jsonEncode(records), isNot(contains('/data/')));
      },
    );
  }

  test(
    'bootstrap reports local UUID only after actual I/O; accepted result is separate',
    () async {
      final h = await CH.createUnbound();
      addTearDown(h.dispose);
      final c = CampaignControlClient(
        FakeNative(h).invoke,
        newRequestId: h.req,
      );
      final entered = Completer<void>(), release = Completer<void>();
      final future = CampaignSliceRunner(
        client: c,
        units: const [],
        dbUuid: () async => secret,
        wallMs: () => h.wall,
        newId: h.req,
        bootstrapDb: () async {
          entered.complete();
          await release.future;
          return secret;
        },
      ).runBootstrap();
      await entered.future.timeout(const Duration(seconds: 10));
      try {
        expect(records.where((r) => r['code'] == 'db_local_verified'), isEmpty);
        expect(records.where((r) => r['code'] == 'BootstrapReady'), isEmpty);
      } finally {
        release.complete();
      }
      expect((await future).reason, 'BootstrapReady');
      expect(
        records.where((r) => r['event'] == 'bootstrap').map((r) => r['code']),
        [null, 'db_local_verified', 'Ready', 'BootstrapReady'],
      );
      expect(jsonEncode(records), isNot(contains(secret)));
    },
  );

  Future<ProductUnitHarness> product() async {
    final h = ProductUnitHarness();
    await h.open(
      owner: secret,
      context: {
        'contributor_fingerprint': 'fp',
        'dataset_key': 'dataset',
        'connection_id': 'connection',
        'consent_grant_id': 'grant',
        'writer_epoch': 1,
      },
    );
    addTearDown(h.close);
    return h;
  }

  CampaignSliceRunner runner(ProductUnitHarness h, List<SliceUnit> units) =>
      CampaignSliceRunner(
        client: h.client,
        units: units,
        dbUuid: () async => 'dbA',
        localDbUuid: () => h.store.meta('db_incarnation'),
        authFence: h.auth.authority,
        sessionReader: h.auth.reader,
        wallMs: () => h.native.wall,
        newId: h.native.req,
      );
  ClosureUnit unit(
    ProductUnitHarness h,
    String name, {
    bool gate = true,
    UnitResultKind kind = UnitResultKind.progress,
    Future<void>? child,
    Completer<void>? bodyEntered,
  }) => ClosureUnit(
    name: name,
    gateFn: (_) async => gate,
    dueFn: (_) async => const OwnerDue.noWake(),
    runFn: (ctx, _, children) async {
      await ctx.writeRunner!<bool>((tx, wc) async {
        await UnitAuthSession.current!.requireInTx(tx, wc);
        await tx.insert('probe', {'k': name, 'v': '1'});
        return true;
      });
      if (child != null) children.add(child);
      bodyEntered?.complete();
      return UnitRunResult(kind);
    },
  );

  for (final mode in ['enabled', 'disabled', 'throwing-sink']) {
    test(
      'six actual core writers and End/outcome behavior is unchanged: $mode',
      () async {
        final h = await product();
        RuntimeDiagnostics.enabled = mode != 'disabled';
        if (mode == 'throwing-sink') {
          RuntimeDiagnostics.sink = (_) => throw StateError('log full');
        }
        final result = await runner(h, [
          for (var i = 0; i < CampaignSliceRunner.order.length; i++)
            unit(
              h,
              CampaignSliceRunner.order[i],
              kind: UnitResultKind.values[i % UnitResultKind.values.length],
            ),
        ]).runSlice('diagnostic-test');
        expect(result.status, SliceStatus.ran);
        expect(
          await h.auth.base.keys,
          unorderedEquals(CampaignSliceRunner.order),
        );
        expect(await h.native.count('permit', where: "state!='closed'"), 0);
        expect(await h.native.count('participant', where: "state!='ended'"), 0);
        if (mode == 'enabled') {
          for (final name in CampaignSliceRunner.order) {
            final rows = records
                .where((r) => r['event'] == 'unit' && r['unit'] == name)
                .toList();
            expect(rows.map((r) => r['stage']), [
              'entered',
              'bodyStart',
              'bodyResult',
              'ended',
            ]);
            final index = CampaignSliceRunner.order.indexOf(name);
            expect(
              rows.last['code'],
              UnitResultKind.values[index % UnitResultKind.values.length].name,
            );
            expect(rows.map((r) => r['parent_ref']).toSet(), hasLength(1));
            expect(rows.map((r) => r['handle_ref']).toSet(), hasLength(1));
            final handle = rows.first['handle_ref'];
            final closed = records.indexWhere(
              (r) =>
                  r['event'] == 'owner' &&
                  r['stage'] == 'ended' &&
                  r['handle_ref'] == handle,
            );
            expect(closed, greaterThanOrEqualTo(0));
            expect(records.indexOf(rows.last), greaterThan(closed));
          }
          expect(
            records
                .where((r) => r['event'] == 'unit')
                .map((r) => r['parent_ref'])
                .toSet(),
            hasLength(1),
          );
          expect(jsonEncode(records), isNot(contains(secret)));
        } else {
          expect(records, isEmpty);
        }
      },
    );
  }

  test('gate Skip is distinct from body execution and actual End', () async {
    final h = await product();
    expect(
      (await runner(h, [unit(h, 'U-N', gate: false)]).runSlice('skip')).status,
      SliceStatus.ran,
    );
    final rows = records.where((r) => r['event'] == 'unit').toList();
    expect(rows.map((r) => r['stage']), ['entered', 'skipped', 'ended']);
    expect(rows[1]['code'], 'gate_closed');
    expect(await h.auth.base.keys, isEmpty);
  });

  test(
    'body result is not actual End while an original child remains open',
    () async {
      final h = await product();
      final entered = Completer<void>(), release = Completer<void>();
      final future = runner(h, [
        unit(h, 'U-M2', child: release.future, bodyEntered: entered),
      ]).runSlice('join');
      await entered.future.timeout(const Duration(seconds: 10));
      try {
        expect(
          records.where((r) => r['event'] == 'unit' && r['stage'] == 'ended'),
          isEmpty,
        );
        expect(
          await h.native.count(
            'participant',
            where: "unit='U-M2' AND state='running'",
          ),
          1,
        );
      } finally {
        release.complete();
      }
      expect((await future).status, SliceStatus.ran);
      expect(
        records.where((r) => r['event'] == 'unit' && r['stage'] == 'ended'),
        hasLength(1),
      );
    },
  );

  test(
    'uncertain native End is pending, never a false ended marker; original cleanup can confirm',
    () async {
      final h = await product();
      final native = FakeNative(h.native);
      var failEnd = true;
      h.client = CampaignControlClient((method, args) async {
        if (method == 'end' && failEnd) {
          throw PlatformException(code: 'StorageWait', message: secret);
        }
        return native.invoke(method, args);
      }, newRequestId: h.native.req);
      try {
        final result = await runner(h, [
          unit(h, 'U-M2'),
        ]).runSlice('pending-end');
        expect(result.reason, 'cleanup_pending');
        final entered = records.singleWhere(
          (r) => r['event'] == 'unit' && r['stage'] == 'entered',
        );
        final handle = entered['handle_ref'];
        expect(
          records.where(
            (r) =>
                r['event'] == 'owner' &&
                r['stage'] == 'cleanupPending' &&
                r['handle_ref'] == handle,
          ),
          isNotEmpty,
        );
        expect(
          records.where(
            (r) => r['stage'] == 'ended' && r['handle_ref'] == handle,
          ),
          isEmpty,
        );
        expect(OwnershipBroker.engine.pendingCleanups, isNotEmpty);
      } finally {
        failEnd = false;
        await OwnershipBroker.engine.retryPendingCleanups();
        await OwnershipBroker.engine.retryPendingCleanups();
      }
      expect(OwnershipBroker.engine.pendingCleanups, isEmpty);
      expect(
        records.where((r) => r['event'] == 'owner' && r['stage'] == 'ended'),
        isNotEmpty,
      );
      expect(await h.native.count('participant', where: "state!='ended'"), 0);
    },
  );

  test(
    'actual Worker ready/control evaluation/finish order uses two channel labels',
    () async {
      final h = await CH.create();
      addTearDown(h.dispose);
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = FakeNative(h).invoke;
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(worker, (call) async {
            methods.add(call.method);
            if (call.method == 'ready') {
              return {'task': communityCampaignWakeTaskName};
            }
            return null;
          });
      await runFixedCommunityBackground(); // legacy evaluation branch: no DB or unit body.
      expect(methods, ['ready', 'finish']);
      final rows = channelRecords();
      expect(rows.first['channel'], 'community_work');
      expect(rows.first['method'], 'ready');
      expect(rows.last['channel'], 'community_work');
      expect(rows.last['method'], 'finish');
      expect(rows.last['stage'], 'reply');
      expect(
        rows.any(
          (r) =>
              r['channel'] == 'campaign_control_v1' &&
              r['method'] == 'requestEvaluation',
        ),
        isTrue,
      );
      expect(rows.where((r) => r['method'] == 'ready').map((r) => r['stage']), [
        'call',
        'reply',
      ]);
      expect(
        rows.where((r) => r['method'] == 'finish').map((r) => r['stage']),
        ['call', 'reply'],
      );
    },
  );

  test(
    'Worker ready failure keeps no-finish behavior and logs only safe code',
    () async {
      final methods = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(worker, (call) async {
            methods.add(call.method);
            throw PlatformException(code: 'Unavailable', message: secret);
          });
      await runFixedCommunityBackground();
      expect(methods, ['ready']);
      expect(records.map((r) => r['stage']), ['call', 'error']);
      expect(records.last['code'], 'Unavailable');
      expect(jsonEncode(records), isNot(contains(secret)));
    },
  );

  test(
    'bootstrap finish StorageWait keeps original acknowledgement semantics',
    () async {
      final broker = OwnershipBroker.engine;
      final session = broker.bindWorkerSession(WorkerMode.bootstrap)!
        ..bootstrapEmptyScope = true;
      final proof = broker.completionProof(session)!;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(worker, (_) async {
            throw PlatformException(code: 'StorageWait', message: secret);
          });
      await sendWorkerFinish(worker, session, OwnedTerminal('deferred', proof));
      expect(session.finishPhase, WorkerFinishPhase.finished);
      expect(records.map((r) => r['stage']), ['call', 'error']);
      expect(records.last['code'], 'StorageWait');
    },
  );
}
