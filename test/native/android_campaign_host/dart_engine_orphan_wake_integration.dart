// ENGINE-ORPHAN 4.1 ActiveIo vertical path, end to end with the REAL Dart gateway (review P2-1, D236):
// A holds the original bootstrap and its storage body record when its engine is destroyed (production
// control detach + storage detach). B's ORIGINAL preparation (AuthControlBootstrap.run) gets Busy, ends its
// own operation, registers ONE native waiter and waits — nothing polls bootstrap state and time grants
// nothing. Only helper body-scope evidence through the native reclaim claim releases A's record; native then
// wakes B, which retries its original preparation once and is Granted/verified in the same host process.
//
// Host: the Robolectric recovery host with real CampaignControlChannel + app_file_storage on one messenger,
// built by test/native/android_campaign_host/build_recovery_host.py from the Kotlin lane.
// Run: ENGINE_ORPHAN_LAUNCHER=<.../campaign-recovery-host> flutter test --concurrency=1 <this file>
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/fixture_first_bind.dart';

const _hostId = 'abcdef12';
const _rid = 7;
const _bDb = '40000000-0000-4000-8000-000000000071';

/// JSON-lines driver for the recovery host; one ordered request/reply stream.
final class _Host {
  _Host._(this._process, this._lines, this._dir);
  final Process _process;
  final StreamIterator<String> _lines;
  final Directory _dir;
  Future<void> _tail = Future<void>.value();

