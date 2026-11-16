// Barrier and permit lifecycle retained requirements ported onto typed v2 +
// actual Kotlin host. Covers the v1 control_barrier_test demands that the
// reduced contract keeps: Busy/Stop handling, expiry and takeover, late and
// foreign release codes, Fenced permit kinds, and the permit/driver state
// tables' key cells. Planner/outcome/delivery demands are retired products.
// New-owner takeover after expiry uses the host clock (no sleeps).
// raw() is the raw-transport path (no semantic onCancelled): a rejected
// intent holds its lane, so each test ends its lane with at most one native
// error (see the tables file's wedge test for the pinned behavior).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _uuid = '30000000-0000-4000-8000-000000000002';

Future<ControlV2NativeProcess> _startHost() async {
  final executable = Platform.environment['SR_CONTROL_V2_HOST'];
  if (executable == null || !File(executable).existsSync()) {
    throw StateError(
      'SR_CONTROL_V2_HOST must name the actual retained Kotlin host',
    );
  }
  return ControlV2NativeProcess.start(executable);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late CampaignControlClient client;
  late Directory directory;
  CommunityStore? store;
  setUp(() async {
    sqfliteFfiInit();
    host = await _startHost();
    directory = await Directory.systemTemp.createTemp('retained-barrier-');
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
  });
  tearDown(() async {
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

  /// One consumer owns a whole barrier lifecycle, like the product adapters.
  /// Async body so synchronous contract-validation throws surface as the
  /// returned future's error (catchable by expectLater).
  Future<ControlReply> raw(
    String method,
    Map<String, Object?> payload,
    String consumer, {
    void Function(ControlV2Result)? onReply,
  }) async {
    return client.execute(
      client.request(
        method: method,
        payload: payload,
        consumerOwner: consumer,
        consume: (request, reply) {
          onReply?.call(reply);
          return ControlConsumption.observed;
        },
      ),
    );
  }

  Future<void> clock(int ms) async {
    await host.command({'op': 'clock', 'by': ms});
  }

  group('stop, expiry and takeover (T10/T11/R8/barrier table)', () {
    test(
      'Held stop blocks a second acquire until the holder releases',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        expect(held.code, 'Held');
        expect(held.data['generation'], 1);
        final busy = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, controlV2NewNonce());
        expect(busy.code, 'Busy');
        final released = await raw('releaseStop', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
        }, a);
        expect(released.code, 'Released');
        expect((await rows())['barrier'], 0);
      },
    );

    test('T01 normal lifecycle: write, close, end, drain in order', () async {
      final consumer = controlV2NewNonce();
      String? handle;
      await raw(
        'enterOrCoalesceDriver',
        {'dbUuid': _uuid},
        consumer,
        onReply: (reply) {
          if (reply.code == 'Reserved') {
            handle = reply.data['handle'] as String;
          }
        },
      );
      expect(
        (await raw('enterUnit', {'handle': handle!}, consumer)).code,
        'Running',
      );
      final begin = await raw('beginWrite', {
        'handle': handle!,
        'dbUuid': _uuid,
      }, consumer);
      expect(begin.code, 'Granted');
      expect(
        (await raw('enterWrite', {
          'permitId': begin.data['permitId'],
        }, consumer)).code,
        'InUse',
      );
      expect(
        (await raw('actualTxnEnd', {
          'permitId': begin.data['permitId'],
        }, consumer)).code,
        'Closed',
      );
      expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
      final a = controlV2NewNonce();
      final held = await raw('acquireStop', {
        'ownerId': 'o1',
        'ttlMs': 5000,
      }, a);
      expect(held.code, 'Held');
      expect(
        (await raw('drain', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
        }, a)).code,
        'Drained',
      );
      expect(
        (await raw('releaseStop', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
        }, a)).code,
        'Released',
      );
      final snap = await rows();
      expect(snap['participant'], 0);
      expect(snap['permit'], 0);
      expect(snap['barrier'], 0);
    });

    test(
      'T09 renew keeps Held, release closes, renew after release is unknown',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 60000,
        }, a);
        expect(held.code, 'Held');
        final renewed = await raw('renewStop', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
          'ttlMs': 60000,
        }, a);
        expect(renewed.code, 'Held');
        expect(
          (await raw('releaseStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
          }, a)).code,
          'Released',
        );
        // The released row is collected: renewing it is unknown, not Held.
        await expectLater(
          raw('renewStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
            'ttlMs': 60000,
          }, a),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await rows())['barrier'], 0);
      },
    );

    test(
      'acquireStop rejects out-of-range ttl without creating a barrier',
      () async {
        final a = controlV2NewNonce();
        // The typed contract itself rejects the payload before any native
        // call happens, so no barrier row can be created. The call is
        // wrapped so the synchronous validation throw becomes a future.
        await expectLater(
          Future.sync(
            () => raw('acquireStop', {'ownerId': 'o1', 'ttlMs': 10}, a),
          ),
          throwsA(isA<ControlV2ProtocolError>()),
        );
        expect((await rows())['barrier'], 0);
      },
    );

    test(
      'expired Held goes Stale: renew is Lost, takeover Acquired, old release is harmless',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 1000,
        }, a);
        expect(held.code, 'Held');
        final barrierId = held.data['barrierId'] as String;
        final generation = held.data['generation'] as int;
        await clock(120000);
        final renew = await raw('renewStop', {
          'barrierId': barrierId,
          'ownerId': 'o1',
          'generation': generation,
          'ttlMs': 5000,
        }, a);
        expect(renew.code, 'Lost');
        final b = controlV2NewNonce();
        final taken = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(taken.code, 'Held');
        expect(taken.data['generation'], isNot(generation));
        // The dead barrier accepts the late release as a no-op (it can no
        // longer gate anything); what matters is the live barrier is
        // untouched: the new owner still holds it alone.
        final late = await raw('releaseStop', {
          'barrierId': barrierId,
          'ownerId': 'o1',
          'generation': generation,
        }, a);
        expect(late.code, 'Released');
        final stillHeld = await raw('releaseStop', {
          'barrierId': taken.data['barrierId'],
          'ownerId': 'o2',
          'generation': taken.data['generation'],
        }, b);
        expect(stillHeld.code, 'Released');
        expect((await rows())['barrier'], 0);
      },
    );

    test(
      'takeover barrier rejects the old barrier identity for new protected work',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 1000,
        }, a);
        final barrierId = held.data['barrierId'] as String;
        final generation = held.data['generation'] as int;
        final drained = await raw('drain', {
          'barrierId': barrierId,
          'ownerId': 'o1',
          'generation': generation,
        }, a);
        expect(drained.code, 'Drained');
        await clock(120000);
        final b = controlV2NewNonce();
        final taken = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(taken.code, 'Held');
        // The old row is Stale, not Held: the native side refuses the old
        // identity instead of opening work under it.
        await expectLater(
          raw('beginProtected', {
            'barrierId': barrierId,
            'ownerId': 'o1',
            'generation': generation,
            'dbUuid': _uuid,
            'kind': 'personal_destructive',
          }, a),
          throwsA(
            isA<ControlError>().having(
              (e) => e.code,
              'code',
              'InvalidTransition',
            ),
          ),
        );
        await raw('releaseStop', {
          'barrierId': taken.data['barrierId'],
          'ownerId': 'o2',
          'generation': taken.data['generation'],
        }, b);
      },
    );

    test(
      'T10 open InUse permit blocks takeover and release; expiry does not free it',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 1000,
        }, a);
        final begun = await raw('beginProtected', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
          'dbUuid': _uuid,
          'kind': 'community_prepare',
        }, a);
        expect(begun.code, 'Granted');
        expect(
          (await raw('enterProtected', {
            'permitId': begun.data['permitId'],
          }, a)).code,
          'InUse',
        );
        final b = controlV2NewNonce();
        expect(
          (await raw('acquireStop', {'ownerId': 'o2', 'ttlMs': 5000}, b)).code,
          'Busy',
        );
        expect(
          (await raw('renewStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
            'ttlMs': 60000,
          }, a)).code,
          'Held',
        );
        expect(
          (await raw('releaseStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
          }, a)).code,
          'Busy',
        );
        await clock(120000);
        // Expiry does not free a live permit: takeover stays blocked and the
        // old release stays unconfirmed until the actual close.
        expect(
          (await raw('acquireStop', {'ownerId': 'o2', 'ttlMs': 5000}, b)).code,
          'Busy',
        );
        expect(
          (await raw('releaseStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
          }, a)).code,
          'Busy',
        );
        expect(
          (await raw('closeProtected', {
            'permitId': begun.data['permitId'],
          }, a)).code,
          'Closed',
        );
        expect(
          (await raw('releaseStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
          }, a)).code,
          'Released',
        );
        final taken = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(taken.code, 'Held');
        expect(taken.data['generation'], isNot(held.data['generation']));
        await raw('releaseStop', {
          'barrierId': taken.data['barrierId'],
          'ownerId': 'o2',
          'generation': taken.data['generation'],
        }, b);
        expect((await rows())['barrier'], 0);
      },
    );

    test(
      'release replay repeats the same result and a foreign consumer cannot release',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        final args = {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
        };
        // Same intent executed twice: the retired replay repeats the result,
        // it never issues a second release.
        final intent = client.request(
          method: 'releaseStop',
          payload: args,
          consumerOwner: a,
          consume: (_, _) => ControlConsumption.observed,
        );
        expect((await client.execute(intent)).code, 'Released');
        expect((await client.execute(intent)).code, 'Released');
        final b = controlV2NewNonce();
        final other = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(other.code, 'Held');
        // A stranger with a different consumer cannot touch the live barrier.
        await expectLater(
          raw('releaseStop', {
            'barrierId': other.data['barrierId'],
            'ownerId': 'o1',
            'generation': other.data['generation'],
          }, a),
          throwsA(
            isA<ControlError>().having(
              (e) => e.code,
              'code',
              'IntentOwnerMismatch',
            ),
          ),
        );
        expect((await rows())['barrier'], 1);
      },
    );

    test(
      'wrong owner and long-gone barriers are unknown, never released',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, a);
        expect(
          (await raw('releaseStop', {
            'barrierId': held.data['barrierId'],
            'ownerId': 'o1',
            'generation': held.data['generation'],
          }, a)).code,
          'Released',
        );
        final b = controlV2NewNonce();
        final other = await raw('acquireStop', {
          'ownerId': 'o2',
          'ttlMs': 5000,
        }, b);
        expect(other.code, 'Held');
        // Same consumer but a wrong owner: unknown, denied.
        await expectLater(
          raw('releaseStop', {
            'barrierId': other.data['barrierId'],
            'ownerId': 'intruder',
            'generation': other.data['generation'],
          }, b),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
      },
    );
  });

  group('Fenced permits and kinds (T34/R8)', () {
    test(
      'expired Granted permit is collected and the barrier becomes acquirable',
      () async {
        final a = controlV2NewNonce();
        final held = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 1000,
        }, a);
        final begun = await raw('beginProtected', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
          'dbUuid': _uuid,
          'kind': 'community_prepare',
        }, a);
        expect(begun.code, 'Granted');
        await clock(120000);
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
        await raw('releaseStop', {
          'barrierId': held.data['barrierId'],
          'ownerId': 'o1',
          'generation': held.data['generation'],
        }, a);
        // CORRECTION-45 Item4 (protected Granted expiry): the expired permit
        // row and the barrier it references are retained until the original
        // closeProtected→Closed; then both are collected.
        expect((await rows())['permit'], 1);
        expect(
          (await raw('closeProtected', {
            'permitId': begun.data['permitId'],
          }, a)).code,
          'Closed',
        );
        expect((await rows())['permit'], 0);
        expect((await rows())['barrier'], 0);
      },
    );

    test('Fenced participant admits community_prepare only', () async {
      final consumer = controlV2NewNonce();
      String? handle;
      await raw(
        'enterOrCoalesceDriver',
        {'dbUuid': _uuid},
        consumer,
        onReply: (reply) {
          if (reply.code == 'Reserved') {
            handle = reply.data['handle'] as String;
          }
        },
      );
      expect(
        (await raw('enterUnit', {'handle': handle!}, consumer)).code,
        'Running',
      );
      expect(
        (await raw('revoke', {'handle': handle!}, consumer)).code,
        'Fenced',
      );
      final a = controlV2NewNonce();
      final held = await raw('acquireStop', {
        'ownerId': 'o1',
        'ttlMs': 5000,
      }, a);
      Map<String, Object?> argsFor(String kind) => {
        'barrierId': held.data['barrierId'],
        'ownerId': 'o1',
        'generation': held.data['generation'],
        'dbUuid': _uuid,
        'kind': kind,
      };
      final community = await raw(
        'beginProtected',
        argsFor('community_prepare'),
        a,
      );
      expect(community.code, 'Granted');
      final destructive = await raw(
        'beginProtected',
        argsFor('personal_destructive'),
        a,
      );
      expect(destructive.code, isNot('Granted'));
      final reset = await raw('beginProtected', argsFor('db_reset'), a);
      expect(reset.code, isNot('Granted'));
      expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
      await raw('releaseStop', {
        'barrierId': held.data['barrierId'],
        'ownerId': 'o1',
        'generation': held.data['generation'],
      }, a);
      expect((await rows())['participant'], 0);
    });
  });

  group('permit state cells (permit table)', () {
    test(
      'Granted permit closes without entering; Closed enter is unknown, not a grant',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': handle!}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle!,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('abandonWrite', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        // The closed row is collected: a late enter is unknown, not a grant.
        // (Native errors do not retire the intent, so nothing follows on the
        // work lane in this test; settle-lane close still works.)
        await expectLater(
          raw('enterWrite', {'permitId': permit}, consumer),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
        final snap = await rows();
        expect(snap['participant'], 0);
        expect(snap['permit'], 0);
      },
    );

    test(
      'InUse abandon fails without closing, and the open permit blocks end',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': handle!}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle!,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'InUse',
        );
        // An open permit blocks the driver end.
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Busy');
        // Abandoning an entered permit is refused with a native error.
        // The failed intent stays unconfirmed, so this is the last
        // transport call of the test.
        await expectLater(
          raw('abandonWrite', {'permitId': permit}, consumer),
          throwsA(
            isA<ControlError>().having(
              (e) => e.code,
              'code',
              'InvalidTransition',
            ),
          ),
        );
        final snap = await rows();
        expect(snap['participant'], 1);
        expect(snap['permit'], 1);
      },
    );

    test(
      'InUse permit closes through actual end, then the driver ends',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': handle!}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle!,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final permit = begin.data['permitId'] as String;
        expect(
          (await raw('enterWrite', {'permitId': permit}, consumer)).code,
          'InUse',
        );
        expect(
          (await raw('actualTxnEnd', {'permitId': permit}, consumer)).code,
          'Closed',
        );
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
        final snap = await rows();
        expect(snap['participant'], 0);
        expect(snap['permit'], 0);
      },
    );
  });

  group('stop-held entry, open permits and expiry (T03/T04/T05/T06/T10)', () {
    test(
      'T03 Reserved driver refused by Held stop ends never-entered, next entry is Reserved',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, stopper);
        expect(stop.code, 'Held');
        // CORRECTION-45 item4: automatic never_entered is not original
        // cleanup confirmation. Original end must still confirm its own row.
        final late = await raw('enterUnit', {'handle': handle!}, consumer);
        expect(late.code, 'Ended');
        expect(late.grant, false);
        expect((await rows())['participant'], 1);
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
        expect((await rows())['participant'], 0);
      },
    );

    test('T03b a dead reservation does not trap the next entry', () async {
      final consumer = controlV2NewNonce();
      String? first;
      await raw(
        'enterOrCoalesceDriver',
        {'dbUuid': _uuid},
        consumer,
        onReply: (reply) {
          if (reply.code == 'Reserved') {
            first = reply.data['handle'] as String;
          }
        },
      );
      final stopper = controlV2NewNonce();
      final stop = await raw('acquireStop', {
        'ownerId': 'o1',
        'ttlMs': 5000,
      }, stopper);
      expect(stop.code, 'Held');
      // The stop ended the unentered reservation; once the stop itself is
      // gone the next entry reserves anew instead of coalescing into it.
      await raw('releaseStop', {
        'barrierId': stop.data['barrierId'],
        'ownerId': 'o1',
        'generation': stop.data['generation'],
      }, stopper);
      String? second;
      final again = await raw(
        'enterOrCoalesceDriver',
        {'dbUuid': _uuid},
        consumer,
        onReply: (reply) {
          if (reply.code == 'Reserved') {
            second = reply.data['handle'] as String;
          }
        },
      );
      expect(again.code, 'Reserved');
      expect(second, isNotNull);
      expect(second, isNot(first));
      expect((await raw('end', {'handle': second!}, consumer)).code, 'Ended');
      expect(
        (await rows())['participant'],
        1,
        reason: 'first auto-Ended reservation still owns cleanup',
      );
      expect((await raw('end', {'handle': first!}, consumer)).code, 'Ended');
      expect((await rows())['participant'], 0);
    });

    test(
      'T04 Granted permit cancelled by stop: enter denied, no SQL side effects',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': handle!}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle!,
          'dbUuid': _uuid,
        }, consumer);
        expect(begin.code, 'Granted');
        final stopper = controlV2NewNonce();
        final stop = await raw('acquireStop', {
          'ownerId': 'o1',
          'ttlMs': 5000,
        }, stopper);
        expect(stop.code, 'Held');
        // The stop closed the unused Granted permit: a late enter observes
        // Closed, is not a grant, and no SQL could have run for it.
        // CORRECTION-45 Item4: that automatic Closed is not original cleanup,
        // so the row stays until the original abandonWrite→Closed (Foreign is
        // valid only after that required cleanup).
        final late = await raw('enterWrite', {
          'permitId': begin.data['permitId'],
        }, consumer);
        expect((late.code, late.grant), ('Closed', false));
        expect((await rows())['permit'], 1);
        expect(
          (await raw('abandonWrite', {
            'permitId': begin.data['permitId'],
          }, consumer)).code,
          'Closed',
        );
        expect((await rows())['permit'], 0);
        await expectLater(
          raw('enterWrite', {'permitId': begin.data['permitId']}, consumer),
          throwsA(isA<ControlError>().having((e) => e.code, 'code', 'Foreign')),
        );
        expect((await rows())['participant'], 1);
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        expect((await rows())['participant'], 0);
      },
    );

    test(
      'T05 InUse write sees Timeout drain until its actual end, then DrainedFenced',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': handle!}, consumer)).code,
          'Running',
        );
        final begin = await raw('beginWrite', {
          'handle': handle!,
          'dbUuid': _uuid,
        }, consumer);
        expect(
          (await raw('enterWrite', {
            'permitId': begin.data['permitId'],
          }, consumer)).code,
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
          (await raw('actualTxnEnd', {
            'permitId': begin.data['permitId'],
          }, consumer)).code,
          'Closed',
        );
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
        await raw('releaseStop', {
          'barrierId': stop.data['barrierId'],
          'ownerId': 'o1',
          'generation': stop.data['generation'],
        }, stopper);
        final snap = await rows();
        expect(snap['participant'], 0);
        expect(snap['permit'], 0);
      },
    );

    test(
      'T06 long time and missed heartbeats do not delete a Fenced participant',
      () async {
        final consumer = controlV2NewNonce();
        String? handle;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              handle = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': handle!}, consumer)).code,
          'Running',
        );
        expect(
          (await raw('revoke', {'handle': handle!}, consumer)).code,
          'Fenced',
        );
        await clock(600000);
        final beat = await raw('heartbeat', {'handle': handle!}, consumer);
        expect(beat.code, 'Fenced');
        expect((await rows())['participant'], 1);
        expect((await raw('end', {'handle': handle!}, consumer)).code, 'Ended');
        expect((await rows())['participant'], 0);
      },
    );

    test(
      'T07 open child keeps the driver end Busy; T08 unfinished finish is rejected by the contract',
      () async {
        final consumer = controlV2NewNonce();
        String? driver;
        await raw(
          'enterOrCoalesceDriver',
          {'dbUuid': _uuid},
          consumer,
          onReply: (reply) {
            if (reply.code == 'Reserved') {
              driver = reply.data['handle'] as String;
            }
          },
        );
        expect(
          (await raw('enterUnit', {'handle': driver!}, consumer)).code,
          'Running',
        );
        final child = await raw('reserveUnit', {
          'dbUuid': _uuid,
          'parentHandle': driver!,
          'unit': 'U-C.local',
          'covered': true,
        }, consumer);
        expect(child.code, 'Reserved');
        final childHandle = child.data['handle'] as String;
        expect(
          (await raw('enterUnit', {'handle': childHandle}, consumer)).code,
          'Running',
        );
        // Open child keeps the driver end Busy.
        expect((await raw('end', {'handle': driver!}, consumer)).code, 'Busy');
        // The typed contract only allows a finished finish: resourcesEnded
        // must be true, so an unfinished finish is rejected before native.
        await expectLater(
          Future.sync(
            () => raw('finishDriverWithoutPlan', {
              'handle': driver!,
              'resourcesEnded': false,
              'outcome': 'yield',
            }, consumer),
          ),
          throwsA(isA<ControlV2ProtocolError>()),
        );
        expect(
          (await raw('end', {'handle': childHandle}, consumer)).code,
          'Ended',
        );
        expect(
          (await raw('finishDriverWithoutPlan', {
            'handle': driver!,
            'resourcesEnded': true,
            'outcome': 'yield',
          }, consumer)).code,
          'Ended',
        );
        expect((await rows())['participant'], 0);
      },
    );
  });
}
