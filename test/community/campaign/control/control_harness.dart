import 'package:safetyreport/community/campaign/control/control_channel.dart'
    show CampaignControlClient;
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart'
    show WriteDenied;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';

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
    enqueued.putIfAbsent(
      requestUuid,
      () => {'unique': uniqueName, 'delay': delayMs},
    );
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

  /// FakeNative: Kotlin `control.bootstrap` model (cleared by a new process).
  String? bootstrapCapability;
  String? bootstrapEngine;

  /// native 입력 검증과 같은 UUID 형식 (접두사 인자는 호환용으로 무시).
  String req([String p = 'r']) =>
      '00000000-0000-4000-8000-${(reqn++).toRadixString(16).padLeft(12, '0')}';

  ControlEnv get env => ControlEnv(
    monoMs: () => mono,
    wallMs: () => wall,
    newId: () =>
        '10000000-0000-4000-8000-${(idn++).toRadixString(16).padLeft(12, '0')}',
  );

  static Future<CH> create({
    ControlConfig config = const ControlConfig(),
  }) async {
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

  Future<void> boot({
    ControlConfig config = const ControlConfig(),
    FakeLock? lockOverride,
    bool recoverBoundOnBoot = false,
  }) async {
    l = await CampaignControlLedger.boot(
      recoverBoundOnBoot: recoverBoundOnBoot,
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
  Future<void> restart({
    ControlConfig config = const ControlConfig(),
    bool recoverBoundOnBoot = false,
  }) async {
    await l.close();
    bootstrapCapability = null;
    bootstrapEngine = null;
    await boot(config: config, recoverBoundOnBoot: recoverBoundOnBoot);
  }

  Future<void> dispose() async {
    await l.close();
    await dir.delete(recursive: true);
  }

  /// 유닛 하나를 Running까지.
  Future<String> running({
    String unit = 'U-R',
    String db = 'dbA',
    String? parent,
  }) async {
    final r = await l.reserveUnit(
      requestId: req(),
      unit: unit,
      dbUuid: db,
      parentHandle: parent,
    );
    final h = r.data['handle'] as String;
    final e = await l.enterUnit(h, req());
    if (e.status != 'FirstExecutionGrant') {
      throw StateError('enter ${e.status}');
    }
    return h;
  }

  Future<Res> stop([String owner = 'o1']) => l.acquireStop(owner, req());

  Future<String> state(String table, String col, String key, String val) async {
    final r = await l.rows(table, where: '$key=?', args: [val]);
    return r.isEmpty ? '' : '${r.single[col]}';
  }

  Future<String> pstate(String handle) =>
      state('participant', 'state', 'handle', handle);

  Future<int> count(String table, {String? where}) async =>
      (await l.rows(table, where: where)).length;

  /// 계획을 게시해 delivery를 만든다 (driver 입장→planner→finish).
  Future<({String handle, Res finish})> publishAt(
    int? due, {
    bool ready = false,
  }) async {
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
    final r = await l.rows(
      'delivery',
      where: state == null ? null : 'state=?',
      args: state == null ? null : [state],
    );
    return r.first;
  }
}

/// native 계약 r3: unit의 parentHandle은 Running driver가 필수다. 입장한 driver handle을 돌려준다.
Future<String> startDriver(
  CampaignControlClient c,
  String Function() req, {
  String db = 'dbA',
}) async {
  final e = await c.enterOrCoalesceDriver(db);
  final handle = e.data['handle'] as String;
  await c.enterUnit(handle, req());
  return handle;
}

/// Explicit fixture for native controller tests with NO business SQL authority.
/// Real M2 units use their actual product bridge/reader, not this read-only port.
class _ControlReadOnlyTicket implements AuthTicket {
  _ControlReadOnlyTicket(this.dbUuid, Map<String, Object?> requested)
    : scope = Map.unmodifiable(requested);
  @override
  final String dbUuid;
  @override
  int get authGeneration => 1;
  @override
  String get ownerId => 'native-control-fixture';
  @override
  String get loginInstance => 'native-control-fixture-login';
  @override
  final Map<String, Object?> scope;
}

class _ControlReadOnlyReader implements AuthSessionReader {
  @override
  Future<AuthSessionIdentity?> readIdentity() async =>
      const AuthSessionIdentity(
        owner: 'native-control-fixture',
        loginInstance: 'native-control-fixture-login',
      );
}

class _ControlReadOnlyPort implements AuthFencePort {
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required core.AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async => _ControlReadOnlyTicket(execution.identity.dbUuid, scope);
  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required core.AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) async => throw const AuthUnavailable('read_only_native_fixture');
  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    core.AuthWriteContext wc,
  ) async => throw const AuthUnavailable('read_only_native_fixture');
}

