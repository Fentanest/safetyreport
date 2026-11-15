// M2 시험 하니스: 파일 SQLite(닫고 다시 열기), 불변 투영 W_imm, 호출 카운터.
import 'dart:convert';
import 'package:safetyreport/community/ownership/admission.dart' show ownershipUploadKey;
import 'dart:io';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../campaign/control/control_harness.dart' show CH;
import '../campaign/control/fake_native.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart'
    show UnitFence;
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import '../../support/authorized_sql_fixture.dart' show NamedWritePort;

import 'package:crypto/crypto.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart';
import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/manifest.dart'
    show campaignManifestSha;
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import 'package:safetyreport/community/capture/raw_ingest.dart'
    show rawSnapshot;
import 'package:safetyreport/community/catchup/auth_fence_port.dart';
import 'package:safetyreport/community/catchup/catchup_model.dart';
import 'test_auth_fence.dart';
import 'package:safetyreport/community/catchup/catchup_v3.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/v3/persistence.dart' show v3StateScope;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final dataset = 'a' * 64;
const owner = 'owner-1';

Map<String, Object?> ctxOf({
  String grant = 'g1',
  String connection = 'c1',
  int epoch = 7,
  String fp = 'fp1',
}) => {
  'contributor_fingerprint': fp,
  'connection_id': connection,
  'writer_epoch': epoch,
  'dataset_key': dataset,
  'consent_grant_id': grant,
  'policy_version': 'p1',
  'consent_text_sha256': 's1',
  'source_app': 'safetyreport-mobile',
  'source_mode': 'standalone',
};

CampaignRunKey runKey({int generation = 1, String local = 'local-1'}) =>
    CampaignRunKey(
      accountId: owner,
      datasetKey: dataset,
      localDatasetId: local,
      generation: generation,
    );

CatchupDirective directive({int generation = 1, String local = 'local-1'}) =>
    CatchupDirective(
      key: runKey(generation: generation, local: local),
      status: CampaignStatusInput(
        generation: generation,
        state: 'pending',
        operation: 'collect',
        uploadAllowed: 'allowed',
      ),
    );

const body = '{"result": {"clean": true}}';

class Harness {
  Harness(this.dir) : path = '${dir.path}/community.db';
  final Directory dir;
  final String path;
  late CommunityStore store;
  late ProductAuthFence _fence;
  ProductAuthFence get fence => _fence;
  FixtureAuthState get authState => FixtureAuthState(store);
  int _executionSerial = 0;
  CH? _standaloneNative;
  DateTime now = DateTime.utc(2026, 11, 2, 12);
  final raws = <String, Map<String, Object?>>{};
  var verifyOk = true;
  String? sessionOwner = owner;
  String loginInstance = 'li-1';
  int _opn = 0;
  int verifyCalls = 0;
  final sqlFaults = <String>[];
  int events = 0;

  static Future<Harness> create() async {
    sqfliteFfiInit();
    final h = Harness(await Directory.systemTemp.createTemp('m2_'));
    await h.open();
    await h.store.setContext(ctxOf());
    await h.store.setMeta('local_dataset_id', 'local-1');
    await h.store.setMeta('db_incarnation', 'dbX');
    await h.authState.initializeStable(owner: owner, loginInstance: 'li-1');
    // Explicit authenticated-status fixture, not a product allow fallback.
    await h.store.setMeta(ownershipUploadKey('dbX', owner), jsonEncode({
      'state': 'allowed', 'reason': null, 'inquiry_id': null,
      'revision': '1', 'blocked_at': null}));
    final seed = NamedWritePort('campaign-schema-seed')..uuid = 'dbX';
    await core.AuthExecutionContext.run(seed, (execution) async {
      final ticket = await h.fence.captureTicket(h.reader,
          execution: execution, scope: const {});
      await h.coreWrite<void>(h.fence, ticket, execution,
          (tx, wc) => CampaignStore(h.store.db).init(tx));
    });
    return h;
  }

