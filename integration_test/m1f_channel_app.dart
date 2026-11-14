// Test-only real-channel APK. No fake native, no accounts or external HTTP.
// Build only with SR_TEST_APPLICATION_ID=com.fentanest.mysafetyreport.m1fjoinprobe.
//
// Typed v2 probe: retained bootstrap -> auth preparation/business unit ->
// actual write/end, plus worker owned completion. Retired vehicles
// (campaign slice runner, planner/plan, campaign wakes, v1 FakeNative) are
// gone on purpose; their requirements moved to the typed paths below.
// Original text is preserved in m1f_channel_app.dart.reference.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/services/bundled_sqlite.dart';
import 'package:safetyreport/services/native_work_scheduler.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import 'package:safetyreport/services/retired_community_work.dart';
import 'package:workmanager/workmanager.dart' show ExistingWorkPolicy;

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

int _opens = 0;
CommunityStore? _lastStore;
Future<CommunityStore> _store() async {
  await BundledSqlite.initialize();
  final d = await _dir();
  _opens++;
  _lastStore = await CommunityStore.open(path: '${d.path}/m1f-join-business.db');
  return _lastStore!;
}

void _check(bool condition, String message) {
  if (!condition) throw StateError(message);
}

/// Real transport invoker with observation only: every call is delegated to
/// the actual MethodChannel; nothing is stubbed, forged, or replayed.
class _CountingInvoker {
  _CountingInvoker() : real = controlV2MethodChannelInvoker();
  final ControlV2Invoker real;
  final List<Map<String, Object?>> calls = [];
  int nativeCalls = 0;
  final nonceBusiness = <String, String>{};
  final nonceConsumer = <String, String>{};
  final executes = <Map<String, String>>[];
  Future<Map<Object?, Object?>?> call(
    String method,
    Map<String, Object?> args,
  ) async {
    nativeCalls++;
    String? business;
    final command = args['command'];
    if (command is Map && command['businessMethod'] is String) {
      business = command['businessMethod'] as String;
    }
    calls.add({'method': method, 'business': business});
    if (method == 'stageRequest') {
      final nonce = _ticketNonce(args);
      final ticket = args['ticket'];
      if (nonce != null && business != null) {
        nonceBusiness[nonce] = business;
        if (ticket is Map && ticket['consumerOwner'] is String) {
          nonceConsumer[nonce] = ticket['consumerOwner'] as String;
        }
      }
    }
    if (method == 'executeRequest') {
      final nonce = _handleNonce(args);
      if (nonce != null && nonceBusiness.containsKey(nonce)) {
        executes.add({
          'nonce': nonce,
          'business': nonceBusiness[nonce]!,
          'consumer': nonceConsumer[nonce] ?? '',
        });
      }
    }
    return real(method, args);
  }
}

CampaignControlClient _client(_CountingInvoker counting, {OwnershipBroker? broker}) {
  return CampaignControlClient(
    counting.call,
    newRequestId: controlV2NewNonce,
    broker: broker,
  );
}

class _WorkerChannel extends MethodChannel {
  _WorkerChannel() : super('com.fentanest.mysafetyreport/community_work');
  int finishCalls = 0;
  final finishPackets = <Map<String, Object?>>[];
  var loseFinishOnce = false;
  @override
  Future<T?> invokeMethod<T>(String method, [dynamic arguments]) async {
    if (method == 'finish') {
      finishCalls++;
      finishPackets.add(Map<String, Object?>.from(arguments as Map));
      final reply = await super.invokeMethod<T>(method, arguments);
      if (loseFinishOnce) {
        loseFinishOnce = false;
        throw PlatformException(code: 'test_delivery_lost');
      }
      return reply;
    }
    return super.invokeMethod<T>(method, arguments);
  }
}

