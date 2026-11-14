// R4-P2-A 종료 응답 code별 처리 — 원 시험 slice_r2_test.dart R4/r5(기준 커밋)의
// 유지 요구를 유지 public API만으로 단언한다. 차량이던 slice runner rig 대신
// 이 파일 안의 최소 도우미(ledger 직접 기동 + scripted native 대역)를 쓴다.
// control_harness.dart는 제어 장치 Dart 담당의 편집 대상이라 고치지 않는다.
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_ledger.dart';
import 'package:safetyreport/community/campaign/control/control_ports.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// control_harness.dart의 CH 중 이 시험에 필요한 최소분만.
/// ledger 기동·UUID 발급·행 계수·상태 조회. slice runner·catchup에는 기대지 않는다.
class _H {
  _H(this.dir) : path = '${dir.path}/control.db';
  final Directory dir;
  final String path;
  int _reqn = 0;
  late CampaignControlLedger l;

  String req() =>
      '00000000-0000-4000-8000-${(_reqn++).toRadixString(16).padLeft(12, '0')}';

  static Future<_H> create() async {
    sqfliteFfiInit();
    final h = _H(await Directory.systemTemp.createTemp('m1f_close_'));
    var idn = 0;
    h.l = await CampaignControlLedger.boot(
      path: h.path,
      factory: databaseFactoryFfi,
      lock: _FakeLock(),
      env: ControlEnv(
        monoMs: () => 1000,
        wallMs: () => 1000000,
        newId: () =>
            '10000000-0000-4000-8000-${(idn++).toRadixString(16).padLeft(12, '0')}',
      ),
    );
    await h.l.observeDbUuid(h.req(), 'dbA');
    return h;
  }

  Future<void> dispose() async {
    await l.close();
    await dir.delete(recursive: true);
  }

  Future<String> pstate(String handle) async {
    final r = await l.rows(
      'participant',
      where: 'handle=?',
      args: [handle],
    );
    return r.isEmpty ? '' : '${r.single['state']}';
  }

  Future<int> count(String table, {String? where}) async =>
      (await l.rows(table, where: where)).length;
}

class _FakeLock implements ProcessLifeLock {
  @override
  Future<bool> tryAcquire() async => true;
}

/// FakeNative.invoke 중 R4·R5 시험이 쓰는 부분집합. orchestrator 지시대로
/// control_harness·fake_native는 고치지 않고, ledger 호출 모양은 원본과 같게 둔다.
class _Native {
  _Native(this.h);
  final _H h;

  Map<Object?, Object?> _ok(
    String code, {
    bool grant = false,
    bool replay = false,
    Map<String, Object?> extra = const {},
  }) => {'code': code, 'grant': grant && !replay, 'replayed': replay, ...extra};

  Never _err(String code, [String? m]) =>
      throw PlatformException(code: code, message: m);

