// Test-only real-channel APK. No fake native, no accounts or external HTTP.
// Build only with SR_TEST_APPLICATION_ID=com.fentanest.mysafetyreport.m1fjoinprobe.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/consent_catchup.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/campaign/campaign_coordinator.dart'
    show CampaignStatusInput;
import 'package:safetyreport/community/campaign/slice/slice_units.dart';
import 'package:safetyreport/community/catchup/auth_fence_port.dart'
    as scope_port;
import 'package:safetyreport/community/catchup/catchup_model.dart' as catchup;
import 'package:safetyreport/community/catchup/catchup_v3.dart' as m2;
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/services/background_login_check.dart'
    as background;
import 'package:safetyreport/services/bundled_sqlite.dart';

class _Offline extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (_, _, _) => Future.error(
          const SocketException('join fixture denies external HTTP'),
        );
}

Future<Directory> _dir() => getApplicationSupportDirectory();
Future<void> _trace(Map<String, Object?> data) async {
  final d = await _dir();
  await File('${d.path}/m1f-join-trace.jsonl').writeAsString(
    '${jsonEncode({'at': DateTime.now().toUtc().toIso8601String(), 'pid': pid, ...data})}\n',
    mode: FileMode.append,
    flush: true,
  );
}

Future<CommunityStore> _store() async {
  await BundledSqlite.initialize();
  final d = await _dir();
  return CommunityStore.open(path: '${d.path}/m1f-join-business.db');
}

void _check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

CampaignControlClient _client([List<Map<String, Object?>>? calls]) {
  final real = methodChannelInvoker();
  return CampaignControlClient((method, args) async {
    calls?.add({'method': method, 'args': Map<String, Object?>.from(args)});
    return real(method, args);
  }, newRequestId: newUuidV4);
}

/// The real CampaignWakeWorker selects this root entrypoint. We delegate its
/// payload to production Dart dispatch; only the private test-store opener is supplied.
@pragma('vm:entry-point')
Future<void> communityBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _Offline();
  CampaignSliceWiring.enabled = true;
  CampaignSliceWiring.invoker = null;
  const work = MethodChannel('com.fentanest.mysafetyreport/community_work');
  Map<String, Object?>? input;
  try {
    input = await work.invokeMapMethod<String, Object?>('ready');
    final st = await _client().status();
    await _trace({'event': 'wake-ready', 'input': input, 'control': st.data});
    final broker = OwnershipBroker.engine;
    final ctrl = input!['campaignControl'];
    final bootstrap = input['campaignBootstrap'] == true;
    final session = broker.bindWorkerSession(
      bootstrap ? WorkerMode.bootstrap : WorkerMode.claimed,
      claimedHandle: ctrl is Map ? ctrl['handle'] as String? : null,
    )!;
    Future<CommunityStore> open() async {
      if (bootstrap) {
        final marker = File('${(await _dir()).path}/r8-bootstrap-failed-once');
        if (!await marker.exists()) {
          await marker.writeAsString(
            'one real capability IO failure',
            flush: true,
          );
          throw StateError('R8 injected bootstrap IO failure');
        }
      }
      return _store();
    }

    final result = await background.dispatchCampaignWake(
      input,
      openStore: open,
      session: session,
    );
    final outcome = result is OwnedTerminal
        ? result.outcome
        : result.runtimeType.toString();
    await _trace({
      'event': 'wake-dispatched',
      'input': input,
      'outcome': outcome,
    });
    _check(
      result is OwnedTerminal,
      'worker must have owned completion: $outcome',
    );
    final fault = _FailOnceFinish();
    await background.sendWorkerFinish(fault, session, result);
    _check(
      session.finishPhase == WorkerFinishPhase.finishPending,
      'pre-native transport failure is pending',
    );
    _check(
      broker.bindWorkerSession(WorkerMode.bootstrap) == null,
      'pending finish blocks replacement',
    );
    await _trace({
      'event': 'r8-finish-pending',
      'input': input,
      'outcome': outcome,
      'attempts': fault.attempts,
    });
    await background.sendWorkerFinish(fault, session, result);
    // Native replies before destroying the engine. The preceding dispatched
    // record and WorkManager/ledger evidence also survive if teardown wins here.
    await _trace({
      'event': 'wake-finish-ok',
      'input': input,
      'phase': session.finishPhase.name,
      'attempts': fault.attempts,
    });
  } catch (e) {
    await _trace({
      'event': 'wake-error',
      'input': input,
      'error': e.toString(),
    });
  }
}