/// The real worker entrypoint. Only a native worker engine hosts the
/// `community_work` handler, so this runs only when WorkManager starts such an
/// engine for a non-retired task. It drives the full owned-completion protocol
/// directly (ready → observe → bind → real work → finish) and records every
/// value to the shared trace/report files, which is the only channel back to
/// the foreground test process.
///
/// Requires the new Kotlin (`hotfix/2.7.x-ledger-kotlin@7ab34e01`): its ready
/// answers the contract `workerReadyReply` (`completionSession` +
/// `controlBinding`). With the old native short reply (`{task, run_id}` only)
/// `observeWorkerReady` throws `required at $.completionSession` and no case
/// below passes — by design, not weakened.
@pragma('vm:entry-point')
Future<void> communityBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _Offline();
  final d = await _dir();
  final reportFile = File('${d.path}/m1f-join-worker-report.json');
  final report = <String, Object?>{'phase': 'worker', 'cases': <Object?>[]};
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

  final workerChannel = _WorkerChannel();
  final broker = OwnershipBroker.engine;
  var dbUuid = '';
  try {
    final rawReady =
        await workerChannel.invokeMapMethod<String, Object?>('ready', null);
    await _trace({'event': 'worker-started', 'ready': rawReady});
    await test('worker ready carries the contract session', () async {
      _check(rawReady != null, 'native ready answered');
      broker.observeWorkerReady(rawReady!);
      final binding = broker.nativeCompletionBinding;
      _check(binding != null, 'native binding observed');
      _check(!binding!.hasControlScope, 'no scope before work');
    });
    final session = broker.bindWorkerSession(WorkerMode.legacy)!;
    try {
      await test('worker bootstrap and write run on the worker root', () async {
        var opens = 0;
        final boot = await AuthControlBootstrap(
          client: CampaignControlClient(
            controlV2MethodChannelInvoker(),
            newRequestId: controlV2NewNonce,
            broker: broker,
          ),
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            opens++;
            final store = await _store();
            return AuthControlWiring.ensureDbIncarnation(store);
          },
        ).run();
        if (boot.status != ControlBootstrapStatus.ran) {
          throw StateError('worker bootstrap $boot');
        }
        _check(opens == 1, 'worker opens one store');
        final st = await CampaignControlClient(
          controlV2MethodChannelInvoker(),
          newRequestId: controlV2NewNonce,
          broker: broker,
        ).status();
        dbUuid = st.data['boundDbUuid'] as String;
        var bodies = 0;
        final store = await _store();
        await store.db.execute(AuthCommitFence.schema);
        await store.db.rawInsert(
          'INSERT OR REPLACE INTO auth_authority(id,format_version,db_incarnation,auth_generation,phase,owner_id,login_instance) VALUES(1,1,?,1,?,?,?)',
          [dbUuid, 'stable', 'worker-owner', 'worker-login'],
        );
        await store.db.execute(
          'CREATE TABLE IF NOT EXISTS join_auth_rows(k TEXT PRIMARY KEY)',
        );
        await store.setMeta('local_dataset_id', 'worker-local');
        await store.setContext({
          'contributor_fingerprint': 'worker-fp',
          'dataset_key': 'w' * 64,
          'connection_id': 'worker-connection',
          'writer_epoch': 7,
          'consent_grant_id': 'worker-g1',
          'policy_version': 'p1',
          'consent_text_sha256': 's1',
          'source_app': 'safetyreport-mobile',
          'source_mode': 'standalone',
        });
        bindWorkerSharing();
        await M1fAuthBusinessUnits(
          client: CampaignControlClient(
            controlV2MethodChannelInvoker(),
            newRequestId: controlV2NewNonce,
            broker: broker,
          ),
          newId: controlV2NewNonce,
        ).withUnit<void>(dbUuid, (execution) async {
          final fence = AuthCommitFence(store: store, dbUuid: dbUuid);
          final ticket = await fence.captureTicket(
            readSession: () async => const ExternalAuthSession(
              ownerId: 'worker-owner',
              loginInstance: 'worker-login',
              usable: true,
            ),
            execution: execution,
          );
          await fence.withAuthWrite(
            ticket: ticket,
            action: (tx, _) async {
              bodies++;
              await tx.insert('join_auth_rows', {
                'k': 'worker-${controlV2NewNonce()}',
              });
            },
          );
        });
        _check(bodies == 1, 'worker body ran once');
        _check(
          broker.nativeCompletionBinding?.hasControlScope == true,
          'scope bound after work',
        );
      });
      await test('worker owned finish sends the closed scope', () async {
        workerChannel.loseFinishOnce = true;
        final result = await sendWorkerFinish(
          workerChannel,
          session,
          const OwnedDispatchOutcome('executed'),
          broker: broker,
        );
        _check(result == OwnedWorkerFinishState.sent, 'owned finish sent');
        _check(session.finishSent, 'finish recorded on the session');
        _check(
          workerChannel.finishCalls == 2,
          'lost reply retried once (${workerChannel.finishCalls})',
        );
        _check(
          workerChannel.finishPackets.length == 2 &&
              jsonEncode(workerChannel.finishPackets[0]) ==
                  jsonEncode(workerChannel.finishPackets[1]),
          'same completion packet retried',
        );
        final again = await sendWorkerFinish(
          workerChannel,
          session,
          const OwnedDispatchOutcome('executed'),
          broker: broker,
        );
        _check(
          again == OwnedWorkerFinishState.sent &&
              workerChannel.finishCalls == 2,
          'late resend makes no new call',
        );
      });
      await test('replaced session finishes nothing', () async {
        final next = broker.bindWorkerSession(WorkerMode.legacy)!;
        try {
          final stale = await sendWorkerFinish(
            workerChannel,
            session,
            const OwnedDispatchOutcome('executed'),
            broker: broker,
          );
          _check(
            stale == OwnedWorkerFinishState.observer &&
                workerChannel.finishCalls == 2,
            'replaced session is a stranger',
          );
        } finally {
          broker.releaseWorkerSession(next);
        }
      });
      await test('legacy bool finish is rejected', () async {
        Object? error;
        try {
          await workerChannel.invokeMethod('finish', {
            'outcome': 'executed',
            'resourcesEnded': true,
          });
        } catch (e) {
          error = e;
        }
        _check(
          error is PlatformException && error.code == 'CompletionRequired',
          'legacy finish rejected ($error)',
        );
      });
      await test('related store closed by the owned finish', () async {
        _check(
          _lastStore != null && !_lastStore!.db.isOpen,
          'worker store closed',
        );
      });
    } finally {
      broker.releaseWorkerSession(session);
    }
  } catch (e, st) {
    await _trace({
      'event': 'worker-fatal',
      'error': e.toString(),
      'stack': st.toString(),
    });
  }
  final cases = report['cases'] as List;
  final passed = cases.where((c) => (c as Map)['passed'] == true).length;
  await _trace({
    'event': 'worker-done',
    'passed': passed,
    'failed': cases.length - passed,
    'finishCalls': workerChannel.finishCalls,
  });
  await save();
}

