// M1f 소비: 공통 인증 세대 계약(§5.3, A20·A21·A25 일부) — permit은 바깥, tx 안 SQL 검증이 안쪽.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';

import '../../catchup/catchup_harness.dart' as m2;
import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  late CH h;
  late m2.Harness mh;
  late FakeNative native;
  late CampaignControlClient c;
  late ControlExecutor ex;
  String? driverParent;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    driverParent = null;
    h = await CH.create(); // 가짜 native 바운드 DB = 'dbA'
    mh = await m2.Harness.create();
    await mh.bindDbUuid('dbA'); // 같은 업무 DB의 정본 UUID
    native = FakeNative(h);
    c = CampaignControlClient(native.invoke, newRequestId: h.req);
    await c.status();
    ex = ControlExecutor(control: c, newRequestId: h.req);
  });
  tearDown(() async {
    await mh.dispose();
    await h.dispose();
  });

  Future<T> inAuthUnit<T>(
    Future<T> Function(AuthTicket, AuthExecutionContext, UnitFence) body, {
    AuthTicket? original,
  }) async {
    final parent = driverParent ??= await startDriver(c, h.req);
    if (OwnershipBroker.engine.active(parent) == null) {
      OwnershipBroker.engine.debugAdoptRunning(
        parent,
        'dbA',
        kind: OpKind.driver,
      );
    }
    return runFixtureAuthUnit(
      client: c,
      executor: ex,
      store: mh.store,
      authority: mh.fence,
      reader: mh.reader,
      parent: parent,
      dbUuid: 'dbA',
      scope: await mh.engine().requestedAuthScope(),
      original: original,
      body: body,
    );
  }

  test(
    'A20 begin Granted → 전환 → enter/tx: tx 안 검증이 거절(rollback), permit은 실제 종료 뒤 Close',
    () async {
      var wrote = false;
      await inAuthUnit<void>((ticket, execution, unit) async {
        await mh.switchAuth('owner-2');
        await expectLater(
          ex.withAuthWrite<void>(
            fence: unit,
            store: mh.store,
            authFence: mh.fence,
            ticket: ticket,
            execution: execution,
            body: (tx, wc) async {
              wrote = true;
              await tx.insert('meta', {'key': 'x', 'value': '1'});
            },
          ),
          throwsA(isA<AuthStale>()),
        );
      });
      expect(wrote, isFalse, reason: 'body 실행 0');
      expect(await mh.store.meta('x'), isNull);
      expect(
        await h.count('permit', where: "state!='closed'"),
        0,
        reason: '거절 뒤에도 actualTxnEnd 수행',
      );
    },
  );

  test(
    'A02/A20 writer 순서: 업무 tx가 먼저 잡으면 commit 뒤에만 T_begin, 이후 옛 ticket 거절',
    () async {
      final inside = Completer<void>(), release = Completer<void>();
      late AuthTicket old;
      final work = inAuthUnit<void>((ticket, execution, unit) async {
        old = ticket;
        await ex.withAuthWrite<void>(
          fence: unit,
          store: mh.store,
          authFence: mh.fence,
          ticket: ticket,
          execution: execution,
          body: (tx, wc) async {
            await tx.insert('meta', {'key': 'work', 'value': 'ok'});
            inside.complete();
            await release.future;
          },
        );
      });
      await inside.future;
      var beginDone = false;
      final begin = mh.authState
          .beginTransition(opId: 'op', kind: 'logout', descriptor: 'd')
          .then((_) => beginDone = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(beginDone, isFalse, reason: 'writer 순서: 업무 tx가 끝나기 전 T_begin 0');
      final stop = await c.acquireStop(ownerId: 'o', ttlMs: 5000);
      final drain = await c.drain(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'o',
        generation: stop.data['generation'] as int,
      );
      expect(drain.code, 'Timeout', reason: '실제 tx 종료 전 Drained 0');
      release.complete();
      await work;
      await begin;
      expect(await mh.store.meta('work'), 'ok', reason: '전환 전 정당한 쓰기는 commit');
      await c.releaseStop(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'o',
        generation: stop.data['generation'] as int,
      );
      await expectLater(
        inAuthUnit<void>((ticket, execution, unit) async {
          await ex.withAuthWrite<void>(
            fence: unit,
            store: mh.store,
            authFence: mh.fence,
            ticket: ticket,
            execution: execution,
            body: (tx, wc) async {},
          );
        }, original: old),
        throwsA(isA<AuthStale>()),
        reason: 'T_begin 뒤 옛 ticket 업무 tx',
      );
    },
  );

  test('A21 tx 동기 예외·실제 settled 뒤에만 Close, action 최대 1회', () async {
    var runs = 0;
    await expectLater(
      inAuthUnit<void>((ticket, execution, unit) async {
        await ex.withAuthWrite<void>(
          fence: unit,
          store: mh.store,
          authFence: mh.fence,
          ticket: ticket,
          execution: execution,
          body: (tx, wc) {
            runs++;
            throw StateError('sync');
          },
        );
      }),
      throwsStateError,
    );
    expect(runs, 1);
    expect(await h.count('permit', where: "state!='closed'"), 0);
  });

  test(
    'slice 입구: 전환 중이면 입장 0(typed 대기), 정상이면 유닛 ctx에 같은 ticket이 전달된다',
    () async {
      final seen = <AuthTicket?>[];
      final unit = ClosureUnit(
        name: 'U-M2',
        runFn: (ctx, f, ch) async {
          seen.add(ctx.auth);
          return const UnitRunResult(UnitResultKind.progress);
        },
        dueFn: (_) async => const OwnerDue.noWake(),
      );
      CampaignSliceRunner runner() => CampaignSliceRunner(
        client: c,
        units: [unit],
        dbUuid: () async => 'dbA',
        wallMs: () => h.wall,
        newId: h.req,
        authFence: mh.fence,
        sessionReader: mh.reader,
      );
      final ok = await runner().runSlice('foreground');
      expect(ok.status, SliceStatus.ran);
      expect(seen.single!.ownerId, m2.owner);
      // 전환 시작(T_begin만): 입장하지 않는다
      await mh.authState.beginTransition(
        opId: 'o2',
        kind: 'logout',
        descriptor: 'd',
      );
      final blocked = await runner().runSlice('foreground');
      expect(blocked.status, SliceStatus.waiting);
      expect(blocked.reason, 'auth_fence_unavailable');
    expect((await mh.authState.readSnapshot(mh.store.db))!.phase, AuthPhase.transitioning);
      expect(seen.length, 1, reason: '유닛 실행 0');
      expect(
        await h.count('participant', where: "state!='ended'"),
        0,
        reason: '입장(driver) 0',
      );
    },
  );

  test('공통 서비스 미공급(제품 기본): slice는 auth_fence_unavailable로 쓰기 전에 대기', () async {
    final r = await CampaignSliceRunner(
      client: c,
      units: [
        ClosureUnit(
          name: 'U-M2',
          runFn: (ctx, f, ch) async =>
              const UnitRunResult(UnitResultKind.progress),
          dueFn: (_) async => const OwnerDue.noWake(),
        ),
      ],
      dbUuid: () async => 'dbA',
      wallMs: () => h.wall,
      newId: h.req,
      authFence: const UnavailableAuthFence(),
      sessionReader: const UnavailableAuthSessionReader(),
    ).runSlice('foreground');
    expect(r.status, SliceStatus.waiting);
    expect(r.reason, 'auth_fence_unavailable');
  });

  test(
    'M2Unit(실제 엔진) + withWrite + 인증 전환: 전환 뒤 쓰기 0, 슬라이스는 StopOrLostScope로 종료',
    () async {
      await mh.schedule();
      for (var i = 0; i < 4; i++) {
        await mh.journal('r-$i', i + 1, grant: 'g0');
      }
      var switched = false;
      final unit = M2Unit(
        engine: mh.engine(
          tuning: const CatchupTuning(batchSize: 1, maxBatches: 10),
          hook: (s) async {
            if (s == 'X2' && !switched) {
              switched = true;
              await mh.switchAuth('owner-2');
            }
          },
        ),
        protocol: () async => CatchupProtocol.v3,
        directive: () async => m2.directive(),
        verify: () async => true,
      );
      final r = await CampaignSliceRunner(
        client: c,
        units: [unit],
        dbUuid: () async => 'dbA',
        wallMs: () => h.wall,
        newId: h.req,
        authFence: mh.fence,
        sessionReader: mh.reader,
      ).runSlice('foreground');
      expect(r.status, SliceStatus.ran);
      expect(r.trace, contains('stop:U-M2'));
      expect(
        await mh.rows(
          "SELECT 1 FROM source_journal WHERE consent_grant_id='g1'",
        ),
        hasLength(1),
        reason: '첫 batch만',
      );
      expect(await h.count('permit', where: "state!='closed'"), 0);
    },
  );
}
