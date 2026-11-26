// Actual kernel Session/SQLite plus Flutter's real method-channel codec. This
// does not claim an Android FlutterEngine/WorkManager integration or queue event.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/worker_finish.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../community/auth/auth_fence_fixture.dart';
import '../../support/fixture_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.fentanest.mysafetyreport/community_work');
  for (final stopped in [false, true]) {
    test(
      'original cleanup progress resumes same worker after stop=$stopped without reentry or polling',
      () async {
        final native = await AuthProductHostFixture.createUnbound();
        final local = FenceFixture();
        await local.open();
        await local.store.setMeta(
          'db_incarnation',
          AuthProductHostFixture.dbUuid,
        );
        final broker = OwnershipBroker();
        final commands = <String, String>{}, releaseNonces = <String>{};
        var failRelease = false, finishedCalls = 0;
        final nativeFinished = Completer<void>();
        final packets = <String>[];
        final client = CampaignControlClient(
          (method, args) async {
            if (method == 'stageRequest') {
              commands[(args['ticket'] as Map)['intentNonce'] as String] =
                  (args['command'] as Map)['businessMethod'] as String;
            }
            final handle = args['handle'];
            if (method == 'executeRequest' &&
                handle is Map &&
                commands[handle['intentNonce']] == 'releaseStop') {
              releaseNonces.add(handle['intentNonce'] as String);
              if (failRelease) {
                await native.host.command({
                  'op': 'inject_tx_failure',
                  'businessMethod': 'releaseStop',
                  'point': 'before_receipt',
                });
              }
            }
            return native.host.invoke(method, args);
          },
          broker: broker,
          newRequestId: controlV2NewNonce,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              final reply = await native.host.command({
                'op': 'worker.${call.method}',
                if (call.arguments != null) 'args': call.arguments,
              });
              if (reply.containsKey('retryable')) {
                throw PlatformException(
                  code: reply['code'] as String,
                  details: reply,
                );
              }
              if (call.method == 'finish') {
                finishedCalls++;
                packets.add(controlV2Canonical(call.arguments));
                if (!nativeFinished.isCompleted) nativeFinished.complete();
              }
              return reply;
            });
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        try {
          await native.host.command({
            'op': 'new_session',
            'kind': 'worker',
            'task': 'community-upload-wake-v3',
          });
          broker.observeWorkerReady(await readWorkerReady(channel));
          final session = broker.bindWorkerSession(WorkerMode.legacy)!;
          final bootstrap = await AuthControlBootstrap(
            firstBind: FixtureFirstBind(),
            client: client,
            newId: controlV2NewNonce,
            bootstrapDb: () async =>
                (await local.store.meta('db_incarnation'))!,
          ).run(endCapabilityOnFailure: true);
          expect(bootstrap.status, ControlBootstrapStatus.ran);
          final protection = M1fAuthProtection(client: client, broker: broker);
          final grant = await protection.enterProtection(
            AuthProductHostFixture.dbUuid,
            AuthProtectionKind.communityPrepare,
            controlV2NewNonce(),
          );
          await protection.runActual(grant, () async {
            await local.store.setMeta('worker_effect', 'actual');
          });
          await protection.actualProtectedEnd(grant);
          failRelease = true;
          await expectLater(
            protection.releaseBarrier(grant),
            throwsA(
              isA<ControlError>().having(
                (e) => e.code,
                'real transaction rollback',
                'StorageWait',
              ),
            ),
          );
          expect(
            await sendWorkerFinish(
              channel,
              session,
              const OwnedDispatchOutcome('executed'),
              broker: broker,
            ),
            OwnedWorkerFinishState.pending,
          );
          expect(session.finishPhase, WorkerFinishPhase.finishPending);
          expect(finishedCalls, 0);
          final before = await native.host.command({'op': 'snapshot'});
          expect(before['rootCount'], 1);
          expect(before['scopeClosed'], false);
          failRelease = false;
          if (stopped) {
            final stop = await native.host.command({'op': 'stop_admission'});
            expect((stop['controlState'] as Map)['closing'], true);
          }
          // An actual original-owner cleanup completes later. No call to the entry
          // function/sendWorkerFinish and no fabricated verified/pending state.
          await protection.releaseBarrier(grant);
          expect(releaseNonces, hasLength(1));
          expect(broker.pendingCleanups, isEmpty);
          try {
            await nativeFinished.future.timeout(const Duration(seconds: 3));
          } on TimeoutException {
            final stuck = await native.host.command({'op': 'snapshot'});
            await File(
              '${Directory.systemTemp.path}/control-worker-progress-fail-facts.json',
            ).writeAsString(
              jsonEncode({
                'phase': session.finishPhase.name,
                'nativeRoot': stuck['rootCount'],
                'nativeScopeClosed': stuck['scopeClosed'],
                'nativeSessionKind': (stuck['currentSession'] as Map)['kind'],
                'nativeRegistry': stuck['activeSessionCount'],
                'nativeBarrier': (stuck['rows'] as Map)['barrier'],
                'dartCleanup': broker.pendingCleanups.length,
                'finishCalls': finishedCalls,
              }),
            );
            fail(
              'original cleanup completed but the same worker never retried finish',
            );
          }
          await Future<void>(
            () {},
          ); // allow the real channel reply's microtasks
          expect(session.finishSent, true);
          expect(finishedCalls, 1);
          expect(packets, hasLength(1));
          final after = await native.host.command({'op': 'snapshot'});
          expect(after['rootCount'], 0);
          expect(after['scopeClosed'], true);
          expect(await local.store.meta('worker_effect'), 'actual');
          await Future<void>(() {});
          expect(
            finishedCalls,
            1,
            reason: 'no late retry after successful finish',
          );
        } finally {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
          AuthControlSharing.unbind();
          await native.dispose();
          await local.close();
        }
      },
    );
  }

  test(
    'failed completion finalizer is not progress and cannot spin its own retry',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final broker = OwnershipBroker();
      var closes = 0, finishes = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'finish') finishes++;
            return native.host.command({
              'op': 'worker.${call.method}',
              if (call.arguments != null) 'args': call.arguments,
            });
          });
      try {
        await native.host.command({
          'op': 'new_session',
          'kind': 'worker',
          'task': 'community-upload-wake-v3',
        });
        broker.observeWorkerReady(await readWorkerReady(channel));
        final session = broker.bindWorkerSession(WorkerMode.legacy)!;
        expect(
          await sendWorkerFinish(
            channel,
            session,
            const OwnedDispatchOutcome('deferred'),
            broker: broker,
            closeDatabase: () async {
              closes++;
              throw const FileSystemException('synthetic_close_failure');
            },
          ),
          OwnedWorkerFinishState.pending,
        );
        await Future<void>(() {});
        await Future<void>(() {});
        expect((closes, finishes), (1, 0));
        expect(session.finishPhase, WorkerFinishPhase.finishPending);
        final snapshot = await native.host.command({'op': 'snapshot'});
        expect(snapshot['initialized'], false);
        expect(snapshot['controlFilePresent'], false);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await native.dispose();
      }
    },
  );

  test(
    'success unsubscribes retries and never repeats the completed actual finalizer',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final broker = OwnershipBroker();
      var closes = 0, finishes = 0;
      Future<void> close() async {
        closes++;
        await Future<void>(() {});
      }

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'finish') finishes++;
            return native.host.command({
              'op': 'worker.${call.method}',
              if (call.arguments != null) 'args': call.arguments,
            });
          });
      try {
        await native.host.command({
          'op': 'new_session',
          'kind': 'worker',
          'task': 'community-upload-wake-v3',
        });
        broker.observeWorkerReady(await readWorkerReady(channel));
        final session = broker.bindWorkerSession(WorkerMode.legacy)!;
        expect(
          await sendWorkerFinish(
            channel,
            session,
            const OwnedDispatchOutcome('deferred'),
            broker: broker,
            closeDatabase: close,
          ),
          OwnedWorkerFinishState.sent,
        );
        await Future<void>(() {});
        expect(
          await sendWorkerFinish(
            channel,
            session,
            const OwnedDispatchOutcome('deferred'),
            broker: broker,
            closeDatabase: close,
          ),
          OwnedWorkerFinishState.sent,
        );
        await Future<void>(() {});
        expect((closes, finishes), (1, 1));
        expect(session.finishSent, true);
        final snapshot = await native.host.command({'op': 'snapshot'});
        expect(snapshot['scopeClosed'], true);
        expect(snapshot['initialized'], false);
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await native.dispose();
      }
    },
  );
}