void bindWorkerSharing() {
  AuthControlSharing.bind(
    service: Object(),
    mayQueryServer: () async => true,
    isSharingActive: () async => true,
  );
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
  throw TimeoutException('expected probe trace did not arrive');
}

/// Fault wrappers observe stageRequest to learn which intent nonce belongs to
/// which business method, then act only on the matching executeRequest.
/// The actual native reply is always received first; only delivery is lost,
/// or (in the explicit malformed case) the delivered copy is misshaped.
String? _stagedBusiness(Map<String, Object?> args) {
  final command = args['command'];
  if (command is Map && command['businessMethod'] is String) {
    return command['businessMethod'] as String;
  }
  return null;
}

String? _ticketNonce(Map<String, Object?> args) {
  final ticket = args['ticket'];
  if (ticket is Map && ticket['intentNonce'] is String) {
    return ticket['intentNonce'] as String;
  }
  return null;
}

String? _handleNonce(Map<String, Object?> args) {
  final handle = args['handle'];
  if (handle is Map && handle['intentNonce'] is String) {
    return handle['intentNonce'] as String;
  }
  return null;
}

/// Post-reply loss injector: the actual native reply is received first, then
/// delivery alone is lost. Replies are never forged or reshaped here (the
/// malformed-reply case below is a separate, explicit negative).
class _LoseOnceAfterReply {
  _LoseOnceAfterReply(this.inner, {required this.business});
  final _CountingInvoker inner;
  final String business;
  var losses = 0;
  final consumerByNonce = <String, String>{};
  final attempts = <Map<String, String>>[];
  Future<Map<Object?, Object?>?> call(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest') {
      final nonce = _ticketNonce(args);
      final ticket = args['ticket'];
      if (nonce != null &&
          _stagedBusiness(args) == business &&
          ticket is Map &&
          ticket['consumerOwner'] is String) {
        consumerByNonce[nonce] = ticket['consumerOwner'] as String;
      }
    }
    final reply = await inner.call(method, args);
    if (method == 'executeRequest') {
      final nonce = _handleNonce(args);
      final consumer = nonce == null ? null : consumerByNonce[nonce];
      if (nonce != null && consumer != null) {
        attempts.add({'nonce': nonce, 'consumer': consumer});
        if (losses > 0) {
          losses--;
          throw StateError('delivery_lost_after_actual_native');
        }
      }
    }
    return reply;
  }
}

/// Synthetic local fixture rows for the auth fence (owner/session/scope).
/// This is app SQLite test data, not a product path and not native state:
/// native state is created only by real bootstrap calls.
Future<void> _prepareAuthRows(CommunityStore store, String db) async {
  await store.db.execute(AuthCommitFence.schema);
  await store.db.rawInsert(
    'INSERT OR REPLACE INTO auth_authority(id,format_version,db_incarnation,auth_generation,phase,owner_id,login_instance) VALUES(1,1,?,1,?,?,?)',
    [db, 'stable', 'fixture-owner', 'fixture-login'],
  );
  await store.db.execute(
    'CREATE TABLE IF NOT EXISTS join_auth_rows(k TEXT PRIMARY KEY)',
  );
  await store.setMeta('local_dataset_id', 'join-local');
  await store.setContext({
    'contributor_fingerprint': 'join-fp',
    'dataset_key': 'd' * 64,
    'connection_id': 'join-connection',
    'writer_epoch': 7,
    'consent_grant_id': 'join-g1',
    'policy_version': 'p1',
    'consent_text_sha256': 's1',
    'source_app': 'safetyreport-mobile',
    'source_mode': 'standalone',
  });
}