  Future<void> open() async {
    store = await CommunityStore.open(scopeRoot: '$path.scope', path: path, factory: databaseFactoryFfi);
    _fence = ProductAuthFence(
      store,
      await store.meta('db_incarnation') ?? 'dbX',
    );
  }

  Future<void> reopen() async {
    await CommunityStore.closeForTest(path);
    await open();
  }

  Future<void> dispose() async {
    if (_standaloneNative != null) {
      core.AuthCommitFenceBindings.productBootstrap = null;
      core.AuthCommitFenceBindings.sessionTransitions = null;
      core.AuthCommitFenceBindings.businessUnits = null;
      ConsentCatchup.authFenceFactory = null;
      ConsentCatchup.authSessionReader = null;
      ConsentCatchup.standaloneAuthEntry = null;
      CampaignSliceWiring.invoker = null;
      await _standaloneNative!.dispose();
    }
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  }

  Future<void> installStandaloneAuth() async {
    OwnershipBroker.resetEngineForTest();
    final nativeStore = await CH.createUnbound();
    _standaloneNative = nativeStore;
    CampaignSliceWiring.invoker = FakeNative(nativeStore).invoke;
    core.AuthCommitFenceBindings.sessionTransitions = null;
    core.AuthCommitFenceBindings.businessUnits = null;
    registerM1fAuthProduct(openStore: () async => store);
    registerAuthProductConsumers(sessionReader: reader);
    await core.AuthProductLifecycle.ensureInstalled();
    ConsentCatchup.authFenceFactory = (_, _) => fence;
    ConsentCatchup.authSessionReader = reader;
  }

  Future<RawSnapshotLoad> loadRaw(String id) async {
    final s = raws[id];
    return s == null
        ? const RawSnapshotLoad(RawSnapshotState.missing)
        : RawSnapshotLoad(RawSnapshotState.ready, s);
  }

  void putRaw(String id, [String text = body]) {
    raws[id] = rawSnapshot(text, '2026-10-20T00:00:00Z', 'official', const {});
  }

  /// Explicit fixture provisioning before any native/authority consumer capture.
  Future<void> bindDbUuid(String uuid) async {
    await store.setMeta('db_incarnation', uuid);
    // bindDbUuid provisions a new synthetic canonical namespace before use.
    if (sessionOwner != null) {
      await store.setMeta(ownershipUploadKey(uuid, sessionOwner!), jsonEncode({
        'state': 'allowed', 'reason': null, 'inquiry_id': null,
        'revision': '1', 'blocked_at': null}));
    }
    await store.db.update('auth_authority', {
      'db_incarnation': uuid,
    }, where: 'id=1');
    _fence = ProductAuthFence(store, uuid);
  }

  AuthSessionReader get reader => HarnessReader(this);

  /// 실제 인증 전환(T_begin→T_finish): 세대가 오르고 외부 세션/DB 권한 행이 새 identity로 바뀐다.
  Future<void> switchAuth(String newOwner, {String? login}) async {
    final op = 'op-${_opn++}';
    await authState.beginTransition(
      opId: op,
      kind: 'switch',
      descriptor: newOwner,
    );
    final li = login ?? 'li-${_opn++}';
    await authState.finishTransition(
      opId: op,
      descriptor: newOwner,
      owner: newOwner,
      loginInstance: li,
    );
    sessionOwner = newOwner;
    loginInstance = li;
  }

  CatchupEngine engine({
    CatchupTuning tuning = const CatchupTuning(),
    Future<void> Function(String)? hook,
    AuthFencePort? fenceOverride,
  }) => CatchupEngine(
    store: store,
    fence: fenceOverride ?? fence,
    sessionReader: reader,
    tuning: tuning,
    clock: () => now,
    loadRaw: loadRaw,
    afterBatchForTest: hook,
  );