  Map<Object?, Object?> _fromRes(
    Res r,
    Map<String, String> codes, {
    Map<String, Object?> extra = const {},
    bool grantOn = false,
  }) {
    final replay = r.data['replay'] == true;
    final code = codes[r.status];
    if (code == null) {
      switch (r.status) {
        case 'Foreign':
          _err('Foreign');
        case 'InvalidTransition':
          _err('InvalidTransition');
        case 'Invalid':
          _err('Invalid');
        case 'Fault':
          _err('Fault');
        case 'Unavailable':
          _err('Unavailable');
        case 'CapacityWait':
          _err('CapacityWait');
        case 'Recovering':
          return _ok('Recovering', replay: replay);
        default:
          _err('Invalid', 'unmapped ${r.status}');
      }
    }
    return _ok(code, grant: grantOn, replay: replay, extra: extra);
  }

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    const known = {
      'processIncarnation',
      'status',
      'enterOrCoalesceDriver',
      'reserveUnit',
      'enterUnit',
      'end',
      'beginWrite',
      'enterWrite',
      'abandonWrite',
      'actualTxnEnd',
      'finishDriverWithoutPlan',
    };
    if (!known.contains(method)) {
      throw PlatformException(code: 'Unsupported', message: method);
    }
    if (args['protocol'] != 1) {
      throw PlatformException(code: 'Invalid', message: 'protocol');
    }
    final rid = args['requestId'] as String?;
    if (method != 'processIncarnation' && method != 'status') {
      if (rid == null || rid.isEmpty) {
        throw PlatformException(code: 'Invalid', message: 'requestId');
      }
      final c = await h.l.snapshotControl();
      if (args['ledgerEpoch'] != c['ledger_epoch'] ||
          args['processEpoch'] != c['process_epoch']) {
        throw PlatformException(code: 'Stale', message: 'epoch');
      }
    }
    final l = h.l;
    switch (method) {
      case 'status':
      case 'processIncarnation':
        final c = await l.snapshotControl();
        final b = await l.barrierState();
        return _ok(
          l.currentHealth == ControlHealth.ready ? 'Ready' : 'Recovering',
          extra: {
            'health': l.currentHealth.name,
            'ledgerEpoch': c['ledger_epoch'],
            'processEpoch': c['process_epoch'],
            'engineId': 'engine-test-1',
            'boundDbUuid': c['bound_db_uuid'],
            'resetState': c['reset_state'],
            'needsEvaluation':
                (c['evaluation_req_seq'] as int) >
                (c['evaluation_done_seq'] as int),
            'pendingEffects': (await l.pendingEffects()).length,
            'barrier': b?.name,
          },
        );
      case 'enterOrCoalesceDriver':
        final r = await l.enterOrCoalesceDriver(rid!, aDb(args));
        return _fromRes(
          r,
          {'Granted': 'Reserved', 'Coalesced': 'Coalesced'},
          extra: {'handle': r.data['handle']},
        );
      case 'reserveUnit':
        if (args['parentHandle'] == null) _err('Invalid', 'parent_required');
        final r = await l.reserveUnit(
          requestId: rid!,
          unit: args['unit'] as String,
          dbUuid: args['dbUuid'] as String,
          parentHandle: args['parentHandle'] as String?,
          covered: args['covered'] != false,
        );
        return _fromRes(
          r,
          {'Granted': 'Reserved'},
          extra: {'handle': r.data['handle']},
        );
      case 'enterUnit':
        final r = await l.enterUnit(args['handle'] as String, rid!);
        return _fromRes(r, {
          'FirstExecutionGrant': 'Running',
          'AlreadyEntered': 'AlreadyEntered',
          'Ended': 'Ended',
        }, grantOn: r.status == 'FirstExecutionGrant');
      case 'end':
        final r = await l.end(args['handle'] as String, rid!);
        return _fromRes(r, {'Ok': 'Ended', 'Busy': 'Busy'});
      case 'beginWrite':
        final r = await l.beginWrite(args['handle'] as String, rid!);
        return _fromRes(
          r,
          {'Granted': 'Granted'},
          extra: {'permitId': r.data['permit']},
        );
      case 'enterWrite':
        final r = await l.enterWrite(args['permitId'] as String, rid!);
        return _fromRes(r, {
          'FirstExecutionGrant': 'InUse',
          'AlreadyEntered': 'AlreadyEntered',
          'Closed': 'Closed',
          'Denied': 'Closed',
        }, grantOn: r.status == 'FirstExecutionGrant');
      case 'abandonWrite':
        return _fromRes(
          await l.abandonWrite(args['permitId'] as String, rid!),
          {'Ok': 'Closed'},
        );
      case 'actualTxnEnd':
        return _fromRes(
          await l.actualTxnEnd(args['permitId'] as String, rid!),
          {'Ok': 'Closed'},
        );
      case 'finishDriverWithoutPlan':
        final outcome = args['outcome'];
        final mapped = switch (outcome) {
          'failed' => 'failure',
          'stopped' => 'stopped',
          'yield' => 'completed',
          _ => _err('Invalid', 'outcome'),
        };
        final handle = args['handle'] as String;
        final dbUuid =
            (await l.rows(
                  'participant',
                  where: 'handle=?',
                  args: [handle],
                )).first['db_uuid']
                as String;
        final r = await l.finishDriverWithoutPlanIfStillLive(
          handle,
          mapped,
          rid!,
          dbUuid,
          resourcesDone: args['resourcesEnded'] == true,
        );
        return _fromRes(r, {'Ok': 'Ended', 'Finished': 'Ended', 'Busy': 'Busy'});
      default:
        throw PlatformException(code: 'Unsupported', message: method);
    }
  }

  String aDb(Map<String, Object?> args) => args['dbUuid'] as String;
}