Future<List<Map<String, dynamic>>> _traces() async {
  final f = File('${(await _dir()).path}/m1f-join-trace.jsonl');
  if (!await f.exists()) return [];
  return [
    for (final line in await f.readAsLines())
      if (line.isNotEmpty) jsonDecode(line) as Map<String, dynamic>,
  ];
}

Future<void> _waitTrace(
  bool Function(Map<String, dynamic>) matches, {
  int seconds = 90,
}) async {
  final until = DateTime.now().add(Duration(seconds: seconds));
  while (DateTime.now().isBefore(until)) {
    if ((await _traces()).any(matches)) return;
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  throw TimeoutException('real WorkManager trace did not arrive');
}

class _FailOnceFinish extends MethodChannel {
  _FailOnceFinish() : super('com.fentanest.mysafetyreport/community_work');
  int attempts = 0;
  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    if (method == 'finish' && ++attempts == 1) {
      throw PlatformException(
        code: 'Unavailable',
        message: 'R8 before actual transport',
      );
    }
    return super.invokeMethod<T>(method, arguments);
  }
}

// Actual product AuthFencePort/core delegate with recording only. Native is the
// real MethodChannel implementation; no test SQL authority validator is copied.
class _ScopeReader implements scope_port.AuthSessionReader {
  @override
  Future<scope_port.AuthSessionIdentity?> readIdentity() async =>
      const scope_port.AuthSessionIdentity(
        owner: 'fixture-owner',
        loginInstance: 'fixture-login',
      );
}

class _ScopeSqlFence extends ProductAuthFence {
  _ScopeSqlFence(super.store, super.dbUuid);
  final captured = <scope_port.AuthTicket>[];
  final checked = <scope_port.AuthTicket>[];
  @override
  Future<scope_port.AuthTicket> captureTicket(
    scope_port.AuthSessionReader reader, {
    required AuthExecutionContext execution,
    required Map<String, Object?> scope,
  }) async {
    final ticket = await super.captureTicket(reader, execution: execution, scope: scope);
    captured.add(ticket);
    return ticket;
  }

  @override
  Future<void> checkInTx(DatabaseExecutor tx, scope_port.AuthTicket ticket, AuthWriteContext wc) {
    checked.add(ticket);
    return super.checkInTx(tx, ticket, wc);
  }
}

class _ScopeFixtureUnit extends M2Unit {
  _ScopeFixtureUnit({
    required super.engine,
    required super.protocol,
    required super.directive,
    required super.verify,
    this.beforeGate,
  });
  final Future<void> Function()? beforeGate;
  scope_port.AuthTicket? bodyTicket, dueTicket;
  @override
  Future<bool> gateAllows(SliceContext c) async {
    await beforeGate?.call();
    return super.gateAllows(c);
  }

  @override
  Future<UnitRunResult> run(
    SliceContext c,
    UnitFence f,
    List<Future<Object?>> children,
  ) {
    bodyTicket = c.auth;
    return super.run(c, f, children);
  }

  @override
  Future<OwnerDue> due(SliceContext c) async {
    dueTicket = c.auth;
    // Isolate this scope/SQL probe. Actual ticket wake is tested separately below.
    return const OwnerDue.noWake();
  }
}

class _DriverLease {
  final workDone = Completer<void>();
  final finalize = Completer<Future<void> Function()>();
  late Future<UnitOutcome<void>> actual;
}

final _drivers = <String, _DriverLease>{};

Future<String> _driver(CampaignControlClient c, String db) async {
  await c.status();
  final d = await c.enterOrCoalesceDriver(db);
  _check(d.code == 'Reserved', 'driver ${d.code}');
  final h = d.data['handle'] as String;
  final broker = OwnershipBroker.engine;
  final op = broker.adoptReservation(h, db, OpKind.driver)!;
  final lease = _DriverLease(), started = Completer<void>();
  _drivers[h] = lease;
  lease.actual = ControlExecutor(control: c, newRequestId: newUuidV4)
      .withReservedUnit<void>(
        handle: h,
        dbUuid: db,
        scope: null,
        isDriver: true,
        reserved: op,
        body: (_, _) async {
          started.complete();
          await lease.workDone.future;
        },
        finalizeDriver: (_) async {
          await (await lease.finalize.future)();
        },
      );
  unawaited(
    lease.actual.then<void>(
      (_) {},
      onError: (Object e, StackTrace st) {
        if (!started.isCompleted) started.completeError(e, st);
      },
    ),
  );
  await started.future;
  return h;
}