  Future<CatchupResult> run({
    CatchupProtocol protocol = CatchupProtocol.v3,
    CatchupDirective? d,
    bool useDirective = true,
    CatchupEngine? eng,
    CatchupTuning tuning = const CatchupTuning(),
  }) async {
    sqlFaults.clear();
    final selected = eng ?? engine(tuning: tuning);
    final native = NamedWritePort('m2-fixture-${_executionSerial++}')
      ..uuid = fence.fence.dbUuid;
    return core.AuthExecutionContext.run(native, (execution) async {
      try {
        return await selected.run(
          protocol: protocol,
          directive: useDirective ? (d ?? directive()) : null,
          verify: () async {
            verifyCalls++;
            return verifyOk;
          },
          execution: execution,
          expectedDbUuid: native.uuid,
          write: <T>(ticket, action) =>
              coreWrite<T>(selected.fence, ticket, execution, action),
        );
      } finally {
        if (native.open != 0) throw StateError('unclosed native writer');
      }
    });
  }

  Future<T> coreWrite<T>(
    AuthFencePort port,
    AuthTicket ticket,
    core.AuthExecutionContext execution,
    AuthSqlAction<T> action,
  ) => UnitAuthSession.run(
    authority: port,
    ticket: ticket,
    execution: execution,
    children: <Future<Object?>>[],
    body: (session) => session.write<T>((tx, wc) async {
      try {
        return await action(tx, wc);
      } on DatabaseException catch (e) {
        sqlFaults.add(e.toString());
        rethrow;
      }
    }),
  );

  Future<UnitRunResult> runUnit(M2Unit unit, SliceContext view) =>
      core.AuthExecutionContext.run(
        NamedWritePort('m2-unit-fixture-${_executionSerial++}')
          ..uuid = view.dbUuid,
        (execution) async {
          final ticket = await unit.engine.fence.captureTicket(
            reader,
            execution: execution,
            scope: await unit.authScope(view),
          );
          return UnitAuthSession.run(
            authority: unit.engine.fence,
            ticket: ticket,
            execution: execution,
            children: <Future<Object?>>[],
            body: (session) => unit.run(
              SliceContext(
                dbUuid: view.dbUuid,
                sampleNowMs: view.sampleNowMs,
                scope: view.scope,
                auth: ticket,
                authSession: session,
                networkAllowed: view.networkAllowed,
              ),
              UnitFence(
                handle: execution.identity.handle,
                dbUuid: view.dbUuid,
                scope: view.scope,
              ),
              session.children,
            ),
          );
        },
      );

  Future<void> schedule({Map<String, Object?>? ctx, bool lineage = false}) =>
      ConsentCatchup(store).schedule(ctx ?? ctxOf(), lineageChanged: lineage);

  Future<void> journal(
    String id,
    int rev, {
    String grant = 'g1',
    String connection = 'c1',
    int epoch = 7,
    String fp = 'fp1',
    String? blocked,
    int eligible = 1,
    String local = 'local-1',
    String? payloadSha,
    String save = 'saved',
  }) async {
    await store.db.insert('source_journal', {
      'event_id': 'evt-$id-$rev-${events++}',
      'project_namespace': 'ns-test',
      'local_dataset_id': local,
      'dataset_key': dataset,
      'source_report_id': id,
      'source_revision': rev,
      'event_type': 'completed_observation',
      'captured_at': '2026-10-20T00:00:00Z',
      'capture_trigger': 'manual',
      'schema_version': 1,
      'parser_version': 'v1',
      'payload_json': '{}',
      'payload_sha256':
          payloadSha ?? sha256.convert(utf8.encode('$id$rev')).toString(),
      'eligible': eligible,
      'contributor_fingerprint': fp,
      'connection_id': connection,
      'writer_epoch': epoch,
      'consent_grant_id': grant,
      'personal_save_state': save,
      'blocked_reason': blocked,
    });
  }