/// 호출별 대본: 'throw' → PlatformException(Unavailable), 'busy' → Busy 응답, 그 외 통과.
/// 원 시험 slice_r2_test.dart의 _scripted와 같은 규칙.
ControlInvoker _scripted(
  _Native native,
  Map<String, List<String?>> script, {
  Map<String, int>? calls,
}) => (String method, Map<String, Object?> args) async {
  calls?[method] = (calls[method] ?? 0) + 1;
  final q = script[method];
  final step = (q == null || q.isEmpty) ? null : q.removeAt(0);
  if (step == 'throw') {
    throw PlatformException(code: 'Unavailable', message: 'injected');
  }
  if (step == 'busy') {
    return {'protocol': 1, 'code': 'Busy', 'grant': false, 'replayed': false};
  }
  return native.invoke(method, args);
};

Future<String> startDriver(CampaignControlClient c, String Function() req) async {
  final e = await c.enterOrCoalesceDriver('dbA');
  final handle = e.data['handle'] as String;
  await c.enterUnit(handle, req());
  return handle;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _H h;
  late _Native native;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    h = await _H.create();
    native = _Native(h);
  });
  tearDown(() => h.dispose());

  ({CampaignControlClient c, ControlExecutor ex}) rig(
    Map<String, List<String?>> script,
    Map<String, int> calls,
  ) {
    final c = CampaignControlClient(
      _scripted(native, script, calls: calls),
      newRequestId: h.req,
    );
    return (c: c, ex: ControlExecutor(control: c, newRequestId: h.req));
  }

  test('child end가 Busy를 한 번 돌려주면 재시도해 Ended를 확인한다', () async {
    final calls = <String, int>{};
    final r = rig({'end': ['busy']}, calls);
    await r.c.status();
    final parent = await startDriver(r.c, h.req);
    final out = await r.ex.withUnit<int>(
      unit: 'U-M2',
      dbUuid: 'dbA',
      scope: null,
      parent: parent,
      body: (f, ch) async => 7,
    );
    expect(out.value, 7);
    expect(calls['end'], 2);
    expect(
      await h.count(
        'participant',
        where: "state!='ended' AND handle!='$parent'",
      ),
      0,
    );
  });

  test('Busy가 계속되면 UnitCleanupPending (participant는 running으로 보존)', () async {
    final r = rig({
      'end': ['busy', 'busy', 'busy'],
    }, {});
    await r.c.status();
    final parent = await startDriver(r.c, h.req);
    await expectLater(
      r.ex.withUnit<int>(
        unit: 'U-M2',
        dbUuid: 'dbA',
        scope: null,
        parent: parent,
        body: (f, ch) async => 1,
      ),
      throwsA(isA<UnitCleanupPending>()),
    );
    expect(
      await h.count(
        'participant',
        where: "state='running' AND handle!='$parent'",
      ),
      1,
      reason: '거짓 Ended를 꾸미지 않는다',
    );
  });

  test('driver finish가 Busy: 재시도해 확인한다', () async {
    final calls = <String, int>{};
    final r = rig({
      'finishDriverWithoutPlan': ['busy'],
    }, calls);
    await r.c.status();
    final e = await r.c.enterOrCoalesceDriver('dbA');
    final handle = e.data['handle'] as String;
    final out = await r.ex.withReservedUnit<int>(
      handle: handle,
      dbUuid: 'dbA',
      scope: null,
      isDriver: true,
      body: (f, ch) async => 3,
    );
    expect(out.value, 3);
    expect(calls['finishDriverWithoutPlan'], 2);
    expect(await h.pstate(handle), 'ended');
  });

  test('actualTxnEnd가 한 번 실패해도 permit 종료 통지를 재시도해 Closed', () async {
    final r = rig({
      'actualTxnEnd': ['throw'],
    }, {});
    await r.c.status();
    final parent = await startDriver(r.c, h.req);
    await r.ex.withUnit<void>(
      unit: 'U-M2',
      dbUuid: 'dbA',
      scope: null,
      parent: parent,
      body: (f, ch) async {
        final w = await r.ex.withWrite<int>(f, () async => 5);
        expect(w.value, 5);
      },
    );
    expect(await h.count('permit', where: "state!='closed'"), 0);
  });

  test('실제 write Future는 끝났는데 actualTxnEnd가 계속 실패: 열린 permit 의무를 UnitCleanupPending으로', () async {
    final r = rig({
      'actualTxnEnd': ['throw', 'throw', 'throw'],
    }, {});
    await r.c.status();
    final parent = await startDriver(r.c, h.req);
    Object? caught;
    try {
      await r.ex.withUnit<void>(
        unit: 'U-M2',
        dbUuid: 'dbA',
        scope: null,
        parent: parent,
        body: (f, ch) async {
          await r.ex.withWrite<int>(f, () async => 5);
        },
      );
    } catch (e) {
      caught = e;
    }
    expect(caught, isA<UnitCleanupPending>());
    expect(await h.count('permit', where: "state='inUse'"), 1);
  });

  test('enterWrite 예외: tx 없이 permit을 abandon해 닫는다', () async {
    final r = rig({
      'enterWrite': ['throw', 'throw', 'throw'],
    }, {});
    await r.c.status();
    final parent = await startDriver(r.c, h.req);
    await r.ex.withUnit<void>(
      unit: 'U-M2',
      dbUuid: 'dbA',
      scope: null,
      parent: parent,
      body: (f, ch) async {
        await expectLater(
          r.ex.withWrite<int>(f, () async => 1),
          throwsA(isA<ControlError>()),
        );
      },
    );
    expect(await h.count('permit', where: "state!='closed'"), 0);
  });

  test('같은 permit을 보는 두 번째 withWrite는 body 0이고 원 Future 종료 전에 permit을 닫지 않는다', () async {
    String? replayPermit;
    final c = CampaignControlClient(
      (String m, Map<String, Object?> a) async {
        if (m == 'beginWrite' && replayPermit != null) {
          return {
            'protocol': 1,
            'code': 'Granted',
            'grant': false,
            'permitId': replayPermit,
          };
        }
        return native.invoke(m, a);
      },
      newRequestId: h.req,
    );
    await c.status();
    final ex = ControlExecutor(control: c, newRequestId: h.req);
    final gate = Completer<void>();
    var secondBody = 0;
    final parent = await startDriver(c, h.req);
    await ex.withUnit<void>(
      unit: 'U-M2',
      dbUuid: 'dbA',
      scope: null,
      parent: parent,
      body: (f, ch) async {
        final first = ex.withWrite<int>(f, () async {
          await gate.future;
          return 1;
        });
        for (
          var i = 0;
          i < 200 && await h.count('permit', where: "state='inUse'") == 0;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(await h.count('permit', where: "state='inUse'"), 1);
        replayPermit =
            (await h.l.rows(
                  'permit',
                  where: "state='inUse'",
                )).single['id']
                as String;
        final second = await ex.withWrite<int>(f, () async {
          secondBody++;
          return 2;
        });
        expect(second.didRun, isFalse);
        expect(
          second.grant,
          'Observer',
          reason: '같은 permit의 활성 owner가 있으면 관찰자',
        );
        expect(secondBody, 0);
        final other = OwnershipBroker();
        other.debugAdoptRunning(f.handle, 'dbA');
        final third =
            await ControlExecutor(
              control: c,
              newRequestId: h.req,
              broker: other,
            ).withWrite<int>(f, () async {
              secondBody++;
              return 3;
            });
        expect(third.grant, 'AlreadyEntered');
        expect(secondBody, 0);
        expect(await h.count('permit', where: "state='inUse'"), 1);
        replayPermit = null;
        gate.complete();
        expect((await first).value, 1);
        expect(
          await h.count('permit', where: "state!='closed'"),
          0,
          reason: '원 Future가 끝난 뒤 그 호출의 actualTxnEnd로만 닫힌다',
        );
      },
    );
  });
}