Future<void> _endDriver(String handle) async {
  final lease = _drivers.remove(handle)!;
  lease.finalize.complete(() async {});
  lease.workDone.complete();
  await lease.actual;
}

Future<ControlReply> _finishPlan(
  CampaignControlClient c,
  String db,
  String h,
  IntentSemantic semantic, {
  int? due,
}) async {
  final lease = _drivers.remove(h)!;
  late ControlReply reply;
  lease.finalize.complete(() async {
    final p = await c.acquirePlanner(h);
    _check(p.code == 'Granted', 'planner ${p.code}');
    final proof = OwnershipBroker.engine.quiescentDriverProof(
      OwnershipBroker.engine.active(h)!,
    )!;
    reply = await c.finishDriverWithPlan(
      handle: h,
      dbUuid: db,
      semantic: semantic,
      absDueMs: due,
      sampleNowMs: DateTime.now().millisecondsSinceEpoch,
      sampleRevision: p.data['sampleRevision'] as int,
      proof: proof,
    );
    if (confirmPlanFinish(reply.toRes())) {
      OwnershipBroker.engine.markPlanTerminal(h);
    }
  });
  lease.workDone.complete();
  await lease.actual;
  return reply;
}

Future<void> _none(String db) async {
  final c = _client();
  final h = await _driver(c, db);
  _check(
    (await _finishPlan(c, db, h, IntentSemantic.none)).code == 'Published',
    'none plan',
  );
}

