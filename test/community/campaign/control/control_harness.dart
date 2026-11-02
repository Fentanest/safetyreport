import 'package:safetyreport/community/campaign/control/control_channel.dart' show CampaignControlClient;
import 'dart:io';

import 'package:safetyreport/community/campaign/control/control_ledger.dart';
import 'package:safetyreport/community/campaign/control/control_ports.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FakeLock implements ProcessLifeLock {
  FakeLock([this.ok = true]);
  bool ok;
  @override
  Future<bool> tryAcquire() async => ok;
}

class FakeWm implements CampaignWorkPort {
  final calls = <String>[]; // 'get:<uuid>' / 'enqueue:<uuid>:<unique>:<delay>'
  final enqueued = <String, Map<String, Object?>>{};
  WorkObs Function(String uuid)? obsOf;
  bool failEnqueue = false;
  @override
  Future<WorkObs> getWorkInfo(String uuid) async {
    calls.add('get:$uuid');
    if (obsOf != null) return obsOf!(uuid);
    return enqueued.containsKey(uuid) ? WorkObs.enqueued : WorkObs.absent;
  }

  @override
  Future<void> enqueueKeep({
    required String requestUuid,
    required String uniqueName,
    required int delayMs,
    required Map<String, Object?> input,
  }) async {
    if (failEnqueue) throw StateError('wm down');
    calls.add('enqueue:$requestUuid:$uniqueName:$delayMs');
    enqueued.putIfAbsent(requestUuid, () => {'unique': uniqueName, 'delay': delayMs});
  }

  int get enqueueCount => calls.where((c) => c.startsWith('enqueue:')).length;
}

class CH {
  CH(this.dir) : path = '${dir.path}/control.db';
  final Directory dir;
  final String path;
  int mono = 1000;
  int wall = 1000000;
  int idn = 0;
  late CampaignControlLedger l;
  final lock = FakeLock();
  final wm = FakeWm();
  int reqn = 0;

  /// native 입력 검증과 같은 UUID 형식 (접두사 인자는 호환용으로 무시).
  String req([String p = 'r']) =>
      '00000000-0000-4000-8000-${(reqn++).toRadixString(16).padLeft(12, '0')}';

  ControlEnv get env => ControlEnv(
    monoMs: () => mono,
    wallMs: () => wall,
    newId: () =>
        '10000000-0000-4000-8000-${(idn++).toRadixString(16).padLeft(12, '0')}',
  );

  static Future<CH> create({ControlConfig config = const ControlConfig()}) async {
    sqfliteFfiInit();
    final h = CH(await Directory.systemTemp.createTemp('m1f_'));
    await h.boot(config: config);
    await h.l.observeDbUuid(h.req(), 'dbA');
    return h;
  }

  /// 최초 부팅: 아직 DB에 바인딩되지 않은(Recovering) native.
  static Future<CH> createUnbound() async {
    sqfliteFfiInit();
    final h = CH(await Directory.systemTemp.createTemp('m1f_'));
    await h.boot();
    return h;
  }

  Future<void> boot({ControlConfig config = const ControlConfig(), FakeLock? lockOverride}) async {
    l = await CampaignControlLedger.boot(
      path: path,
      factory: databaseFactoryFfi,
      lock: lockOverride ?? lock,
      env: env,
      config: config,
    );
  }

  Future<CampaignControlLedger> lockBoot(FakeLock lockOverride) =>
      CampaignControlLedger.boot(
        path: path,
        factory: databaseFactoryFfi,
        lock: lockOverride,
        env: env,
      );

  /// 프로세스 사망 → 새 boot (같은 파일).
  Future<void> restart({ControlConfig config = const ControlConfig()}) async {
    await l.close();
    await boot(config: config);
  }

  Future<void> dispose() async {
    await l.close();
    await dir.delete(recursive: true);
  }

  /// 유닛 하나를 Running까지.
  Future<String> running({String unit = 'U-R', String db = 'dbA', String? parent}) async {
    final r = await l.reserveUnit(requestId: req(), unit: unit, dbUuid: db, parentHandle: parent);
    final h = r.data['handle'] as String;
    final e = await l.enterUnit(h, req());
    if (e.status != 'FirstExecutionGrant') throw StateError('enter ${e.status}');
    return h;
  }

  Future<Res> stop([String owner = 'o1']) => l.acquireStop(owner, req());

  Future<String> state(String table, String col, String key, String val) async {
    final r = await l.rows(table, where: '$key=?', args: [val]);
    return r.isEmpty ? '' : '${r.single[col]}';
  }

  Future<String> pstate(String handle) => state('participant', 'state', 'handle', handle);

  Future<int> count(String table, {String? where}) async =>
      (await l.rows(table, where: where)).length;

  /// 계획을 게시해 delivery를 만든다 (driver 입장→planner→finish).
  Future<({String handle, Res finish})> publishAt(int? due, {bool ready = false}) async {
    final d = await l.enterOrCoalesceDriver(req(), 'dbA');
    final h = d.data['handle'] as String;
    await l.enterUnit(h, req());
    final p = await l.acquirePlanner(h, req());
    final goal = ready
        ? PlanGoal(IntentSemantic.ready, wall, 'c0')
        : due == null
            ? const PlanGoal.none()
            : PlanGoal(IntentSemantic.at, due, 'c0');
    final f = await l.finishDriverWithPlan(
      handle: h,
      sampleReqSeq: p.data['req_seq'] as int,
      goal: goal,
      sampleNowMs: wall,
      requestId: req(),
      attempt: 1,
    );
    return (handle: h, finish: f);
  }

  Future<Map<String, Object?>> firstDelivery({String? state}) async {
    final r = await l.rows('delivery',
        where: state == null ? null : 'state=?', args: state == null ? null : [state]);
    return r.first;
  }
}

/// native 계약 r3: unit의 parentHandle은 Running driver가 필수다. 입장한 driver handle을 돌려준다.
Future<String> startDriver(CampaignControlClient c, String Function() req,
    {String db = 'dbA'}) async {
  final e = await c.enterOrCoalesceDriver(db);
  final handle = e.data['handle'] as String;
  await c.enterUnit(handle, req());
  return handle;
}