  static Future<_Host> start(String launcher) async {
    final dir = await Directory.systemTemp.createTemp('engine-orphan-wake-');
    final process = await Process.start(launcher, [dir.path]);
    process.stderr.drain<void>();
    return _Host._(
      process,
      StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ),
      dir,
    );
  }

  Future<Map<String, Object?>> send(Map<String, Object?> input) {
    final before = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      await before;
      try {
        _process.stdin.writeln(jsonEncode(input));
        await _process.stdin.flush();
        if (!await _lines.moveNext()) throw StateError('native host exited');
        return (jsonDecode(_lines.current) as Map).cast<String, Object?>();
      } finally {
        done.complete();
      }
    }();
  }

  Future<Map<String, Object?>> rpc(String method, Map<String, Object?> args) =>
      send({'method': method, 'args': args});
  Future<Map<String, Object?>> storage(
    String method,
    Map<String, Object?> args,
  ) => send({'op': 'storage_call', 'method': method, 'args': args});

  Future<void> close() async {
    await _process.stdin.close();
    await _process.exitCode.timeout(const Duration(seconds: 60));
    await _dir.delete(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final launcher = Platform.environment['ENGINE_ORPHAN_LAUNCHER'];

  // endBSession: review round-2 P3-A — B's own session ends while it waits (W2): the original Busy outcome is
  // returned, nothing is retried and nothing is opened.
  Future<void> activeIo({required bool endBSession}) async {
    if (launcher == null || !File(launcher).existsSync()) {
      fail('actual_native_host_required: set ENGINE_ORPHAN_LAUNCHER');
    }
    final host = await _Host.start(launcher);
    try {
      String nonce() => controlV2NewNonce();
      // ---- A: original bootstrap granted, body record admitted BEFORE I/O, then the engine is destroyed.
      final community = (await host.send({
        'op': 'db_path',
        'name': 'community.db',
      }))['path'];
      final a = await host.send({'op': 'snapshot'});
      final aEngine = (a['currentSession'] as Map)['engineId'];
      final status = await host.rpc('status', {'protocol': 2});
      final issue = {
        for (final k in [
          'ledgerEpoch',
          'processEpoch',
          'rootId',
          'producerCapability',
        ])
          k: status[k],
        'protocol': 2,
        'producer': 'dartRoot',
        'lane': 'work',
        'intentOrdinal': (status['nextIntentOrdinal'] as Map)['work'],
        'intentNonce': nonce(),
        'consumerOwner': nonce(),
      };
      final ticket = (await host.rpc('issueIntentTicket', issue))['ticket'];
      final staged = await host.rpc('stageRequest', {
        'ticket': ticket,
        'expectedNext': ((status['lanes'] as Map)['work'] as Map)['nextSeq'],
        'command': {'businessMethod': 'beginBootstrap', 'payload': {}},
      });
      final granted = await host.rpc('executeRequest', {
        'handle': staged['handle'],
      });
      final aResult = (granted['reply'] as Map)['result'] as Map;
      expect(aResult['code'], 'Granted');
      await host.rpc('consumeRequest', {
        'handle': staged['handle'],
        'consumption': 'metadata_registered',
      });
      await host.rpc('ackRequest', {'handle': staged['handle']});
      expect((await host.send({'op': 'storage_attach'}))['attached'], true);
      final record = await host.storage('dbConnect', {
        'path': community,
        'role': 'activity',
        'hostId': _hostId,
        'scopeReservation': _rid,
        'controlBootstrap': aResult['capability'],
      });
      expect(record['value'], isA<String>(), reason: '$record');
      final detached = await host.send({'op': 'detach'});
      expect((detached['ledger'] as Map)['bootstrapEngineId'], aEngine);
      expect((await host.send({'op': 'storage_detach'}))['detached'], true);

      // ---- B: a new engine in the same process runs its ORIGINAL preparation through the real gateway.
      final created = await host.send({'op': 'new_session', 'kind': 'engine'});
      final bSession = (created['currentSession'] as Map)['sessionId'];
      final bEngine = (created['currentSession'] as Map)['engineId'];
      expect((await host.send({'op': 'storage_attach'}))['attached'], true);
      final calls = <String>[];
      final waiterRegistered = Completer<void>();
      Future<Map<Object?, Object?>?> invoke(
        String method,
        Map<String, Object?> args,
      ) async {
        if (method == 'stageRequest') {
          calls.add('stage:${((args['command'] as Map)['businessMethod'])}');
        } else {
          calls.add(method);
        }
        if (method != 'awaitBootstrapAvailability') {
          return host.rpc(method, args);
        }
        // Deferred native reply: sent now, collected when native replies (harness polling only).
        final id = (await host.send({
          'op': 'async_send',
          'method': method,
          'args': args,
        }))['id'];
        if (!waiterRegistered.isCompleted) waiterRegistered.complete();
        while (true) {
          final r = await host.send({
            'op': 'async_result',
            'id': id,
            'sessionId': bSession,
          });
          if (r['pending'] == true) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            continue;
          }
          if (!r.containsKey('disposition')) {
            throw PlatformException(code: '${r['code']}');
          }
          return r;
        }
      }

      // One host process = one engine broker in production; each test starts a new host, so it gets its own.
      final client = CampaignControlClient(
        invoke,
        newRequestId: controlV2NewNonce,
        broker: OwnershipBroker(),
      );
      var opened = 0;
      ControlBootstrapResult? done;
      final run = AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: client,
        newId: controlV2NewNonce,
        bootstrapDb: () async {
          opened++;
          return _bDb;
        },
      ).run(endCapabilityOnFailure: true).then((r) => done = r);

      await waiterRegistered.future.timeout(const Duration(seconds: 60));
      expect(calls.where((c) => c == 'stage:beginBootstrap'), hasLength(1));
      if (endBSession) {
        await host.send({
          'op': 'stop_admission',
        }); // B's session stops admission: its waiter ends (W2)
        final ended = await run.timeout(const Duration(seconds: 60));
        // ignore: avoid_print
        print(
          'OBSERVED W2 ${jsonEncode({'status': ended.status.name, 'reason': ended.reason, 'busy': ended.busy, 'begins': calls.where((c) => c == 'stage:beginBootstrap').length, 'waits': calls.where((c) => c == 'awaitBootstrapAvailability').length, 'opened': opened})}',
        );
        expect(ended.status, ControlBootstrapStatus.waiting);
        expect(ended.reason, 'bootstrap_no_grant');
        expect(ended.busy, isTrue);
        expect(
          calls.where((c) => c == 'stage:beginBootstrap'),
          hasLength(1),
          reason: 'no retry after W2',
        );
        expect(
          calls.where((c) => c == 'awaitBootstrapAvailability'),
          hasLength(1),
        );
        expect(opened, 0);
        return;
      }
      // Time grants nothing: +1h on the native clock, B still waiting, no new request.
      await host.send({'op': 'clock', 'by': 3600 * 1000});
      await host.send({'op': 'snapshot'});
      expect(done, isNull);
      expect(opened, 0);
      expect(calls.where((c) => c == 'stage:beginBootstrap'), hasLength(1));

      // Helper body-scope evidence (relayed exactly as OrphanDbRecovery does) releases A's record.
      final claim = await host.storage('dbReclaimClaim', {'path': community});
      final owners =
          ((await host.storage('dbDetachedOwners', {
                    'path': community,
                  }))['value']
                  as List)
              .cast<Map>();
      final aOwner = owners.singleWhere(
        (o) => (o['scopes'] as List).isNotEmpty,
      )['owner'];
      final released = await host.storage('dbReclaimFinish', {
        'claimId': claim['claimId'],
        'owner': aOwner,
        'path': community,
        'hostId': _hostId,
        'closedIds': <int>[],
        'closedScopes': [_rid],
      });
      expect(released['value'], 1);
      await host.storage('dbReclaimDone', {
        'claimId': claim['claimId'],
        'released': 1,
      });

      final result = await run.timeout(const Duration(seconds: 60));
      final finalState = await host.send({'op': 'snapshot'});
      final live = await host.rpc('status', {'protocol': 2});
      // ignore: avoid_print
      print(
        'OBSERVED ${jsonEncode({'status': result.status.name, 'reason': result.reason, 'calls': calls.where((c) => c.startsWith('stage:') || c == 'awaitBootstrapAvailability').toList(), 'opened': opened, 'samePid': finalState['hostPid'] == a['hostPid']})}',
      );
      expect(result.status, ControlBootstrapStatus.ran);
      expect(result.reason, 'BootstrapReady');
      expect(opened, 1, reason: 'B opened its DB only under its own grant');
      expect(
        calls.where((c) => c == 'awaitBootstrapAvailability'),
        hasLength(1),
        reason: 'one waiter, no polling of bootstrap',
      );
      expect(calls.where((c) => c == 'stage:beginBootstrap'), hasLength(2));
      expect(live['boundDbUuid'], _bDb);
      expect(finalState['hostPid'], a['hostPid']);
      expect(
        (finalState['ledger'] as Map)['processEpoch'],
        (detached['ledger'] as Map)['processEpoch'],
      );
      expect(bEngine, isNot(aEngine));
    } finally {
      await host.close();
    }
  }

  test(
    'ActiveIo: B Busy → one waiter → helper scope evidence → native wake → B retries once and is Granted',
    () => activeIo(endBSession: false),
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'W2: B\'s session ends while waiting → the original Busy outcome, no retry, no open',
    () => activeIo(endBSession: true),
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