  Future<void> floor(String id, int max, {String? head}) async {
    await store.db.execute(
      'CREATE TABLE IF NOT EXISTS v3_client_state(scope TEXT NOT NULL,key TEXT NOT NULL,value TEXT NOT NULL,PRIMARY KEY(scope,key))',
    );
    final scope = _scope();
    await store.db.insert('v3_client_state', {
      'scope': scope,
      'key': head ?? 'rev:$id',
      'value': jsonEncode(head == null ? {'max': max} : {'revision': max}),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  String _scope() => v3Scope();

  Future<List<Map<String, Object?>>> rows(
    String sql, [
    List<Object?> args = const [],
  ]) => store.db.rawQuery(sql, args);

  Future<int> count(String table) async =>
      (await rows('SELECT COUNT(*) c FROM $table')).first['c'] as int;

  /// 불변 투영: journal 행 전체 + ccm 표식 + 닫힌 attempt + 동결 행 + legacy Job.
  Future<String> immutableProjection() async {
    final j = await rows('SELECT * FROM source_journal ORDER BY event_id');
    final marks = await rows(
      "SELECT * FROM meta WHERE key LIKE 'ccm:%' ORDER BY key",
    );
    final closed = await _tryRows(
      "SELECT * FROM campaign_attempts WHERE state='closed' ORDER BY run_key, attempt_seq",
    );
    final items = await _tryRows(
      'SELECT * FROM campaign_attempt_items ORDER BY run_key, attempt_seq, page_idx',
    );
    final src = await _tryRows(
      'SELECT * FROM campaign_attempt_source ORDER BY run_key, attempt_seq, source_key',
    );
    return sha256
        .convert(utf8.encode(jsonEncode([j, marks, closed, items, src])))
        .toString();
  }

  Future<List<Map<String, Object?>>> _tryRows(String sql) async {
    try {
      return await rows(sql);
    } catch (_) {
      return [];
    }
  }

  Future<String> jobBytes(Map<String, Object?> ctx) async =>
      (await store.meta(ConsentCatchup.jobKey(ctx))) ?? '';

  Future<Map<String, Object?>?> passOf({
    String grant = 'g1',
    String connection = 'c1',
    int epoch = 7,
    String ownerId = owner,
    String local = 'local-1',
  }) async {
    final b = CatchupBinding(
      ownerId: ownerId,
      fingerprint: 'fp1',
      dataset: dataset,
      local: local,
      connection: connection,
      epoch: epoch,
      grant: grant,
    );
    final k = await store.meta('ccpassk:${b.base}');
    if (k == null) return null;
    final text = await store.meta('ccpass:${b.base}#$k');
    return text == null
        ? null
        : (jsonDecode(text) as Map).cast<String, Object?>();
  }

  // Fixture calls outside an engine body still use the existing real product
  // writer. Inside a body they preserve that body's original runner/context.
  CampaignStore get campaign {
    final active = UnitAuthSession.current;
    if (active != null) return CampaignStore(store.db, writeRunner: active.write);
    return CampaignStore.sqlFixture(store.db, transaction: <T>(action) =>
      core.AuthExecutionContext.run(
        NamedWritePort('campaign-fixture-${_executionSerial++}')..uuid = fence.fence.dbUuid,
        (execution) async {
          final ticket = await fence.captureTicket(reader,
              execution: execution, scope: const {});
          return coreWrite<T>(fence, ticket, execution,
              (tx, wc) => action(tx));
        }));
  }
}

String v3Scope() =>
    v3StateScope(owner: owner, local: 'local-1', dataset: dataset);

extension HarnessFreeze on Harness {
  /// sender가 하는 동결 tx를 흉내낸다: 현재 live board를 checkpoint+items+색인으로 고정.
  Future<void> freezeBoard({
    bool commit = false,
    String version = 'mv-1',
    int generation = 1,
  }) async {
    final c = (await store.activeContext())!;
    final b = CatchupBinding(
      ownerId: owner,
      fingerprint: c['contributor_fingerprint'] as String,
      dataset: dataset,
      local: 'local-1',
      connection: c['connection_id'] as String,
      epoch: c['writer_epoch'] as int,
      grant: c['consent_grant_id'] as String,
    );
    final builder = engine().board;
    final items = await builder.live(b);
    final run = (await campaign.loadRun(runKey(generation: generation)))!;
    final pages = [
      [for (final i in items) i.toJson()],
    ];
    await campaign.acquireLease(
      runKey(generation: generation),
      'sender',
      const Duration(hours: 1),
      now: now,
    );
    await campaign.transaction((tx) async {
      await campaign.writeCheckpoint(
        runKey(generation: generation),
        {
          'manifest_version': version,
          'manifest_sha256': campaignManifestSha(items),
          if (commit) 'commit_acked': true,
        },
        owner: 'sender',
        now: now,
        expectedAttemptSeq: run.attemptSeq,
        executor: tx,
      );
      await campaign.freezeAttemptBoard(
        runKey(generation: generation),
        run.attemptSeq,
        pages: pages,
        executor: tx,
      );
    });
    await campaign.releaseLease(
      runKey(generation: generation),
      'sender',
      now: now,
    );
  }
}

/// 이력 witness: 연산 전후로 "이전 집합이 바뀌거나 사라지지 않았다"를 대조한다.
class Witness {
  Witness(
    this.journal,
    this.markers,
    this.closed,
    this.items,
    this.sources,
    this.passes,
    this.runSeq,
    this.attempts,
  );
  final Map<String, String> journal, markers, closed, items, sources;
  final Map<String, Map<String, Object?>> passes;
  final Map<String, int> runSeq;
  final Map<String, Set<int>> attempts; // run -> seqs

  static Future<Witness> take(Harness h) async {
    String enc(Object? o) => jsonEncode(o);
    Future<List<Map<String, Object?>>> q(String sql) async {
      try {
        return await h.rows(sql);
      } catch (_) {
        return [];
      }
    }

    final journal = {
      for (final r in await q('SELECT * FROM source_journal'))
        r['event_id'] as String: enc(r),
    };
    final markers = {
      for (final r in await q("SELECT * FROM meta WHERE key LIKE 'ccm:%'"))
        r['key'] as String: enc(r),
    };
    final closed = {
      for (final r in await q(
        "SELECT * FROM campaign_attempts WHERE state='closed'",
      ))
        '${r['run_key']}|${r['attempt_seq']}': enc(r),
    };
    final items = {
      for (final r in await q('SELECT * FROM campaign_attempt_items'))
        '${r['run_key']}|${r['attempt_seq']}|${r['page_idx']}': enc(r),
    };
    final sources = {
      for (final r in await q('SELECT * FROM campaign_attempt_source'))
        '${r['run_key']}|${r['attempt_seq']}|${r['source_key']}': enc(r),
    };
    final passes = <String, Map<String, Object?>>{};
    for (final r in await q(
      "SELECT key, value FROM meta WHERE key LIKE 'ccpass:%'",
    )) {
      passes[r['key'] as String] = (jsonDecode(r['value'] as String) as Map)
          .cast<String, Object?>();
    }
    final runSeq = {
      for (final r in await q('SELECT run_key, attempt_seq FROM campaign_runs'))
        r['run_key'] as String: r['attempt_seq'] as int,
    };
    final attempts = <String, Set<int>>{};
    for (final r in await q(
      'SELECT run_key, attempt_seq FROM campaign_attempts',
    )) {
      (attempts[r['run_key'] as String] ??= {}).add(r['attempt_seq'] as int);
    }
    return Witness(
      journal,
      markers,
      closed,
      items,
      sources,
      passes,
      runSeq,
      attempts,
    );
  }

  static const _rank = {'rebinding': 0, 'rebound': 1, 'handed': 2, 'done': 3};

  /// 불변 투영(W_imm)과 전이 오라클 위반 목록. 비어 있어야 한다.
  List<String> violations(Witness after) {
    final out = <String>[];
    void keep(String name, Map<String, String> a, Map<String, String> b) {
      for (final e in a.entries) {
        if (b[e.key] != e.value) out.add('$name changed/lost: ${e.key}');
      }
    }

    keep('journal', journal, after.journal);
    keep('marker', markers, after.markers);
    keep('closed attempt', closed, after.closed);
    keep('frozen items', items, after.items);
    keep('frozen index', sources, after.sources);
    for (final e in passes.entries) {
      final b = after.passes[e.key];
      if (b == null) {
        out.add('pass lost ${e.key}');
        continue;
      }
      if ((b['ver'] as int) < (e.value['ver'] as int)) {
        out.add('pass ver regress ${e.key}');
      }
      final from = e.value['phase'] as String, to = b['phase'] as String;
      if (from == 'done' && to != 'done') out.add('pass left done ${e.key}');
      if (from == 'superseded' && to != 'superseded') {
        out.add('pass revived ${e.key}');
      }
      if (to != 'superseded' &&
          from != 'superseded' &&
          _rank[to]! < _rank[from]!) {
        out.add('pass phase regress ${e.key} $from->$to');
      }
    }
    for (final e in runSeq.entries) {
      final b = after.runSeq[e.key];
      if (b == null) {
        out.add('run lost ${e.key}');
      } else if (b < e.value || b > e.value + 2) {
        out.add('attempt_seq jump ${e.value}->$b');
      }
    }
    for (final e in attempts.entries) {
      if (!(after.attempts[e.key] ?? {}).containsAll(e.value)) {
        out.add('attempt row lost');
      }
    }
    return out;
  }
}

class HarnessReader implements AuthSessionReader {
  HarnessReader(this.h);
  final Harness h;
  @override
  Future<AuthSessionIdentity?> readIdentity() async {
    final o = h.sessionOwner;
    if (o == null) return null;
    return AuthSessionIdentity(owner: o, loginInstance: h.loginInstance);
  }
}

/// 캡처 직후 hook을 실행하는 fence 래퍼(오래된 ticket 시나리오 주입).
class HookFence implements AuthFencePort {
  HookFence(this.inner, {this.afterCapture, this.onCheck, this.beforeWrite});
  final AuthFencePort inner;
  Future<void> Function()? afterCapture;

  /// n번째(1부터) checkInTx 직전에 같은 tx executor로 실행한다 (tx 안 SQL만).
  Future<void> Function(int n, DatabaseExecutor tx)? onCheck;
  int checks = 0, writes = 0;
  Future<void> Function(int n)? beforeWrite;
  @override
  Future<AuthTicket> captureTicket(
    AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final t = await inner.captureTicket(
      reader,
      execution: execution,
      scope: scope,
    );
    final h = afterCapture;
    afterCapture = null;
    if (h != null) await h();
    return t;
  }

  @override
  Future<void> checkInTx(
    DatabaseExecutor tx,
    AuthTicket ticket,
    AuthWriteContext wc,
  ) async {
    checks++;
    final h = onCheck;
    if (h != null) await h(checks, tx);
    return inner.checkInTx(tx, ticket, wc);
  }

  @override
  Future<T> withAuthWrite<T>({
    required AuthTicket ticket,
    required AuthExecutionContext execution,
    required AuthSqlAction<T> action,
  }) {
    final n = ++writes;
    final before = beforeWrite;
    if (before == null) {
      return inner.withAuthWrite(
        ticket: ticket,
        execution: execution,
        action: action,
      );
    }
    return Future<void>.sync(() => before(n)).then(
      (_) => inner.withAuthWrite(
        ticket: ticket,
        execution: execution,
        action: action,
      ),
    );
  }
}
