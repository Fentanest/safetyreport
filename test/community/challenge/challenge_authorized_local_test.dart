import 'dart:async';
import 'dart:typed_data';
import 'package:safetyreport/community/auth/authorized_sql.dart';
import 'package:safetyreport/community/v3/upload.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart' as core;
import 'package:safetyreport/community/auth/product_auth_fence.dart';
import 'package:safetyreport/community/challenge/challenge_coordinator.dart';
import 'package:safetyreport/community/challenge/challenge_join.dart';
import 'package:safetyreport/community/challenge/challenge_gate.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import '../../support/product_unit_harness.dart';
import '../m1d_m1e_test_support.dart' show NoNetwork;
import 'm1e_support.dart' as data;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ProductUnitHarness h;
  late String scope;
  setUp(() async {
    h = ProductUnitHarness();
    await h.open(
      owner: data.account,
      context: {...data.liveContext(), 'contributor_fingerprint': 'fp'},
    );
    scope = v3StateScope(
      owner: data.account,
      dataset: data.dataset,
      local: await h.store.localDatasetId(),
    );
    await SqlV3State(h.store.db, scope).initialize();
    await SqlV3State(
      h.store.db,
      scope,
    ).write('ack:fixture', {'protocol': 3, 'challenge': null});
  });
  tearDown(() => h.close());
  test(
    'actual local recovery commits disposition through original unit writers with HTTP zero',
    () async {
      final network = NoNetwork();
      await h.run<void>('U-C.local', (session, fence) async {
        final state = authorizedV3StateRoot(
          database: h.store.db,
          ticket: session.ticket,
          write: session.write,
          scope: scope,
        );
        final coordinator = ChallengeCoordinator(
          db: h.store.db,
          writeRunner: session.write,
          scope: scope,
          transport: network,
          workerOwner: 'local',
          state: state,
          join: V3ChallengeJoin(
            owner: data.account,
            liveContext: (tx) => h.store.activeContext(tx),
          ),
          currentAccount: () async => data.account,
          appVersion: '2.7.0',
          clock: () => data.t0,
        );
        final out = await coordinator.sweep();
        expect(out.processed, 1);
        expect(out.storageWait, isFalse);
      });
      expect(network.calls, 0);
      expect(
        await SqlV3State(h.store.db, scope).read('chdisp:ack:fixture'),
        isNotNull,
      );
      expect(await h.native.count('permit', where: "state!='closed'"), 0);
      final rows = await h.native.l.rows('permit');
      expect(rows, isNotEmpty);
      expect(rows.every((r) => r['holder_handle'] == h.unitHandle), isTrue);
    },
  );
  test(
    'individual child revoke keeps driver Running and prevents all local SQL compensation',
    () async {
      final started = Completer<void>(), release = Completer<void>();
      final gate = ChallengeStorageGate();
      final work = h.run<void>('U-C.local', (session, fence) async {
        final state = authorizedV3StateRoot(
          database: h.store.db,
          ticket: session.ticket,
          write: session.write,
          scope: scope,
        );
        started.complete();
        await release.future;
        await ChallengeCoordinator(
          db: h.store.db,
          writeRunner: session.write,
          scope: scope,
          transport: NoNetwork(),
          workerOwner: 'local',
          state: state,
          join: V3ChallengeJoin(
            owner: data.account,
            liveContext: (tx) => h.store.activeContext(tx),
          ),
          currentAccount: () async => data.account,
          appVersion: '2.7.0',
          clock: () => data.t0,
          gate: gate,
        ).sweep();
      });
      final rejected = expectLater(
        work,
        throwsA(
          isA<core.AuthFenceWait>().having(
            (e) => e.code,
            'code',
            'write_not_granted',
          ),
        ),
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await work.then<void>((_) {}, onError: (Object _, StackTrace _) {});
      });
      await started.future;
      await h.client.revoke(h.unitHandle!);
      expect(await h.native.pstate(h.driverHandle!), 'running');
      expect(await h.native.pstate(h.unitHandle!), 'fenced');
      release.complete();
      await rejected;
      expect(
        await SqlV3State(h.store.db, scope).read('chdisp:ack:fixture'),
        isNull,
      );
      expect(await SqlV3State(h.store.db, scope).read('chsweep'), isNull);
      expect(gate.activeNotBefore(data.t0), isNull);
      expect(await h.native.count('permit'), 0);
    },
  );
  for (final denied in [false, true]) {
    test(
      'ACK disposition and queue join are atomic through the original writer (denied=$denied)',
      () async {
        final state = SqlV3State(h.store.db, scope);
        // Canonical synthetic seed uses the approved uploader; it is outside the
        // local body. The local body itself neither constructs nor calls uploader.
        final api = data.ChallengeApi(challenge: data.challengeJson());
        await V3Upload(
          runId: () async => '11111111-1111-4111-8111-111111111111',
          api: api,
          state: state,
          session: () async => data.issued(),
          sequence: (_) async => 1,
          sign: (_) async => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
          current: () async => true,
          now: () => data.t0,
        ).run(
          inputs: [data.input()],
          version: '2.7.0',
          trigger: 'manual',
          datasetKey: data.dataset,
          accountId: data.account,
          binding: {
            'connection_id': data.connection,
            'consent_grant_id': data.grant,
            'writer_epoch': 7,
          },
        );
        // Exclude the earlier no-challenge fixture copy from this exact join case.
        await state.remove('ack:fixture');
        var guards = 0;
        final gate = ChallengeStorageGate();
        final network = NoNetwork();
        final work = h.run<void>('U-C.local', (session, fence) async {
          final guarded = authorizedV3StateRoot(
            database: h.store.db,
            ticket: session.ticket,
            write: session.write,
            scope: scope,
            transactionCurrent: (_) async {
              guards++;
              return !denied || guards != 4;
            },
          );
          await ChallengeCoordinator(
            db: h.store.db,
            writeRunner: session.write,
            scope: scope,
            transport: network,
            workerOwner: 'local',
            state: guarded,
            join: V3ChallengeJoin(
              owner: data.account,
              liveContext: (tx) => h.store.activeContext(tx),
            ),
            currentAccount: () async => data.account,
            appVersion: '2.7.0',
            clock: () => data.t0,
            gate: gate,
          ).sweep();
        });
        if (denied) {
          await expectLater(work, throwsA(isA<AuthStale>()));
        } else {
          await work;
        }
        if (denied) expect(guards, 4);
        expect(network.calls, 0);
        expect(api.sent, hasLength(1));
        expect(await state.entries('chdisp:'), denied ? isEmpty : hasLength(1));
        expect(
          await ChallengeStore(h.store.db, scope).all(),
          denied ? isEmpty : hasLength(1),
        );
        expect(
          gate.activeNotBefore(data.t0),
          isNull,
          reason:
              'domain permission decline does not increment storage failures',
        );
        expect(await h.native.count('permit', where: "state!='closed'"), 0);
      },
    );
  }
}
