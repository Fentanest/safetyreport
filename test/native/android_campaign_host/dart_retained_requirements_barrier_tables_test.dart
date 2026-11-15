// Barrier/permit/participant tables ported onto typed v2 + actual Kotlin host.
// Covers the v1 control_barrier_test table tests plus the leftover
// expiry/late-enter cells (T42, R7, Timeout-to-Drained, protection-level
// takeover): every intent goes through client.execute on the real host,
// expiry uses the host clock (no sleeps).
//
// v1->v2 code deltas recorded here (contract change, not test failure):
// - late release of a dead barrier: v1 Lost/Ok, v2 Released (harmless no-op).
// - renew/release of a collected (GC'd) barrier: v1 Lost, v2 Foreign.
// - stale beginProtected: v1 Rejected, v2 InvalidTransition (thrown).
// - native errors wedge their lane: raw() registers no semantic onCancelled
//   (Dart lane-repair rule), so a rejected intent holds its lane head and the
//   next same-lane intent throws Unavailable immediately (see the wedge test
//   below). Product paths (fence/protection/adapters) register real
//   callbacks and resolve via retry instead — see the forged-reply file.
// - takeover acquire: v1 Acquired, v2 Held with a new generation.
// - held/stale driver entry: v1 Denied, v2 Stopped grant (executor-level).
// - never_entered is not a host snapshot string: the end state (Ended +
//   participant 0) is asserted instead. processGone has no host op and is
//   not covered (no process-death simulation on demand).
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _uuid = '30000000-0000-4000-8000-000000000002';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late CampaignControlClient client;
  late Directory directory;
  CommunityStore? store;

  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name the actual retained Kotlin host',
      );
    }
    sqfliteFfiInit();
    host = await ControlV2NativeProcess.start(executable);
    directory = await Directory.systemTemp.createTemp('retained-tables-');
    broker = OwnershipBroker();
    client = CampaignControlClient(
      (method, args) => host.invoke(method, args),
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    await client.status();
    store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
      path: '${directory.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store!.setMeta('db_incarnation', _uuid);
    final bootstrapped = await AuthControlBootstrap(
      firstBind: FixtureFirstBind(),
      client: client,
      broker: broker,
      newId: controlV2NewNonce,
      bootstrapDb: () async => _uuid,
    ).run(endCapabilityOnFailure: true);
    assert(bootstrapped.status == ControlBootstrapStatus.ran);
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
  });
  tearDown(() async {
    AuthControlSharing.unbind();
    if (store != null) {
      await CommunityStore.closeForTest(store!.path);
      store = null;
    }
    await host.close();
    await directory.delete(recursive: true);
  });

  Future<Map<String, Object?>> rows() async =>
      ((await host.command({'op': 'snapshot'}))['rows'] as Map)
          .cast<String, Object?>();

  Future<ControlReply> raw(
    String method,
    Map<String, Object?> payload,
    String consumer,
  ) => client.execute(
    client.request(
      method: method,
      payload: payload,
      consumerOwner: consumer,
      consume: (_, _) => ControlConsumption.observed,
    ),
  );

  Future<void> clock(int ms) async {
    await host.command({'op': 'clock', 'by': ms});
  }

  Future<String> enterDriver(String consumer) async {
    String? handle;
    final reply = await client.execute(
      client.request(
        method: 'enterOrCoalesceDriver',
        payload: {'dbUuid': _uuid},
        consumerOwner: consumer,
        consume: (request, reply) {
          if (reply.code == 'Reserved') {
            handle = reply.data['handle'] as String;
          }
          return ControlConsumption.observed;
        },
      ),
    );
    expect(reply.code, 'Reserved');
    return handle!;
  }

  group('barrier table (none/held/stale x events, v2 codes)', () {
    test(
      'none: acquire holds, start grants, collected renew is foreign',
      () async {
        // A fresh driver starts while no barrier gates it.
        final c = controlV2NewNonce();
        final handle = await enterDriver(c);
        expect((await raw('enterUnit', {'handle': handle}, c)).code, 'Running');
        expect((await raw('end', {'handle': handle}, c)).code, 'Ended');
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        expect(held.code, 'Held');
        expect(held.data['generation'], 1);
        final id = held.data['barrierId'] as String;
        final gen = held.data['generation'];
        await raw('releaseStop', {
          'barrierId': id,
          'ownerId': 'o1',
          'generation': gen,
        }, a);
        // The released row is collected: renewing it is unknown, not Held.
        // v1 renew-Lost on never-created rows is Foreign here (immediate GC).
        await expectLater(
          raw('renewStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
            'ttlMs': 5000,
          }, a),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await rows())['barrier'], 0);
        expect((await rows())['participant'], 0);
      },
    );

    test(
      'live barrier: wrong generation renew is foreign, barrier kept',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        final id = held.data['barrierId'] as String;
        await expectLater(
          raw('renewStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': 999,
            'ttlMs': 5000,
          }, a),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await rows())['barrier'], 1);
      },
    );

    test('live barrier: intruder release is foreign, barrier kept', () async {
      final a = controlV2NewNonce();
      final held = await raw('acquireStop', {
        'ownerId': 'o1',
        'ttlMs': 5000,
      }, a);
      final id = held.data['barrierId'] as String;
      final gen = held.data['generation'];
      await expectLater(
        raw('releaseStop', {
          'barrierId': id,
          'ownerId': 'intruder',
          'generation': gen,
        }, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['barrier'], 1);
    });

    test('live barrier: intruder drain is foreign, barrier kept', () async {
      final a = controlV2NewNonce();
      final held = await raw('acquireStop', {
        'ownerId': 'o1',
        'ttlMs': 5000,
      }, a);
      final id = held.data['barrierId'] as String;
      final gen = held.data['generation'];
      await expectLater(
        raw('drain', {
          'barrierId': id,
          'ownerId': 'intruder',
          'generation': gen,
        }, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['barrier'], 1);
    });

    test(
      'held: second acquire is Busy, renew holds, start is stopped, drain drains',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        final id = held.data['barrierId'] as String;
        final gen = held.data['generation'];
        expect(
          (await raw('acquireStop', {
            'ownerId': 'o2',
            'ttlMs': 5000,
          }, controlV2NewNonce())).code,
          'Busy',
        );
        expect(
          (await raw('renewStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
            'ttlMs': 5000,
          }, a)).code,
          'Held',
        );
        // v1 reserve Denied: without a runnable driver there is no parent to
        // reserve under, and a fresh driver entry is Stopped (no handle).
        final c = controlV2NewNonce();
        expect(
          (await raw('enterOrCoalesceDriver', {'dbUuid': _uuid}, c)).code,
          'Stopped',
        );
        expect(
          (await raw('drain', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a)).code,
          'Drained',
        );
        await raw('releaseStop', {
          'barrierId': id,
          'ownerId': 'o1',
          'generation': gen,
        }, a);
        expect((await rows())['barrier'], 0);
        expect((await rows())['participant'], 0);
      },
    );

    test(
      'stale: expired drain answers NotHeld, barrier still collects',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 1000,
        }, a);
        final id = held.data['barrierId'] as String;
        final gen = held.data['generation'];
        expect(
          (await raw('drain', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a)).code,
          'Drained',
        );
        await clock(120000);
        // v1 stale-drain cell: nothing is held, so no wait happens.
        expect(
          (await raw('drain', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a)).code,
          'NotHeld',
        );
        final b = controlV2NewNonce();
        final taken = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(taken.code, 'Held');
        expect(
          (await raw('releaseStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a)).code,
          'Released',
        );
        expect(
          (await raw('releaseStop', {
            'barrierId': taken.data['barrierId'],
            'ownerId': 'o2',
            'generation': taken.data['generation'],
          }, b)).code,
          'Released',
        );
        expect((await rows())['barrier'], 0);
      },
    );

    test(
      'stale: takeover holds a new generation, old identity opens nothing',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 1000,
        }, a);
        final id = held.data['barrierId'] as String;
        final gen = held.data['generation'];
        expect(
          (await raw('drain', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a)).code,
          'Drained',
        );
        await clock(120000);
        // v1 renew-Lost: the stale identity renews to Lost.
        expect(
          (await raw('renewStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
            'ttlMs': 5000,
          }, a)).code,
          'Lost',
        );
        final b = controlV2NewNonce();
        final taken = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        // v1 Acquired is v2 Held with a newer generation.
        expect(taken.code, 'Held');
        expect(taken.data['generation'], isNot(gen));
        // A rejected begin on the stale identity is refused — and it pins the
        // stale row: the native side keeps rows touched by a rejected begin,
        // so the later harmless release does not collect it. (Without any
        // post-expiry probe the row collects on release; see the barrier
        // file's 'expired Held goes Stale...' test.)
        await expectLater(
          raw('beginProtected', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
            'dbUuid': _uuid,
            'kind': 'community_prepare',
          }, a),
          throwsA(
            isA<ControlError>().having(
              (e) => e.code,
              'code',
              'InvalidTransition',
            ),
          ),
        );
        // Late release of the dead barrier is a harmless no-op.
        expect(
          (await raw('releaseStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a)).code,
          'Released',
        );
        expect(
          (await raw('releaseStop', {
            'barrierId': taken.data['barrierId'],
            'ownerId': 'o2',
            'generation': taken.data['generation'],
          }, b)).code,
          'Released',
        );
        // The taken barrier is fully collected; the probed stale row stays.
        expect((await rows())['barrier'], 1);
      },
    );
  });

  group('permit table (none/granted/inUse/closed x events)', () {
    test(
      'raw native error wedges its lane; same-lane next intent is Unavailable at once',
      () async {
        // Transport-level contract (Dart lane repair 1a3e3d04): a rejected
        // intent stays unconfirmed and holds its lane head. The next intent on
        // the same lane does NOT wait — it throws immediately
        // (ControlV2Wait('unresolved_lane_head') translated to
        // ControlError('Unavailable')). Raw client.request registers no
        // semantic onCancelled, so nothing auto-discards the wedge; product
        // paths register real callbacks and resolve via retry instead.
        final a = controlV2NewNonce();
        const ghost = '00000000-0000-4000-8000-000000000098';
        await expectLater(
          raw('enterUnit', {'handle': ghost}, a),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect(client.transport.pendingCount, 1);
        final before = DateTime.now();
        await expectLater(
          raw('enterUnit', {'handle': ghost}, a),
          throwsA(
            isA<ControlError>()
                .having((e) => e.code, 'code', 'Unavailable')
                .having((e) => e.message, 'reason', 'unresolved_lane_head'),
          ),
        );
        expect(DateTime.now().difference(before).inSeconds, lessThan(10));
        expect(client.transport.pendingCount, 1);
      },
    );

    test('none: ghost enterWrite is refused without effect', () async {
      final a = controlV2NewNonce();
      const ghost = '00000000-0000-4000-8000-000000000099';
      // Unknown permits are Foreign and have no native effect, whether
      // never-created or collected.
      await expectLater(
        raw('enterWrite', {'permitId': ghost}, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['permit'], 0);
    });

    test('none: ghost abandonWrite is refused without effect', () async {
      final a = controlV2NewNonce();
      const ghost = '00000000-0000-4000-8000-000000000099';
      await expectLater(
        raw('abandonWrite', {'permitId': ghost}, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['permit'], 0);
    });

    test('none: ghost actualTxnEnd is refused without effect', () async {
      final a = controlV2NewNonce();
      const ghost = '00000000-0000-4000-8000-000000000099';
      await expectLater(
        raw('actualTxnEnd', {'permitId': ghost}, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['permit'], 0);
    });

    test(
      'granted: enter works, abandon closes, late enter is unknown, permit collected',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('abandonWrite', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        await expectLater(
          raw('enterWrite', {'permitId': permit}, consumer),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        final snap = await rows();
        expect(snap['permit'], 0);
        expect(snap['participant'], 0);
      },
    );

    test(
      'inUse: re-enter is AlreadyEntered, stop leaves the permit usable',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'InUse',
        );
        // A raw second entry on the same open permit replays: AlreadyEntered,
        // still usable, no duplicate. (The abandon-refused cell is pinned by
        // the barrier file's 'InUse abandon fails...' test ending on the
        // InvalidTransition wedge.)
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'AlreadyEntered',
        );
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, stopper);
        expect(stop.code, 'Held');
        // A stop never force-closes the open permit: it is still enterable.
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'AlreadyEntered',
        );
        expect((await rows())['permit'], 1);
        expect(
          (await raw('actualTxnEnd', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        final snap = await rows();
        expect(snap['permit'], 0);
        expect(snap['participant'], 0);
      },
    );

    test(
      'closed: entered-then-closed enter is terminal, end still works',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'InUse',
        );
        expect(
          (await raw('actualTxnEnd', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        // A closed permit stays closed: late entry is Foreign, not a grant.
        // Last work call.
        await expectLater(
          raw('enterWrite', {'permitId': permit}, consumer),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        final snap = await rows();
        expect(snap['permit'], 0);
        expect(snap['participant'], 0);
      },
    );

    test(
      'closed entered permit: abandon is refused, nothing changes',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'InUse',
        );
        expect(
          (await raw('actualTxnEnd', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        // Refused after close; the refused intent wedges the settle lane, so
        // this is the last transport call: only host rows are asserted after.
        await expectLater(
          raw('abandonWrite', {'permitId': permit}, consumer),
          throwsA(isA<ControlError>()),
        );
        final snap = await rows();
        expect(snap['permit'], 0);
        expect(snap['participant'], 1);
      },
    );
  });

  group('participant transitions (feasible cells, no regress)', () {
    test(
      'reserved then stopped: the reservation is revoked, entry refused',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final child = await raw('reserveUnit', {
          'dbUuid': _uuid,
          'parentHandle': handle,
          'unit': 'U-C.local',
          'covered': true,
        }, consumer);
        expect(child.code, 'Reserved');
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, stopper);
        expect(stop.code, 'Held');
        // The held stop revokes the open reservation: entering it is refused
        // and no body can run under it.
        final late = await raw('enterUnit', {
          'handle': child.data['handle'],
        }, consumer);
        expect(late.code, 'Ended');
        expect(late.grant, false);
        expect((await rows())['participant'], 2);
        // Confirm the original unused child before the parent's terminal GC.
        expect(
          (await raw('end', {'handle': child.data['handle']}, consumer)).code,
          'Ended',
        );
        expect((await rows())['participant'], 1);
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        expect((await rows())['participant'], 0);
      },
    );

    test('none: ghost enterUnit is refused without effect', () async {
      final a = controlV2NewNonce();
      const ghost = '00000000-0000-4000-8000-000000000098';
      // Unknown handles are Foreign and have no effect, whether
      // never-created or collected.
      await expectLater(
        raw('enterUnit', {'handle': ghost}, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['participant'], 0);
    });

    test('none: ghost beginWrite is refused without effect', () async {
      final a = controlV2NewNonce();
      const ghost = '00000000-0000-4000-8000-000000000098';
      await expectLater(
        raw('beginWrite', {'handle': ghost, 'dbUuid': _uuid}, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['participant'], 0);
    });

    test('none: ghost revoke is refused without effect', () async {
      final a = controlV2NewNonce();
      const ghost = '00000000-0000-4000-8000-000000000098';
      await expectLater(
        raw('revoke', {'handle': ghost}, a),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      expect((await rows())['participant'], 0);
    });

    test('ended: late entry on a collected driver is unknown', () async {
      final consumer = controlV2NewNonce();
      final handle = await enterDriver(consumer);
      expect(
        (await raw('enterUnit', {'handle': handle}, consumer)).code,
        'Running',
      );
      expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
      // The ended row is collected immediately: a late entry is unknown,
      // not a grant. v1 kept the row and answered Ended; v2 answers Foreign.
      await expectLater(
        raw('enterUnit', {'handle': handle}, consumer),
        throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
      );
      final snap = await rows();
      expect(snap['participant'], 0);
      expect(snap['permit'], 0);
    });

    test('running, fenced and revoked transitions never regress', () async {
      final consumer = controlV2NewNonce();
      final handle = await enterDriver(consumer);
      expect(
        (await raw('enterUnit', {'handle': handle}, consumer)).code,
        'Running',
      );
      expect((await rows())['participant'], 1);
      expect(
        (await raw('revoke', {'handle': handle}, consumer)).code,
        'Fenced',
      );
      // Fenced entry is observed, not running; the participant stays.
      final again = await raw('enterUnit', {'handle': handle}, consumer);
      expect(again.code, isNot('Running'));
      // A fenced driver still ends; nothing is lost or duplicated.
      expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
      final snap = await rows();
      expect(snap['participant'], 0);
      expect(snap['permit'], 0);
    });
  });

  group('expiry leftovers (T42, R7, Timeout-to-Drained, protection takeover)', () {
    test(
      'T42 protected grant expires: late enter is refused, permit collected',
      () async {
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 60000,
        }, stopper);
        expect(stop.code, 'Held');
        final begin = await raw('beginProtected', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
          'dbUuid': _uuid,
          'kind': 'community_prepare',
        }, stopper);
        expect(begin.code, 'Granted');
        final permit = begin.data['permitId'] as String;
        await clock(120000);
        // The grant died with the barrier: the late enter observes Closed and
        // runs nothing. CORRECTION-45 Item4 (protected permit Granted): expiry/
        // entry-denial Closed stays unconfirmed and the row is retained until
        // the original closeProtected; only then is it collected, not leaked.
        final late = await raw('enterProtected', {'permitId': permit}, stopper);
        expect((late.code, late.grant), ('Closed', false));
        expect((await rows())['permit'], 1);
        expect(
          (await raw('closeProtected', {'permitId': permit}, stopper)).code,
          'Closed',
        );
        expect((await rows())['permit'], 0);
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        expect((await rows())['barrier'], 0);
      },
    );

    test(
      'T42 regular grant expires: late enter is refused, permit collected',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        // A held stop gates new permits, so the grant comes first.
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final permit = begin.data['permitId'] as String;
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 60000,
        }, stopper);
        expect(stop.code, 'Held');
        await clock(120000);
        // CORRECTION-45 Item4 (business permit Granted): the stop-closed permit
        // is entered by nobody (late enter observes Closed, grant false) and is
        // retained unconfirmed until the original abandonWrite→Closed.
        final late = await raw('enterWrite', {'permitId': permit}, consumer);
        expect((late.code, late.grant), ('Closed', false));
        expect((await rows())['permit'], 1);
        expect(
          (await raw('abandonWrite', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        expect((await rows())['permit'], 0);
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        expect((await rows())['participant'], 0);
      },
    );

    test(
      'R7 unused granted permit is fenced with its driver on stop',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, stopper);
        expect(stop.code, 'Held');
        // The stop fenced the driver: a heartbeat observes Fenced, and the
        // unused permit was collected with it.
        expect(
          (await raw('heartbeat', {'handle': handle}, consumer)).code,
          'Fenced',
        );
        // CORRECTION-45 Item4: the stop's automatic Closed is not the original
        // cleanup; the unused permit stays until original abandonWrite→Closed.
        expect((await rows())['permit'], 1);
        expect(
          (await raw('abandonWrite', {
            'permitId': begin.data['permitId'],
          }, consumer)).code,
          'Closed',
        );
        expect((await rows())['permit'], 0);
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        expect((await rows())['participant'], 0);
      },
    );

    test(
      'Timeout drain becomes Drained after the actual end and driver end',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle,
          'dbUuid': _uuid,
        }, consumer);
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'InUse',
        );
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, stopper);
        expect(stop.code, 'Held');
        expect(
          (await raw('drain', {
            'barrierId': stop.data['barrierId'],
            'ownerId': 'o1',
            'generation': stop.data['generation'],
          }, stopper)).code,
          'Timeout',
        );
        expect(
          (await raw('actualTxnEnd', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        expect((await raw('end', {'handle': handle}, consumer)).code, 'Ended');
        // Nothing open anymore: the same barrier now drains cleanly.
        expect(
          (await raw('drain', {
            'barrierId': stop.data['barrierId'],
            'ownerId': 'o1',
            'generation': stop.data['generation'],
          }, stopper)).code,
          'Drained',
        );
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        final snap = await rows();
        expect(snap['barrier'], 0);
        expect(snap['participant'], 0);
        expect(snap['permit'], 0);
      },
    );

    test('expired protection barrier opens no new protected work', () async {
      final protection = M1fAuthProtection(
        client: client,
        broker: broker,
        ttlMs: 1000,
      );
      final grant = await protection.enterProtection(
        _uuid,
        AuthProtectionKind.communityPrepare,
        controlV2NewNonce(),
      );
      await clock(120000);
      // The old barrier identity opens no new protected work after expiry.
      await expectLater(
        raw('beginProtected', {
          'barrierId': grant.barrierId,
          'ownerId': grant.ownerId,
          'generation': grant.barrierGeneration,
          'dbUuid': _uuid,
          'kind': 'community_prepare',
        }, controlV2NewNonce()),
        throwsA(isA<ControlError>()),
      );
      expect((await rows())['permit'], 1);
      expect((await rows())['barrier'], 1);
    });

    test(
      'protection work ended after expiry frees the barrier for takeover',
      () async {
        final protection = M1fAuthProtection(
          client: client,
          broker: broker,
          ttlMs: 1000,
        );
        final grant = await protection.enterProtection(
          _uuid,
          AuthProtectionKind.communityPrepare,
          controlV2NewNonce(),
        );
        await clock(120000);
        // Ending the actual work frees the barrier: close, release, take over.
        await protection.actualProtectedEnd(grant);
        await protection.releaseBarrier(grant);
        final b = controlV2NewNonce();
        final taken = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(taken.code, 'Held');
        await raw('releaseStop', {
          'barrierId': taken.data['barrierId'],
          'ownerId': 'o2',
          'generation': taken.data['generation'],
        }, b);
        expect((await rows())['barrier'], 0);
        expect((await rows())['permit'], 0);
      },
    );
  });

  group('fault transparency (ch8 narrow port)', () {
    test(
      'injected native fault surfaces and never resolves silently',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        final id = held.data['barrierId'] as String;
        final gen = held.data['generation'];
        await host.command({
          'op': 'inject_tx_failure',
          'businessMethod': 'releaseStop',
          'point': 'before_receipt',
        });
        // The one-shot AOSP inject_tx_failure hook throws StorageWait (not
        // Fault): the fault surfaces instead of a silent success or a masked
        // retry, and the barrier is NOT auto-released. See the corrupted-store
        // test below for the persistent Fault half. The refused intent wedges
        // the settle lane, so host rows are the only assertions after it.
        Object? code;
        try {
          await raw('releaseStop', {
            'barrierId': id,
            'ownerId': 'o1',
            'generation': gen,
          }, a);
        } on ControlError catch (e) {
          code = e.code;
        }
        expect(code, 'StorageWait');
        expect((await rows())['barrier'], 1);
      },
    );

    test(
      'corrupted store stays Fault with no resurrection in the same process',
      () async {
        final consumer = controlV2NewNonce();
        final handle = await enterDriver(consumer);
        expect(
          (await raw('enterUnit', {'handle': handle}, consumer)).code,
          'Running',
        );
        // Real damage, not a seeded flag: rewrite the participant row's state
        // to a value outside the native enum while the host is idle between
        // RPCs. The next native read latches the process fault flag
        // (CampaignLedger stored()/tx/checkOwner), so every later call in the
        // same process keeps failing with Fault — no resurrection.
        final db = await databaseFactoryFfi.openDatabase(
          '${host.directory.path}/android-control.db',
        );
        try {
          final found = await db.rawQuery(
            'SELECT body FROM participant WHERE id=?',
            [handle],
          );
          expect(found, hasLength(1));
          final body = Map<String, Object?>.from(
            jsonDecode(found.single['body'] as String) as Map,
          );
          expect(body['state'], 'Running');
          body['state'] = 'BogusState';
          expect(
            await db.rawUpdate('UPDATE participant SET body=? WHERE id=?', [
              jsonEncode(body),
              handle,
            ]),
            1,
          );
        } finally {
          await db.close();
        }
        Future<String> codeOf(Future<ControlReply> Function() run) async {
          try {
            final reply = await run();
            return 'OK:${reply.code}';
          } on ControlError catch (e) {
            return '${e.code}:${e.message}';
          }
        }

        // First touch after corruption: native Fault (message null proves
        // it is not a lane Wait translation), and the latch engages.
        expect(
          await codeOf(() => raw('heartbeat', {'handle': handle}, consumer)),
          'Fault:null',
        );
        // The latched process never resurrects: status and end keep failing
        // with native Fault in the same process (lane-free calls, so this is
        // the native latch — not the client lane wedge).
        expect(await codeOf(() => client.status()), startsWith('Fault'));
        expect(
          await codeOf(() => raw('end', {'handle': handle}, consumer)),
          startsWith('Fault'),
        );
        // A fresh client has clean lanes: its calls reach the faulted native
        // directly and also fail with Fault — the latch is process-wide, not
        // per-transport.
        final fresh = CampaignControlClient(
          (method, args) => host.invoke(method, args),
          newRequestId: controlV2NewNonce,
          broker: OwnershipBroker(),
        );
        Future<String> freshCode(Future<ControlReply> Function() run) async {
          try {
            final reply = await run();
            return 'OK:${reply.code}';
          } on ControlError catch (e) {
            return '${e.code}:${e.message}';
          }
        }

        expect(await freshCode(() => fresh.status()), 'Fault:null');
        expect(
          await freshCode(
            () => fresh.execute(
              fresh.request(
                method: 'enterOrCoalesceDriver',
                payload: {'dbUuid': _uuid},
                consumerOwner: controlV2NewNonce(),
                consume: (_, _) => ControlConsumption.observed,
              ),
            ),
          ),
          'Fault:null',
        );
      },
    );
  });
}