Future<AuthTicket> _capture(
  CommunityStore store,
  String db,
  AuthExecutionContext execution,
) {
  final fence = AuthCommitFence(store: store, dbUuid: db);
  return fence.captureTicket(
    readSession: () async => const ExternalAuthSession(
      ownerId: 'fixture-owner',
      loginInstance: 'fixture-login',
      usable: true,
    ),
    execution: execution,
  );
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = _Offline();
  runApp(
    const MaterialApp(
      home: Scaffold(
        body: Center(child: Text('M1f typed v2 real-channel fixture')),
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

  final counting = _CountingInvoker();
  final broker = OwnershipBroker.engine;
  final c = _client(counting, broker: broker);
  const sharing = Object();
  void bindSharing({required bool active}) {
    AuthControlSharing.bind(
      service: sharing,
      mayQueryServer: () async => true,
      isSharingActive: () async => active,
    );
  }

  if (report['phase'] == 'before') {
    String? db;
    await test(
      'typed bootstrap reaches Ready with one store open',
      () async {
        bindSharing(active: true);
        final initial = await c.status();
        _check(initial.code == 'Recovering', 'fresh state ${initial.code}');
        final before = _opens;
        final result = await AuthControlBootstrap(
          client: c,
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            final store = await _store();
            return AuthControlWiring.ensureDbIncarnation(store);
          },
        ).run();
        _check(result.status == ControlBootstrapStatus.ran, 'bootstrap $result');
        _check(_opens == before + 1, 'exactly one store open');
        final st = await c.status();
        _check(st.code == 'Ready', 'bootstrap Ready ${st.code}');
        db = st.data['boundDbUuid'] as String?;
        _check(db != null && db!.isNotEmpty, 'native bound DB present');
        _check(broker.pendingCleanups.isEmpty, 'no pending cleanups');
        _check(c.transport.pendingCount == 0, 'transport settled');
        state.addAll({
          'ledgerEpoch': st.data['ledgerEpoch'],
          'processEpoch': st.data['processEpoch'],
          'dbUuid': db,
        });
      },
    );
    if (db != null) {
      final currentDb = db!;
      await test(
        'auth business unit writes once with the original ticket',
        () async {
          bindSharing(active: true);
          final store = await _store();
          await _prepareAuthRows(store, currentDb);
          final beforeRows = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          final beforeCalls = counting.nativeCalls;
          final window = counting.executes.length;
          AuthTicket? seen;
          await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
              .withUnit<void>(currentDb, (execution) async {
                final ticket = await _capture(store, currentDb, execution);
                seen = ticket;
                final fence = AuthCommitFence(store: store, dbUuid: currentDb);
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    await tx.insert('join_auth_rows', {
                      'k': 'one-${controlV2NewNonce()}',
                    });
                  },
                );
              });
          _check(seen != null, 'ticket captured');
          _check(seen!.dbUuid == currentDb, 'ticket bound to current DB');
          final afterRows = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(afterRows == beforeRows + 1, 'one real SQL effect');
          _check(counting.nativeCalls > beforeCalls, 'real native permits used');
          _check(
            counting.calls
                .where((x) => x['business'] == 'beginWrite')
                .isNotEmpty,
            'real beginWrite permit',
          );
          _check(
            counting.calls
                .where((x) => x['business'] == 'actualTxnEnd')
                .isNotEmpty,
            'real actual end',
          );
          for (final business in ['beginWrite', 'enterWrite', 'actualTxnEnd']) {
            final nonces = {
              for (final e in counting.executes.sublist(window))
                if (e['business'] == business) e['nonce']!,
            };
            _check(
              nonces.length == 1,
              'one $business intent per owner (${nonces.length})',
            );
          }
          _check(broker.pendingCleanups.isEmpty, 'no pending cleanups');
          _check(c.transport.pendingCount == 0, 'transport settled');
        },
      );
      await test(
        'denied sharing and replaced DB run zero body with zero new permits',
        () async {
          final store = await _store();
          final rowsBefore = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          final opensBefore = _opens;
          bindSharing(active: false);
          final deniedCalls = counting.nativeCalls;
          var bodies = 0;
          try {
            await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
                .withUnit<void>(currentDb, (_) async {
                  bodies++;
                });
            throw StateError('denied sharing must not run');
          } on AuthFenceWait catch (e) {
            _check(e.code == 'sharing_not_allowed', 'denied ${e.code}');
          }
          _check(bodies == 0, 'denied body zero');
          _check(
            counting.nativeCalls == deniedCalls,
            'denied sharing makes zero native calls',
          );
          bindSharing(active: true);
          final writeCallsBefore = counting.calls.length;
          try {
            await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
                .withUnit<void>(controlV2NewNonce(), (_) async {
                  bodies++;
                });
            throw StateError('replaced DB must not run');
          } on AuthFenceWait catch (e) {
            _check(e.code == 'db_replaced', 'replaced ${e.code}');
          }
          _check(bodies == 0, 'replaced body zero');
          final rowsAfter = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(rowsAfter == rowsBefore, 'no SQL from denied runs');
          _check(
            counting.calls
                .sublist(writeCallsBefore)
                .where(
                  (x) =>
                      x['business'] == 'beginWrite' ||
                      x['business'] == 'enterWrite',
                )
                .isEmpty,
            'no fresh permits for denied runs',
          );
          _check(
            _opens == opensBefore,
            'denied runs open zero stores',
          );
          _check(broker.pendingCleanups.isEmpty, 'no pending cleanups');
        },
      );
      await test(
        'scope changed after pin is rejected before the write body',
        () async {
          // Native has no auth-scope verdict (no scope concept in
          // CampaignControl/CampaignLedger); the pin is verified by Dart's
          // in-tx fence (requireAuthInTx, scope_changed). The permit
          // lifecycle still completes normally around the guard.
          bindSharing(active: true);
          final store = await _store();
          final rowsBefore = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          final window = counting.executes.length;
          var bodies = 0;
          Object? error;
          await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
              .withUnit<void>(currentDb, (execution) async {
                final ticket = await _capture(store, currentDb, execution);
                await store.setMeta('local_dataset_id', 'changed-after-pin');
                try {
                  final fence = AuthCommitFence(
                    store: store,
                    dbUuid: currentDb,
                  );
                  await fence.withAuthWrite(
                    ticket: ticket,
                    action: (tx, _) async {
                      bodies++;
                      await tx.insert('join_auth_rows', {
                        'k': 'stale-${controlV2NewNonce()}',
                      });
                    },
                  );
                  throw StateError('changed scope must not write');
                } catch (e) {
                  error = e;
                } finally {
                  await store.setMeta('local_dataset_id', 'join-local');
                }
              });
          final rejection = error;
          _check(
            rejection is AuthFenceWait && rejection.code == 'scope_changed',
            'stale scope rejected in tx ($error)',
          );
          _check(bodies == 0, 'stale scope body zero');
          final rowsAfter = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(rowsAfter == rowsBefore, 'stale scope writes zero rows');
          for (final business in ['beginWrite', 'enterWrite', 'actualTxnEnd']) {
            final nonces = {
              for (final e in counting.executes.sublist(window))
                if (e['business'] == business) e['nonce']!,
            };
            _check(
              nonces.length == 1,
              'permit lifecycle completes once ($business: ${nonces.length})',
            );
          }
          var followBodies = 0;
          await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
              .withUnit<void>(currentDb, (execution) async {
                final ticket = await _capture(store, currentDb, execution);
                final fence = AuthCommitFence(store: store, dbUuid: currentDb);
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    followBodies++;
                    await tx.insert('join_auth_rows', {
                      'k': 'after-scope-${controlV2NewNonce()}',
                    });
                  },
                );
              });
          _check(followBodies == 1, 'lane proceeds after scope rejection');
        },
      );
      await test(
        'lost actual-end reply keeps the original intent and runs body once',
        () async {
          bindSharing(active: true);
          final store = await _store();
          final rowsBefore = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          final lossy = _LoseOnceAfterReply(counting, business: 'actualTxnEnd')
            ..losses = 1;
          // A fresh broker owns this run's intents, so the fault wrapper is
          // the transport its intents actually travel. Native state is global.
          final faultBroker = OwnershipBroker();
          final lossyClient = CampaignControlClient(
            lossy.call,
            newRequestId: controlV2NewNonce,
            broker: faultBroker,
          );
          final execBefore = counting.executes.length;
          var bodies = 0;
          Object? firstError;
          try {
            await M1fAuthBusinessUnits(
              client: lossyClient,
              newId: controlV2NewNonce,
            ).withUnit<void>(currentDb, (execution) async {
              final ticket = await _capture(store, currentDb, execution);
              final fence = AuthCommitFence(store: store, dbUuid: currentDb);
              await fence.withAuthWrite(
                ticket: ticket,
                action: (tx, _) async {
                  bodies++;
                  await tx.insert('join_auth_rows', {
                    'k': 'loss-${controlV2NewNonce()}',
                  });
                },
              );
            });
          } catch (e) {
            firstError = e;
          }
          // Clean the lane up however the attempt ended, so no residue can
          // reach the next case; the error type is asserted afterwards.
          await faultBroker.retryPendingCleanups();
          _check(
            faultBroker.pendingCleanups.isEmpty,
            'retry confirms the intent',
          );
          _check(lossy.attempts.length == 1, 'one lost execute staged');
          _check(bodies == 1, 'body ran once before the loss');
          _check(
            firstError is StateError &&
                firstError.toString().contains('delivery_lost_after_actual_native'),
            'first attempt loses delivery only ($firstError)',
          );
          final endExecutes = counting.executes
              .sublist(execBefore)
              .where((e) => e['business'] == 'actualTxnEnd')
              .toList();
          _check(endExecutes.length == 2, 'loss plus same-intent retry');
          _check(
            endExecutes[0]['nonce'] == endExecutes[1]['nonce'],
            'retry reuses the same intent nonce',
          );
          _check(
            endExecutes[0]['consumer'] == endExecutes[1]['consumer'] &&
                endExecutes[0]['consumer']!.isNotEmpty,
            'original consumer preserved',
          );
          final rowsAfter = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(rowsAfter == rowsBefore + 1, 'exactly one SQL effect total');
          _check(
            lossyClient.transport.pendingCount == 0,
            'fault transport settled',
          );
          _check(c.transport.pendingCount == 0, 'transport settled');
        },
      );
      await test(
        'malformed actual reply is rejected with zero body',
        () async {
          bindSharing(active: true);
          final store = await _store();
          final rowsBefore = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          var bodies = 0;
          final enterNonces = <String>{};
          // Corrupt exactly once: the first execute is malformed, the
          // executor's own re-execution and closeParticipant's resolve carry
          // the same original nonce and retire the intent (lane-repair rule:
          // loss/malformed preserves the original intent, resolve frees it).
          var corruptArmed = true;
          Future<Map<Object?, Object?>?> corrupt(
            String method,
            Map<String, Object?> args,
          ) async {
            if (method == 'stageRequest') {
              final nonce = _ticketNonce(args);
              if (nonce != null && _stagedBusiness(args) == 'enterUnit') {
                enterNonces.add(nonce);
              }
            }
            final reply = await counting.call(method, args);
            final nonce =
                method == 'executeRequest' ? _handleNonce(args) : null;
            if (nonce != null &&
                enterNonces.contains(nonce) &&
                reply != null &&
                corruptArmed) {
              corruptArmed = false;
              final mutable = Map<String, Object?>.from(reply as Map);
              mutable['grant'] = 'not-a-bool';
              return mutable;
            }
            return reply;
          }

          final executorBroker = OwnershipBroker();
          final executor = ControlExecutor(
            control: CampaignControlClient(
              corrupt,
              newRequestId: controlV2NewNonce,
              broker: executorBroker,
            ),
            newRequestId: controlV2NewNonce,
            broker: executorBroker,
          );
          final workDone = Completer<void>();
          final started = Completer<String>();
          final driverDone = Completer<void>();
          Object? driverError;
          unawaited(
            executor
                .withDriver<void>(
                  dbUuid: currentDb,
                  body: (fence, _) async {
                    started.complete(fence.handle);
                    await workDone.future;
                  },
                )
                .then<void>(
                  (_) => driverDone.complete(),
                  onError: (Object e, StackTrace st) {
                    if (!started.isCompleted) started.completeError(e, st);
                    driverError = e;
                    driverDone.complete();
                  },
                ),
          );
          final parent = await started.future.timeout(
            const Duration(seconds: 30),
          );
          final window = counting.executes.length;
          Object? denial;
          var ran = false;
          String? grant;
          try {
            final denied = await executor.withUnit<void>(
              unit: 'U-N',
              dbUuid: currentDb,
              scope: null,
              parent: parent,
              body: (_, _) async {
                bodies++;
              },
            );
            ran = denied.didRun;
            grant = denied.grant;
          } on ControlError catch (e) {
            denial = e;
            grant = e.code;
          }
          _check(!ran, 'malformed unit never starts ($grant)');
          _check(bodies == 0, 'malformed body zero');
          // The same original nonce must be re-entered (executor retry and
          // closeParticipant resolve) so the lane head is freed.
          final enterExecutes = counting.executes
              .sublist(window)
              .where((e) => e['business'] == 'enterUnit')
              .toList();
          final enterNoncesHit = {
            for (final e in enterExecutes) e['nonce']!,
          };
          _check(
            enterExecutes.length >= 2 && enterNoncesHit.length == 1,
            'original intent re-entered to free the lane '
            '(${enterExecutes.length} executes, ${enterNoncesHit.length} nonce)',
          );
          await executorBroker.retryPendingCleanups();
          _check(
            executorBroker.pendingCleanups.isEmpty,
            'no residue after resolve',
          );
          workDone.complete();
          await driverDone.future.timeout(const Duration(seconds: 30));
          _check(driverError == null, 'driver ends cleanly ($driverError)');
          final rowsAfter = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(rowsAfter == rowsBefore, 'malformed writes zero rows');
          // The next product write must proceed on the same lane.
          var followBodies = 0;
          await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
              .withUnit<void>(currentDb, (execution) async {
                final ticket = await _capture(store, currentDb, execution);
                final fence = AuthCommitFence(store: store, dbUuid: currentDb);
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    followBodies++;
                    await tx.insert('join_auth_rows', {
                      'k': 'after-malformed-${controlV2NewNonce()}',
                    });
                  },
                );
              });
          _check(followBodies == 1, 'lane released after rejection');
          await _trace({
            'event': 'malformed-rejected',
            'grant': grant,
            'thrown': denial?.toString(),
            'bodyCount': bodies,
          });
        },
      );
      await test(
        'invalid intent cancels through its consumer with zero replays',
        () async {
          bindSharing(active: true);
          var cancelled = 0;
          final bad = c.request(
            method: 'reserveUnit',
            payload: {
              'dbUuid': currentDb,
              'parentHandle': controlV2NewNonce(),
              'unit': 'U-C.local',
              'covered': true,
            },
            consumerOwner: controlV2NewNonce(),
            consume: (_, _) => ControlConsumption.observed,
            onCancelled: (_) {
              cancelled++;
            },
          );
          Object? error;
          try {
            await c.execute(bad);
          } catch (e) {
            error = e;
          }
          _check(error is ControlError, 'typed invalid rejected ($error)');
          await _trace({
            'event': 'invalid-rejected',
            'code': (error as ControlError).code,
          });
          _check(
            cancelled == 1 && bad.cancelled,
            'original consumer cancels the rejection',
          );
          _check(
            counting.executes
                .where((e) => e['nonce'] == bad.nonce)
                .length ==
                1,
            'rejected intent executed exactly once',
          );
          _check(c.transport.pendingCount == 0, 'lane settled');
          var bodies = 0;
          await ControlExecutor(control: c, newRequestId: controlV2NewNonce)
              .withDriver<void>(
                dbUuid: currentDb,
                body: (_, _) async {
                  bodies++;
                },
              );
          _check(bodies == 1, 'next driver proceeds on the same lane');
        },
      );
      await test(
        'protection barrier holds the scope until the actual end',
        () async {
          bindSharing(active: true);
          final protection = M1fAuthProtection(client: c);
          final grant = await protection.enterProtection(
            currentDb,
            AuthProtectionKind.communityPrepare,
            controlV2NewNonce(),
          );
          _check(grant.barrierId.isNotEmpty, 'barrier held');
          Future<ControlReply> drain() {
            final intent = c.request(
              method: 'drain',
              payload: {
                'barrierId': grant.barrierId,
                'ownerId': grant.ownerId,
                'generation': grant.barrierGeneration,
              },
              consumerOwner: controlV2NewNonce(),
              consume: (_, _) => ControlConsumption.observed,
            );
            return c.execute(intent);
          }

          _check(
            (await drain()).code != 'Drained',
            'live barrier does not drain',
          );
          final store = await _store();
          final rowsBefore = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
              .withUnit<void>(currentDb, (execution) async {
                final ticket = await _capture(store, currentDb, execution);
                final fence = AuthCommitFence(store: store, dbUuid: currentDb);
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    await tx.insert('join_auth_rows', {
                      'k': 'barrier-${controlV2NewNonce()}',
                    });
                  },
                );
              });
          final rowsAfter = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(rowsAfter == rowsBefore + 1, 'write under protection');
          await protection.actualProtectedEnd(grant);
          await protection.releaseBarrier(grant);
          _check((await drain()).code == 'Drained', 'released barrier drains');
          _check(broker.pendingCleanups.isEmpty, 'no pending cleanups');
          state['authRows'] = rowsAfter;
        },
      );
      await test(
        'retired tasks and unused workers make zero control calls',
        () async {
          _check(
            isRetiredCommunityWork('community-campaign-wake'),
            'campaign wake is retired',
          );
          _check(
            isRetiredCommunityWork('campaign-control-recovery-v2'),
            'control recovery task is retired',
          );
          final before = counting.nativeCalls;
          final opensBefore = _opens;
          _check(
            await runLegacyBackgroundTask('community-campaign-wake'),
            'retired task ends true',
          );
          _check(
            counting.nativeCalls == before,
            'retired task makes zero native calls',
          );
          _check(
            _opens == opensBefore,
            'retired task opens zero stores',
          );
          _check(
            c.transport.pendingCount == 0,
            'retired task leaves zero reservations',
          );
          final plain = OwnershipBroker();
          var forbidden = 0;
          plain.controlTransport(
            invoke: (method, args) async {
              forbidden++;
              throw StateError('forbidden');
            },
          );
          final disposed = await closeOwnedControlBeforeEngineDisposal(
            broker: plain,
          );
          _check(disposed.complete, 'unused disposal completes');
          _check(disposed.proof == null, 'unused disposal mints no proof');
          _check(forbidden == 0, 'unused disposal makes zero calls');
          final session = broker.bindWorkerSession(WorkerMode.legacy)!;
          try {
            final outcome = await sendWorkerFinish(
              const MethodChannel('com.fentanest.mysafetyreport/community_work'),
              session,
              const Observed('probe'),
              broker: broker,
            );
            _check(
              outcome == OwnedWorkerFinishState.observer,
              'foreign observation finishes nothing',
            );
          } finally {
            broker.releaseWorkerSession(session);
          }
          _check(
            counting.nativeCalls == before,
            'observer finish makes zero native calls',
          );
        },
      );
      await test(
        'selected product install registers once and stays Ready',
        () async {
          bindSharing(active: true);
          final before = _opens;
          final callsBeforeInstall = counting.nativeCalls;
          var firstOpenCalls = -1;
          AuthControlWiring.invoker = counting.call;
          registerM1fAuthProduct(openStore: () async {
            firstOpenCalls = counting.nativeCalls;
            return _store();
          });
          try {
            _check(
              AuthCommitFenceBindings.productBootstrap != null,
              'default installation registered',
            );
            await AuthCommitFenceBindings.productBootstrap!();
          } finally {
            AuthControlWiring.invoker = null;
          }
          _check(_opens == before + 1, 'installation opens the store once');
          _check(
            firstOpenCalls > callsBeforeInstall,
            'product open tracked before the actual store open',
          );
          final st = await c.status();
          _check(st.code == 'Ready', 'still Ready ${st.code}');
          _check(
            st.data['boundDbUuid'] == currentDb,
            'installation keeps the binding',
          );
        },
      );
      await test(
        'changed DB identity notifies one observation intent before any end',
        () async {
          bindSharing(active: true);
          final store = await _store();
          final rowsBefore = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          await store.setMeta('db_incarnation', controlV2NewNonce());
          Object? error;
          final window = counting.executes.length;
          try {
            await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
                .withUnit<void>(currentDb, (execution) async {
                  await _capture(store, currentDb, execution);
                });
            throw StateError('changed DB must not verify');
          } catch (e) {
            error = e;
          } finally {
            await store.setMeta('db_incarnation', currentDb);
          }
          _check(
            error is AuthDbObservedMismatch,
            'mismatch observed, never verified ($error)',
          );
          final observed = counting.executes
              .sublist(window)
              .where((e) => e['business'] == 'dbResetObserved')
              .toList();
          _check(
            observed.length == 1,
            'exactly one observation intent (${observed.length})',
          );
          _check(
            observed.single['consumer']!.isNotEmpty,
            'original consumer kept',
          );
          final rowsAfter = (await store.db.rawQuery(
            'SELECT count(*) n FROM join_auth_rows',
          )).single['n'] as int;
          _check(rowsAfter == rowsBefore, 'mismatch writes zero rows');
          var bodies = 0;
          await M1fAuthBusinessUnits(client: c, newId: controlV2NewNonce)
              .withUnit<void>(currentDb, (execution) async {
                final ticket = await _capture(store, currentDb, execution);
                final fence = AuthCommitFence(store: store, dbUuid: currentDb);
                await fence.withAuthWrite(
                  ticket: ticket,
                  action: (tx, _) async {
                    bodies++;
                    await tx.insert('join_auth_rows', {
                      'k': 'after-observed-${controlV2NewNonce()}',
                    });
                  },
                );
              });
          _check(bodies == 1, 'lane released after observation');
        },
      );
      await test(
        'stage a driver handle for the post-restart rejection check',
        () async {
          bindSharing(active: true);
          String? handle;
          await ControlExecutor(control: c, newRequestId: controlV2NewNonce)
              .withDriver<void>(
                dbUuid: currentDb,
                body: (fence, _) async {
                  handle = fence.handle;
                },
              );
          _check(handle != null && handle!.isNotEmpty, 'driver handle staged');
          state['oldHandle'] = handle;
        },
      );
      await test(
        'real worker engine completes the owned scope',
        () async {
          // Schedules an actual one-off native worker through the existing
          // public scheduler API (no product code added). The worker engine
          // runs communityBackgroundMain above, which drives the full
          // owned-completion protocol and reports via the shared app
          // trace/report files — the only path between the two engines.
          // Requires the new Kotlin (hotfix/2.7.x-ledger-kotlin@7ab34e01):
          // its ready answers the contract workerReadyReply. With the old
          // native short reply this fails at worker-started validation.
          await const NativeWorkScheduler().registerOneOffTask(
            'm1f-probe-worker',
            'community-status-check-v3',
            existingWorkPolicy: ExistingWorkPolicy.replace,
          );
          // registerOneOffTask throws schedule_not_confirmed unless native
          // reports registered:true, so reaching here is the receipt value.
          // Bounded host-test waits for the OS to run the worker engine.
          await _waitTrace(
            (e) => e['event'] == 'worker-started',
            seconds: 180,
          );
          await _waitTrace(
            (e) => e['event'] == 'worker-done',
            seconds: 180,
          );
          final done = (await _traces()).lastWhere(
            (e) => e['event'] == 'worker-done',
          );
          _check(
            done['failed'] == 0 && (done['passed'] as int) >= 6,
            'worker owned protocol passed (${done['passed']}/${(done['passed'] as int) + (done['failed'] as int)})',
          );
          _check(
            done['finishCalls'] == 2,
            'worker retried the lost finish once',
          );
          final reportFile = File('${d.path}/m1f-join-worker-report.json');
          _check(await reportFile.exists(), 'worker report present');
          final workerCases =
              (jsonDecode(await reportFile.readAsString())
                  as Map)['cases'] as List;
          _check(
            workerCases.length == 6 &&
                workerCases.every((c) => (c as Map)['passed'] == true),
            'all 6 worker cases passed',
          );
          report['workerCases'] = workerCases;
        },
      );
      await test(
        'prepare persistent state for an actual process death',
        () async {
          state.addAll({
            'stage': 'restart-ready',
            'dbUuid': currentDb,
            'beforePid': pid,
          });
          await stateFile.writeAsString(jsonEncode(state), flush: true);
          await _trace({'event': 'restart-ready', 'state': state});
          // The trace write above must be durable before the process dies;
          // waiting here detects a lost write, it never mints completion.
          await _waitTrace(
            (e) =>
                e['event'] == 'restart-ready' &&
                (e['state'] as Map?)?['dbUuid'] == state['dbUuid'],
            seconds: 5,
          );
        },
      );
    } else {
      await test(
        'db-bound cases skipped for lack of binding',
        () async {
          throw StateError('bootstrap produced no boundDbUuid');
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
        final rows = await (await _store()).db.rawQuery(
          'SELECT count(*) n FROM join_auth_rows',
        );
        _check(
          rows.single['n'] == state['authRows'],
          'committed SQL survives (${rows.single['n']} vs ${state['authRows']})',
        );
        report['nativeStatus'] = st.data;
      },
    );
    await test(
      'old driver handle is rejected after the process change',
      () async {
        var cancelled = 0;
        final retry = c.request(
          method: 'reserveUnit',
          payload: {
            'dbUuid': state['dbUuid'],
            'parentHandle': state['oldHandle'],
            'unit': 'U-C.local',
            'covered': true,
          },
          consumerOwner: controlV2NewNonce(),
          consume: (_, _) => ControlConsumption.observed,
          onCancelled: (_) {
            cancelled++;
          },
        );
        Object? error;
        try {
          await c.execute(retry);
        } catch (e) {
          error = e;
        }
        _check(error is ControlError, 'old handle rejected ($error)');
        final code = (error as ControlError).code;
        _check(
          code == 'Foreign' || code == 'Stale',
          'old epoch rejected as Foreign/Stale ($code)',
        );
        _check(cancelled == 1 && retry.cancelled, 'rejection cancels cleanly');
        _check(c.transport.pendingCount == 0, 'no residue from rejection');
      },
    );
    await test(
      'cold start re-verifies bootstrap without a new binding',
      () async {
        bindSharing(active: true);
        final before = _opens;
        final result = await AuthControlBootstrap(
          client: c,
          broker: broker,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            final store = await _store();
            return AuthControlWiring.ensureDbIncarnation(store);
          },
        ).run();
        _check(result.status == ControlBootstrapStatus.ran, 're-verify $result');
        _check(_opens == before + 1, 'exactly one store open');
        final st = await c.status();
        _check(st.code == 'Ready', 'Ready again ${st.code}');
        _check(
          st.data['boundDbUuid'] == state['dbUuid'],
          'no rebinding across restart',
        );
        _check(
          st.data['ledgerEpoch'] == state['ledgerEpoch'],
          'same ledger epoch',
        );
        final traces = await _traces();
        _check(
          traces.any(
            (e) =>
                e['event'] == 'restart-ready' &&
                (e['state'] as Map?)?['dbUuid'] == state['dbUuid'],
          ),
          'pre-restart trace continuity',
        );
      },
    );
  }
  report['nativeCalls'] = counting.nativeCalls;
  report['done'] = true;
  await save();
}