CampaignSliceRunner nativeControlRunner({
  required CampaignControlClient client,
  required List<SliceUnit> units,
  required Future<String> Function() dbUuid,
  required int Function() wallMs,
  required String Function() newId,
  Object? scope,
  String constraintsDigest = 'c0',
  int maxPlanTries = 3,
  AuthFencePort? authFence,
  AuthSessionReader? sessionReader,
  Future<bool> Function()? networkAllowed,
  Future<String> Function()? bootstrapDb,
  Future<String?> Function()? localDbUuid,
  Future<List<SliceUnit>> Function()? unitsBuilder,
}) {
  SliceUnit leaf(SliceUnit u) => u is NetworkGatedUnit
      ? leaf(u.inner)
      : u is UploadPauseGate
      ? leaf(u.inner)
      : u;
  final m2 = units.map(leaf).whereType<M2Unit>().toList();
  return CampaignSliceRunner(
    client: client,
    units: units,
    dbUuid: dbUuid,
    wallMs: wallMs,
    newId: newId,
    scope: scope,
    constraintsDigest: constraintsDigest,
    maxPlanTries: maxPlanTries,
    authFence:
        authFence ??
        (m2.isEmpty ? _ControlReadOnlyPort() : m2.first.engine.fence),
    sessionReader:
        sessionReader ??
        (m2.isEmpty ? _ControlReadOnlyReader() : m2.first.engine.sessionReader),
    networkAllowed: networkAllowed,
    bootstrapDb: bootstrapDb,
    localDbUuid:
        localDbUuid ??
        (m2.isEmpty
            ? null
            : () => m2.first.engine.store.meta('db_incarnation')),
    unitsBuilder: unitsBuilder,
  );
}

Future<T> runFixtureAuthUnit<T>({
  required CampaignControlClient client,
  required ControlExecutor executor,
  required CommunityStore store,
  required AuthFencePort authority,
  required AuthSessionReader reader,
  required String parent,
  required String dbUuid,
  required Map<String, Object?> scope,
  AuthTicket? original,
  required Future<T> Function(AuthTicket, core.AuthExecutionContext, UnitFence)
  body,
}) async {
  final out = await executor.withUnit<T>(
    unit: 'U-M2',
    dbUuid: dbUuid,
    scope: scope,
    parent: parent,
    body: (unit, children) async {
      final port = M1fAuthWritePort(
        client: client,
        broker: executor.broker,
        parent: executor.broker.active(unit.handle)!,
        identity: core.AuthExecutionIdentity(
          ledgerEpoch: client.ledgerEpoch!,
          processEpoch: client.processEpoch!,
          engineId: client.engineId!,
          handle: unit.handle,
          dbUuid: dbUuid,
        ),
      );
      return core.AuthExecutionContext.run(port, (e) async {
        final ticket =
            original ??
            await authority.captureTicket(reader, execution: e, scope: scope);
        return UnitAuthSession.run(
          authority: authority,
          ticket: ticket,
          execution: e,
          children: children,
          body: (_) => body(ticket, e, unit),
        );
      });
    },
  );
  if (!out.didRun) throw WriteDenied(out.grant);
  return out.value as T;
}
