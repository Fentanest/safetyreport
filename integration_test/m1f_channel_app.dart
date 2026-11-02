// Test-only real-channel APK. No fake native, no accounts or external HTTP.
// Build only with SR_TEST_APPLICATION_ID=com.fentanest.mysafetyreport.m1fjoinprobe.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/community/community_store.dart';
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
    final outcome = await background.dispatchCampaignWake(
      input!,
      openStore: _store,
    );
    await _trace({
      'event': 'wake-dispatched',
      'input': input,
      'outcome': outcome,
    });
    await work.invokeMethod<void>('finish', {
      'outcome': outcome,
      'resourcesEnded': true,
    });
    // Native replies before destroying the engine. The preceding dispatched
    // record and WorkManager/ledger evidence also survive if teardown wins here.
    await _trace({'event': 'wake-finish-ok', 'input': input});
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

Future<String> _driver(CampaignControlClient c, String db) async {
  await c.status();
  final d = await c.enterOrCoalesceDriver(db);
  _check(d.code == 'Reserved', 'driver ${d.code}');
  final h = d.data['handle'] as String;
  _check(
    (await c.enterUnit(h, newUuidV4())).data['grant'] == true,
    'driver first enter',
  );
  return h;
}

Future<ControlReply> _finishPlan(
  CampaignControlClient c,
  String db,
  String h,
  IntentSemantic semantic, {
  int? due,
}) async {
  final p = await c.acquirePlanner(h);
  _check(p.code == 'Granted', 'planner ${p.code}');
  return c.finishDriverWithPlan(
    handle: h,
    dbUuid: db,
    semantic: semantic,
    absDueMs: due,
    sampleNowMs: DateTime.now().millisecondsSinceEpoch,
    sampleRevision: p.data['sampleRevision'] as int,
  );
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
        final result = await CampaignSliceRunner(
          client: c,
          units: const [],
          dbUuid: () async => throw StateError('no body'),
          bootstrapDb: () async =>
              CampaignSliceWiring.ensureDbIncarnation(await _store()),
          wallMs: () => DateTime.now().millisecondsSinceEpoch,
          newId: newUuidV4,
        ).runBootstrap();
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
          await c.finishDriverWithoutPlan(h, 'stopped');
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
            await c.abandonWrite(grant.data['permitId'] as String);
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
            await c.finishDriverWithoutPlan(h, 'stopped');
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
