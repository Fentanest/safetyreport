import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import '../../catchup/catchup_harness.dart' as m2;
import 'control_harness.dart';
import 'fake_native.dart';

class _Tickets implements AuthFencePort {
  _Tickets(this.inner);
  final AuthFencePort inner;
  final captured = <AuthTicket>[];
  final checked = <AuthTicket>[];
  Future<void> Function()? afterCapture;
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final ticket = await inner.captureTicket(reader, execution: execution, scope: scope);
    captured.add(ticket);
    await afterCapture?.call();
    return ticket;
  }

  @override
  Future<void> checkInTx(DatabaseExecutor tx, AuthTicket ticket, AuthWriteContext wc) {
    checked.add(ticket);
    return inner.checkInTx(tx, ticket, wc);
  }

  @override
  Future<T> withAuthWrite<T>({required AuthTicket ticket,
    required AuthExecutionContext execution, required AuthSqlAction<T> action}) =>
      inner.withAuthWrite(ticket: ticket, execution: execution, action: action);
}

class _BeforeGate extends M2Unit {
  _BeforeGate(
    this.before, {
    required super.engine,
    required super.protocol,
    required super.directive,
    required super.verify,
  });
  final Future<void> Function() before;
  @override
  Future<bool> gateAllows(SliceContext c) async {
    await before();
    return super.gateAllows(c);
  }
}

void main() {
  late CH nativeStore;
  late m2.Harness store;
  late FakeNative native;
  late _Tickets tickets;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    nativeStore = await CH.create();
    store = await m2.Harness.create();
    await store.bindDbUuid('dbA');
    await store.schedule();
    await store.journal('old', 1, grant: 'g0');
    native = FakeNative(nativeStore);
    tickets = _Tickets(store.fence);
  });
  tearDown(() async {
    await store.dispose();
    await nativeStore.dispose();
  });
  CampaignSliceRunner runner(
    List<SliceUnit> units, {
    ControlInvoker? invoker,
  }) => CampaignSliceRunner(
    client: CampaignControlClient(
      invoker ?? native.invoke,
      newRequestId: nativeStore.req,
    ),
    units: units,
    dbUuid: () async => 'dbA',
    wallMs: () => nativeStore.wall,
    newId: nativeStore.req,
    authFence: tickets,
    sessionReader: store.reader,
  );
  M2Unit unit() => M2Unit(
    engine: store.engine(fenceOverride: tickets),
    protocol: () async => CatchupProtocol.v3,
    directive: () async => m2.directive(),
    verify: () async => true,
  );

  test(
    'M2 pins all six requested keys once; SQL init/lease/release and RetryPlan reuse original object',
    () async {
      var retried = false;
      AuthTicket? otherBody, otherDue;
      final other = ClosureUnit(
        name: 'U-N',
        runFn: (c, _, _) async {
          otherBody = c.auth;
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (c) async {
          otherDue = c.auth;
          return const OwnerDue.noWake();
        },
      );
      final m2unit = unit();
      final result = await runner(
        [UploadPauseGate(NetworkGatedUnit(m2unit), () async => false), other],
        invoker: (m, a) async {
          if (m == 'finishDriverWithPlan' && !retried) {
            retried = true;
            return {'code': 'RetryPlan', 'grant': false};
          }
          return native.invoke(m, a);
        },
      ).runSlice('foreground');
      expect(result.status, SliceStatus.ran);
      expect(retried, isTrue);
      expect(
        tickets.captured,
        hasLength(2),
        reason:
            'one ticket per unit before execution, no G4/RetryPlan recapture',
      );
      final pinned = tickets.captured.first;
      expect(pinned.scope, {
        'fingerprint': 'fp1',
        'dataset': m2.dataset,
        'local': 'local-1',
        'connection': 'c1',
        'epoch': 7,
        'grant': 'g1',
      });
      expect(tickets.checked, isNotEmpty);
      expect(
        tickets.checked.every((t) => identical(t, pinned)),
        isTrue,
        reason: 'M2 cleanup cannot strip or reconstruct the ticket',
      );
      expect(identical(otherBody, tickets.captured[1]), isTrue);
      expect(identical(otherDue, otherBody), isTrue);
      expect(await store.rows('SELECT 1 FROM leases'), isEmpty);
      expect(
        await store.rows(
          "SELECT 1 FROM source_journal WHERE consent_grant_id='g1'",
        ),
        hasLength(1),
      );
      expect(await nativeStore.count('permit', where: "state!='closed'"), 0);
    },
  );

  test(
    'scope change after slice pin is rejected by final M2 G4 without recapture or writes',
    () async {
      final m2unit = _BeforeGate(
        () => store.store.setMeta('local_dataset_id', 'local-2'),
        engine: store.engine(fenceOverride: tickets),
        protocol: () async => CatchupProtocol.v3,
        directive: () async => m2.directive(),
        verify: () async => true,
      );
      final result = await runner([m2unit]).runSlice('foreground');
      expect(result.trace, contains('stop:U-M2'));
      expect(m2unit.last!.reason, 'stale_auth');
      expect(tickets.captured, hasLength(1));
      expect(tickets.captured.single.scope['local'], 'local-1');
      expect(
        tickets.checked,
        isEmpty,
        reason: 'G4 rejects before schema init/lease or stage SQL',
      );
      expect(await store.rows('SELECT 1 FROM leases'), isEmpty);
      expect(
        await store.rows(
          "SELECT 1 FROM source_journal WHERE consent_grant_id='g1'",
        ),
        isEmpty,
      );
    },
  );

  test(
    'generation changes between unit captures stop the slice before any body',
    () async {
      var bodies = 0;
      tickets.afterCapture = () async {
        if (tickets.captured.length == 1) {
          await store.switchAuth(m2.owner, login: 'new-login');
        }
      };
      final m2unit = unit();
      final other = ClosureUnit(
        name: 'U-N',
        runFn: (c, _, _) async {
          bodies++;
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (_) async => const OwnerDue.noWake(),
      );
      final result = await runner([m2unit, other]).runSlice('foreground');
      expect(result.status, SliceStatus.waiting);
      expect(result.reason, 'stale_auth');
      expect(m2unit.last, isNull);
      expect(bodies, 0);
      expect(tickets.captured, hasLength(2));
      expect(
        tickets.captured.first.authGeneration,
        lessThan(tickets.captured.last.authGeneration),
      );
      expect(
        await nativeStore.count('participant', where: "state!='ended'"),
        0,
      );
    },
  );
}