Future<Map<String, Object?>> _schedule(
  String db,
  IntentSemantic semantic, {
  int? due,
}) async {
  final c = _client();
  final h = await _driver(c, db);
  final plan = await _finishPlan(c, db, h, semantic, due: due);
  _check(plan.code == 'Published', 'publish ${plan.code}');
  await c.repairPendingDeliveries();
  return (plan.data['ticket'] as Map).cast<String, Object?>();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _Offline();
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('M1f real-channel join fixture')),
      ),
    ),
  );
  final d = await _dir();
  final reportFile = File('${d.path}/m1f-join-report.json');
  final stateFile = File('${d.path}/m1f-join-state.json');
  final state = await stateFile.exists()
      ? jsonDecode(await stateFile.readAsString()) as Map<String, dynamic>
      : <String, dynamic>{};
  final report = <String, Object?>{
    'phase': state['stage'] == 'restart-ready' ? 'after' : 'before',
    'pid': pid,
    'cases': <Object?>[],
  };
  Future<void> save() =>
      reportFile.writeAsString(jsonEncode(report), flush: true);
  Future<void> test(String name, Future<void> Function() body) async {
    try {
      await body();
      (report['cases'] as List).add({'name': name, 'passed': true});
    } catch (e, st) {
      (report['cases'] as List).add({
        'name': name,
        'passed': false,
        'error': e.toString(),
        'stack': st.toString(),
      });
    }
    await save();
  }

  final calls = <Map<String, Object?>>[];
  final c = _client(calls);
  if (report['phase'] == 'before') {
    String? db;
    await test(
      'startup bootstrap uses production runner and actual native capability',
      () async {
        final initial = await c.status();
        _check(initial.code == 'Recovering', 'fresh state ${initial.code}');
        final started = Completer<void>(), release = Completer<void>();
        final running = CampaignSliceRunner(
          client: c,
          units: const [],
          dbUuid: () async => throw StateError('no body'),
          bootstrapDb: () async {
            started.complete();
            await release.future;
            return CampaignSliceWiring.ensureDbIncarnation(await _store());
          },
          wallMs: () => DateTime.now().millisecondsSinceEpoch,
          newId: newUuidV4,
        ).runBootstrap();
        await started.future;
        final b = OwnershipBroker.engine;
        final observer = b.bindWorkerSession(WorkerMode.bootstrap)!;
        final second = await CampaignSliceRunner(
          client: c,
          units: const [],
          dbUuid: () async => '',
          bootstrapDb: () async => throw StateError('observer IO'),
          wallMs: () => DateTime.now().millisecondsSinceEpoch,
          newId: newUuidV4,
        ).runBootstrap(session: observer);
        _check(
          second.completion == null && second.reason == 'bootstrap_observed',
          'same engine has live bootstrap',
        );
        _check(
          (await c.status()).code == 'Recovering',
          'pending IO not verified',
        );
        b.releaseWorkerSession(observer);
        release.complete();
        final result = await running;
        _check(result.reason == 'BootstrapReady', 'bootstrap $result');
        final st = await c.status();
        db = st.data['boundDbUuid'] as String;
        _check(
          st.data['processEpoch'] == st.data['processIncarnation'],
          'single incarnation',
        );
        state.addAll({
          'ledgerEpoch': st.data['ledgerEpoch'],
          'processEpoch': st.data['processEpoch'],
          'dbUuid': db,
        });
      },
    );
    if (db != null) {
      await test(
        'R8 B all actual channel encoders reject another driver proof while work is pending',
        () async {
          final broker = OwnershipBroker.engine;
          final a = await _driver(c, db!);
          final aop = broker.active(a)!;
          await _finishPlan(c, db!, a, IntentSemantic.none);
          final proofA = broker.quiescentDriverProof(aop)!;
          final b = await _driver(c, db!);
          final bop = broker.active(b)!;
          _check(
            broker.quiescentDriverProof(bop) == null,
            'own pending work has no proof',
          );
          final before = calls.length;
          for (final request in <Future<void> Function()>[
            () async {
              await c.finishDriverWithoutPlan(b, 'failed', proof: proofA);
            },
            () async {
              await c.finishDriverWithoutPlanIfStillLive(
                b,
                'failed',
                newUuidV4(),
                db!,
                proof: proofA,
              );
            },
            () async {
              await c.finishDriverWithPlan(
                handle: b,
                dbUuid: db!,
                semantic: IntentSemantic.none,
                sampleNowMs: 0,
                sampleRevision: 0,
                proof: proofA,
              );
            },
          ]) {
            try {
              await request();
              throw StateError('foreign proof accepted');
            } on ControlError catch (e) {
              _check(e.code == 'Invalid', 'proof rejection');
            }
          }
          _check(
            calls.length == before,
            'invalid proofs send zero channel RPCs',
          );
          final stop = await c.acquireStop(ownerId: 'r8-proof', ttlMs: 300000);
          final barrier = stop.data['barrierId'] as String,
              gen = stop.data['generation'] as int;
          _check(
            (await c.drain(
                  barrierId: barrier,
                  ownerId: 'r8-proof',
                  generation: gen,
                )).code !=
                'Drained',
            'live B remains registered',
          );
          await _endDriver(b);
          _check(
            (await c.drain(
                  barrierId: barrier,
                  ownerId: 'r8-proof',
                  generation: gen,
                )).code ==
                'Drained',
            'B own actual end drains',
          );
          await c.releaseStop(
            barrierId: barrier,
            ownerId: 'r8-proof',
            generation: gen,
          );
          await _none(db!);
        },
      );
      await test(
        'R8 A2 D66 product open is tracked before actual store Future and installation is registered by default',
        () async {
          CampaignSliceWiring.enabled = false;
          CampaignSliceWiring.invoker = null;
          final started = Completer<void>(), release = Completer<void>();
          registerM1fAuthProduct(
            openStore: () async {
              started.complete();
              await release.future;
              return _store();
            },
          );
          _check(
            AuthCommitFenceBindings.productBootstrap != null,
            'default registration',
          );
          final installing = AuthCommitFenceBindings.productBootstrap!();
          await started.future;
          final stop = await c.acquireStop(
            ownerId: 'r8-product-open',
            ttlMs: 300000,
          );
          final barrier = stop.data['barrierId'] as String,
              gen = stop.data['generation'] as int;
          _check(
            (await c.drain(
                  barrierId: barrier,
                  ownerId: 'r8-product-open',
                  generation: gen,
                )).code !=
                'Drained',
            'product open owns Running scope',
          );
          release.complete();
          await installing;
          _check(
            (await c.drain(
                  barrierId: barrier,
                  ownerId: 'r8-product-open',
                  generation: gen,
                )).code ==
                'Drained',
            'product actual end drains',
          );
          await c.releaseStop(
            barrierId: barrier,
            ownerId: 'r8-product-open',
            generation: gen,
          );
          CampaignSliceWiring.enabled = true;
          await _none(db!);
        },
      );
      await test(
        'R8 C Auth original enter replay retains actual SQL owner and closes exactly once through native channel',
        () async {
          final store = await _store();
          // Synthetic local authority; no external account/service or credential effects.
          await store.db.execute(AuthCommitFence.schema);
          await store.db.rawInsert(
            'INSERT OR REPLACE INTO auth_authority(id,format_version,db_incarnation,auth_generation,phase,owner_id,login_instance) VALUES(1,1,?,1,?,?,?)',
            [db!, 'stable', 'fixture-owner', 'fixture-login'],
          );
          await store.db.execute(
            'CREATE TABLE IF NOT EXISTS join_auth_rows(k TEXT PRIMARY KEY)',
          );
          String? permit, requestId;
          var closes = 0;
          final real = methodChannelInvoker();
          CampaignSliceWiring.invoker = (m, a) async {
            if (m == 'enterWrite') {
              permit ??= a['permitId'] as String;
              requestId ??= a['requestId'] as String;
            }
            if (m == 'actualTxnEnd') closes++;
            return real(m, a);
          };
          registerM1fAuthProduct(openStore: () async => store);
          await AuthProductLifecycle.ensureInstalled();
          final started = Completer<void>(), release = Completer<void>();
          late AuthNativeWritePort port;
          final fence = AuthCommitFence(store: store, dbUuid: db!);
          final flow = AuthCommitFenceBindings.businessUnits!.withUnit<void>(
            db!,
            (context) async {
              port = context.port;
              final ticket = await fence.captureTicket(
                readSession: () async => const ExternalAuthSession(
                  ownerId: 'fixture-owner',
                  loginInstance: 'fixture-login',
                  usable: true,
                ),
                execution: context,
              );
              await fence.withAuthWrite(
                ticket: ticket,
                action: (tx, _) async {
                  started.complete();
                  await release.future;
                  await tx.insert('join_auth_rows', {'k': 'one'});
                },
              );
            },
          );
          unawaited(
            flow.then<void>(
              (_) {},
              onError: (Object e, StackTrace st) {
                if (!started.isCompleted) started.completeError(e, st);
              },
            ),
          );
          await started.future;
          final owner = OwnershipBroker.engine.active(permit!);
          final observed = await port.enterWrite(permit!, requestId!);
          _check(
            observed.grant == AuthNativeGrant.observed,
            'replay is observation',
          );
          _check(
            identical(owner, OwnershipBroker.engine.active(permit!)),
            'original owner retained',
          );
          final stop = await c.acquireStop(ownerId: 'r8-auth', ttlMs: 300000);
          final barrier = stop.data['barrierId'] as String,
              gen = stop.data['generation'] as int;
          _check(
            (await c.drain(
                  barrierId: barrier,
                  ownerId: 'r8-auth',
                  generation: gen,
                )).code ==
                'Timeout',
            'SQL actual still InUse',
          );
          release.complete();
          await flow;
          _check(closes == 1, 'one original owner close');
          _check(
            OwnershipBroker.engine.active(permit!) == null,
            'closed after actual SQL',
          );
          _check(
            (await c.drain(
                  barrierId: barrier,
                  ownerId: 'r8-auth',
                  generation: gen,
                )).code ==
                'Drained',
            'closed SQL drains',
          );
          await c.releaseStop(
            barrierId: barrier,
            ownerId: 'r8-auth',
            generation: gen,
          );
          CampaignSliceWiring.invoker = null;
          await _none(db!);
        },
      );
      await test(
        'M2 final six-key ticket runs actual slice/SQL/permit and keeps its original object through release',
        () async {
          final store = await _store();
          final dataset = 'a' * 64;
          final context = <String, Object?>{
            'contributor_fingerprint': 'join-fp',
            'dataset_key': dataset,
            'connection_id': 'join-connection',
            'writer_epoch': 7,
            'consent_grant_id': 'join-g1',
            'policy_version': 'p1',
            'consent_text_sha256': 's1',
            'source_app': 'safetyreport-mobile',
            'source_mode': 'standalone',
          };
          await store.setContext(context);
          await store.setMeta('local_dataset_id', 'join-local');
          await ConsentCatchup(store).schedule(context);
          final fence = _ScopeSqlFence(store, db!), reader = _ScopeReader();
          final directive = catchup.CatchupDirective(
            key: CampaignRunKey(
              accountId: 'fixture-owner',
              datasetKey: dataset,
              localDatasetId: 'join-local',
              generation: 1,
            ),
            status: const CampaignStatusInput(
              generation: 1,
              state: 'pending',
              operation: 'collect',
              uploadAllowed: 'allowed',
            ),
          );
          final unit = _ScopeFixtureUnit(
            engine: m2.CatchupEngine(
              store: store,
              fence: fence,
              sessionReader: reader,
            ),
            protocol: () async => catchup.CatchupProtocol.v3,
            directive: () async => directive,
            verify: () async => true,
          );
          final first = calls.length;
          final result = await CampaignSliceRunner(
            client: c,
            units: [NetworkGatedUnit(UploadPauseGate(unit, () async => false))],
            dbUuid: () async => db!,
            localDbUuid: () => CampaignSliceWiring.readDbIncarnation(store),
            authFence: fence,
            sessionReader: reader,
            wallMs: () => DateTime.now().millisecondsSinceEpoch,
            newId: newUuidV4,
          ).runSlice('foreground');
          _check(result.status == SliceStatus.ran, 'M2 final slice $result');
          _check(
            unit.last != null && unit.last!.trace.contains('G15'),
            'real M2 stage and lease reached',
          );
          _check(fence.captured.length == 1, 'no G4 or planning recapture');
          final pin = fence.captured.single;
          _check(
            jsonEncode(pin.scope) ==
                jsonEncode({
                  'fingerprint': 'join-fp',
                  'dataset': dataset,
                  'local': 'join-local',
                  'connection': 'join-connection',
                  'epoch': 7,
                  'grant': 'join-g1',
                }),
            'six canonical scope keys',
          );
          _check(
            identical(pin, unit.bodyTicket) && identical(pin, unit.dueTicket),
            'same unit pin in body and due',
          );
          _check(
            fence.checked.isNotEmpty &&
                fence.checked.every((t) => identical(t, pin)),
            'init/lease/release keep original full ticket',
          );
          _check(
            (await store.db.query('leases')).isEmpty,
            'healthy current lease released',
          );
          _check(
            calls.skip(first).any((x) => x['method'] == 'beginWrite'),
            'real native SQL permit',
          );
          await _trace({
            'event': 'm2-six-key-ticket',
            'scope': pin.scope,
            'captures': fence.captured.length,
            'checks': fence.checked.length,
            'result': result.status.name,
          });
        },
      );
      await test(
        'M2 final rejects changed scope after slice pin with zero native write or fresh ticket',
        () async {
          final store = await _store();
          final fence = _ScopeSqlFence(store, db!), reader = _ScopeReader();
          final unit = _ScopeFixtureUnit(
            engine: m2.CatchupEngine(
              store: store,
              fence: fence,
              sessionReader: reader,
            ),
            protocol: () async => catchup.CatchupProtocol.v3,
            directive: () async => null,
            verify: () async => true,
            beforeGate: () =>
                store.setMeta('local_dataset_id', 'changed-after-pin'),
          );
          final first = calls.length;
          final result = await CampaignSliceRunner(
            client: c,
            units: [unit],
            dbUuid: () async => db!,
            localDbUuid: () => CampaignSliceWiring.readDbIncarnation(store),
            authFence: fence,
            sessionReader: reader,
            wallMs: () => DateTime.now().millisecondsSinceEpoch,
            newId: newUuidV4,
          ).runSlice('foreground');
          _check(
            result.trace.contains('stop:U-M2') &&
                unit.last?.reason == 'stale_auth',
            'G4 rejects stale pinned scope',
          );
          _check(
            fence.captured.length == 1 &&
                fence.captured.single.scope['local'] == 'join-local',
            'original scope retained',
          );
          _check(
            fence.checked.isEmpty &&
                !calls.skip(first).any((x) => x['method'] == 'beginWrite'),
            'rejected before guarded SQL/permit',
          );
          await store.setMeta('local_dataset_id', 'join-local');
          await _trace({
            'event': 'm2-rejected-scope',
            'reason': unit.last!.reason,
            'captures': fence.captured.length,
            'writes': 0,
          });
        },
      );
      await test(
        'real permit remains open until actual Future settles',
        () async {
          final store = await _store();
          await store.db.execute(
            'CREATE TABLE IF NOT EXISTS join_rows(id INTEGER PRIMARY KEY, value TEXT)',
          );
          final h = await _driver(c, db!);
          final executor = ControlExecutor(control: c, newRequestId: newUuidV4);
          final committed = Completer<void>(), released = Completer<void>();
          final actual = executor.withUnit(
            unit: 'U-N',
            dbUuid: db!,
            scope: const {},
            parent: h,
            body: (f, children) async {
              return executor.withWrite(f, () async {
                await store.transaction(
                  (tx) => tx.insert('join_rows', {'value': 'actual-channel'}),
                );
                committed.complete();
                await released.future;
                return 1;
              });
            },
          );
          unawaited(
            actual.then<void>(
              (_) {},
              onError: (Object e, StackTrace st) {
                if (!committed.isCompleted) committed.completeError(e, st);
              },
            ),
          );
          await committed.future.timeout(const Duration(seconds: 30));
          final b = await c.acquireStop(ownerId: 'join-permit', ttlMs: 300000);
          Map<String, dynamic> bargs() => {
            'barrierId': b.data['barrierId'] as String,
            'generation': b.data['generation'] as int,
          };
          final b0 = bargs();
          _check(
            (await c.drain(
                  barrierId: b0['barrierId'],
                  ownerId: 'join-permit',
                  generation: b0['generation'],
                )).code ==
                'Timeout',
            'drain must see actual future',
          );
          released.complete();
          _check((await actual).didRun, 'unit actually ran');
          await _endDriver(h);
          _check(
            (await c.drain(
                  barrierId: b0['barrierId'],
                  ownerId: 'join-permit',
                  generation: b0['generation'],
                )).code ==
                'Drained',
            'actual end drains',
          );
          await c.releaseStop(
            barrierId: b0['barrierId'],
            ownerId: 'join-permit',
            generation: b0['generation'],
          );
          _check(
            (await store.db.rawQuery(
                  'SELECT count(*) n FROM join_rows',
                )).single['n'] ==
                1,
            'one real SQL effect',
          );
          await _none(db!);
        },
      );
      await test(
        'real warm campaign ticket enters another engine and finishes',
        () async {
          final ticket = await _schedule(db!, IntentSemantic.ready);
          await _waitTrace(
            (e) =>
                e['event'] == 'wake-dispatched' &&
                (e['input'] as Map?)?['run_id'] == ticket['requestUuid'],
          );
          final trace = (await _traces()).firstWhere(
            (e) =>
                e['event'] == 'wake-ready' &&
                (e['input'] as Map?)?['run_id'] == ticket['requestUuid'],
          );
          final ready = (trace['input'] as Map)['campaignControl'] as Map;
          _check(ready['handle'] is String, 'native Reserved handle');
          _check(
            ready['engineId'] != (await c.status()).data['engineId'],
            'separate headless engine',
          );
          _check(
            ready['processEpoch'] == state['processEpoch'],
            'same process incarnation',
          );
          await Future<void>.delayed(const Duration(seconds: 1));
          await _none(db!);
        },
      );
      await test(
        'same Dart client follows explicit completed DB reset for a new driver',
        () async {
          final before = db!;
          final b = await c.acquireStop(ownerId: 'join-reset', ttlMs: 300000);
          final barrier = b.data['barrierId'] as String,
              gen = b.data['generation'] as int;
          final p = await c.beginProtected(
            barrierId: barrier,
            ownerId: 'join-reset',
            generation: gen,
            dbUuid: before,
            kind: 'db_reset',
          );
          final permit = p.data['permitId'] as String;
          _check((await c.enterProtected(permit)).grant, 'reset grant');
          final after = newUuidV4();
          await c.dbResetBegin(permit, after);
          await (await _store()).setMeta('db_incarnation', after);
          await c.dbResetComplete(permit, after);
          await c.closeProtected(permit);
          await c.releaseStop(
            barrierId: barrier,
            ownerId: 'join-reset',
            generation: gen,
          );
          db = after;
          state['dbUuid'] = after;
          final st = await c.status();
          _check(st.data['boundDbUuid'] == after, 'native changed binding');
          final h = await _driver(c, after);
          try {
            final grant = await c.beginWrite(h, newUuidV4());
            _check(
              grant.status == 'Granted',
              'new binding write ${grant.status}',
            );
            await c.abandonWrite(grant.data['permitId'] as String, newUuidV4());
          } on ControlError catch (e) {
            final arg = calls.lastWhere(
              (x) => x['method'] == 'beginWrite',
            )['args'];
            await _trace({
              'event': 'contract-finding',
              'side': 'Dart',
              'method': 'beginWrite',
              'error': e.code,
              'nativeBoundDb': after,
              'sent': arg,
            });
            rethrow;
          } finally {
            await _endDriver(h);
            await _none(after);
          }
        },
      );
      await test(
        'prepare persistent ticket and in-use permit for actual process death',
        () async {
          final current =
              (await _client().status()).data['boundDbUuid'] as String;
          db = current;
          final ticket = await _schedule(
            current,
            IntentSemantic.at,
            due: DateTime.now().millisecondsSinceEpoch + 20000,
          );
          final leak = _client();
          final h = await _driver(leak, current);
          final permit = await leak.beginWrite(h, newUuidV4());
          final id = permit.data['permitId'] as String;
          _check(
            (await leak.enterWrite(id, newUuidV4())).data['grant'] == true,
            'staged InUse',
          );
          var malformedBodies = 0;
          final real = methodChannelInvoker();
          final malformed = CampaignControlClient((m, a) async {
            final response = await real(m, a);
            if (m == 'enterUnit' && response?['grant'] == true) {
              return {...response!, 'replayed': 'not-a-bool'};
            }
            return response;
          }, newRequestId: newUuidV4);
          await malformed.status();
          final denied =
              await ControlExecutor(
                control: malformed,
                newRequestId: newUuidV4,
              ).withUnit<void>(
                unit: 'U-N',
                dbUuid: current,
                scope: null,
                parent: h,
                body: (_, _) async {
                  malformedBodies++;
                },
              );
          _check(
            !denied.didRun &&
                malformedBodies == 0 &&
                denied.grant == 'ProtocolUnknown',
            'R8 malformed actual-channel reply executes zero body',
          );
          await _trace({
            'event': 'r8-wire-malformed',
            'bodyCount': malformedBodies,
            'result': denied.grant,
          });
          state.addAll({
            'stage': 'restart-ready',
            'ticket': ticket,
            'oldHandle': h,
            'oldPermit': id,
            'dbUuid': current,
            'beforePid': pid,
          });
          await stateFile.writeAsString(jsonEncode(state), flush: true);
        },
      );
    }
  } else {
    await test(
      'actual process restart preserves ledger DB identity and business SQL',
      () async {
        final st = await c.status();
        _check(
          st.data['ledgerEpoch'] == state['ledgerEpoch'],
          'same durable ledger epoch',
        );
        _check(
          st.data['processEpoch'] != state['processEpoch'],
          'actual new process incarnation',
        );
        _check(st.data['boundDbUuid'] == state['dbUuid'], 'bound DB survives');
        final recovery = st.data['lastRecovery'] as Map;
        _check((recovery['permits'] as int) > 0, 'old permit recovered');
        final rows = await (await _store()).db.rawQuery(
          'SELECT count(*) n FROM join_rows',
        );
        _check(rows.single['n'] == 1, 'committed SQL survives');
        try {
          await c.enterWrite(state['oldPermit'] as String, newUuidV4());
          throw StateError('old process grant reused');
        } on ControlError catch (e) {
          _check(
            e.code == 'Foreign' || e.code == 'Stale',
            'old permit ${e.code}',
          );
        }
        report['nativeStatus'] = st.data;
      },
    );
    await test(
      'cold ticket bootstrap finishes and same UUID later claims business engine',
      () async {
        final uuid = (state['ticket'] as Map)['requestUuid'];
        await _waitTrace(
          (e) =>
              e['event'] == 'wake-ready' &&
              (e['input'] as Map?)?['run_id'] == uuid &&
              (e['input'] as Map?)?['campaignBootstrap'] == true,
          seconds: 120,
        );
        await _waitTrace(
          (e) =>
              e['event'] == 'wake-ready' &&
              (e['input'] as Map?)?['run_id'] == uuid &&
              ((e['input'] as Map?)?['campaignControl'] as Map?)?['handle']
                  is String,
          seconds: 120,
        );
        final errors = (await _traces())
            .where(
              (e) =>
                  e['event'] == 'wake-error' &&
                  (e['input'] as Map?)?['run_id'] == uuid,
            )
            .toList();
        _check(errors.isEmpty, 'wake errors $errors');
        await Future<void>.delayed(const Duration(seconds: 1));
        await _none(state['dbUuid'] as String);
      },
    );
  }
  report['calls'] = calls;
  report['done'] = true;
  await save();
}
