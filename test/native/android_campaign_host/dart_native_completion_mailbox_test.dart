// optlink-4.6 ACTUAL native mailbox ↔ ACTUAL Dart original source.
//
// Native side: the Kotlin host built from the Kotlin lane SHA (CompletionHostPort):
// production NativeCompletionSession serial/queue, NativeCompletionMailbox
// revisions, terminal pin, 250ms→1s→5s delivery expiry and ACK matching.
// Dart side: the production worker receipt (_WorkerProgressReceipt via
// sendWorkerFinish) and foreground ControlV2Transport handler.
//
// The only test transport is the platform hop the Android plugin performs:
// one native delivery is handed to Dart's registered completionProgress
// handler through the binary messenger, and Dart's returned ACK is forwarded
// to that delivery's native callback. A delivery may be dropped (native
// callback left hanging) or its ACK lost. No revision, terminal result,
// disposition, queue count or Pending verdict is fabricated here.
import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import 'package:safetyreport/services/worker_finish.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

const _work = MethodChannel('com.fentanest.mysafetyreport/community_work');
const _codec = StandardMethodCodec();

enum _Fate {
  /// Native callback never invoked; the event never reached Dart.
  hang,

  /// Dart handled the event; its ACK never reached native.
  ackLost,

  /// Dart handled the event and native received its ACK.
  forward,
}

/// Plugin-hop stand-in. Polling progress_events is the test's receive loop
/// for native sink output; it never calls finish or queries control state.
final class _NativeEvents {
  _NativeEvents(this.host);
  final ControlV2NativeProcess host;
  final terminalLog = <(int, _Fate, String?)>[];
  final ordinaryLog = <(int, String)>[];

  Future<Map<String, Object?>> snapshot() async =>
      ((await host.control({'op': 'progress_snapshot'}))['mailbox'] as Map)
          .cast<String, Object?>();
  Future<int> queued() async =>
      (await host.control({'op': 'progress_snapshot'}))['queued'] as int;

  Future<Map<String, Object?>> toDart(Map<String, Object?> event) {
    final done = Completer<Map<String, Object?>>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          campaignControlV2ChannelName,
          _codec.encodeMethodCall(MethodCall('completionProgress', event)),
          (data) {
            try {
              done.complete(
                (_codec.decodeEnvelope(data!) as Map).cast<String, Object?>(),
              );
            } catch (error, stack) {
              done.completeError(error, stack);
            }
          },
        );
    return done.future;
  }

  Future<void> _forward(int deliveryId, Map<String, Object?> ack) async {
    final reply = await host.control({
      'op': 'progress_ack',
      'deliveryId': deliveryId,
      'ack': ack,
    });
    expect(reply['forwarded'], true);
  }

  /// Hands every ordinary native delivery to Dart and forwards its ACK until a
  /// terminal delivery appears; that one is returned unhandled.
  Future<(int, Map<String, Object?>)> nextTerminal({
    Duration within = const Duration(seconds: 30),
  }) async {
    final until = DateTime.now().add(within);
    while (DateTime.now().isBefore(until)) {
      final events =
          (await host.control({'op': 'progress_events'}))['events'] as List;
      for (final raw in events) {
        final delivery = (raw as Map).cast<String, Object?>();
        final id = delivery['deliveryId'] as int;
        final event = (delivery['event'] as Map).cast<String, Object?>();
        if (event['terminalResult'] != null) return (id, event);
        final ack = await toDart(event);
        ordinaryLog.add((
          event['revision'] as int,
          ack['disposition'] as String,
        ));
        await _forward(id, ack);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    throw TimeoutException('native terminal delivery missing', within);
  }

  /// After ResultReceived only ordinary genuine progress that followed the
  /// terminal revision may still be offered; the applied source closes it.
  /// A terminal re-offer here would mean the receipt did not clear the pin.
  Future<List<(int, String)>> drainAfterReceipt(int terminalRevision) async {
    final seen = <(int, String)>[];
    final until = DateTime.now().add(const Duration(milliseconds: 1500));
    while (DateTime.now().isBefore(until)) {
      final events =
          (await host.control({'op': 'progress_events'}))['events'] as List;
      for (final raw in events) {
        final delivery = (raw as Map).cast<String, Object?>();
        final event = (delivery['event'] as Map).cast<String, Object?>();
        expect(event['terminalResult'], isNull, reason: 'pin not cleared');
        expect(event['revision'] as int, greaterThan(terminalRevision));
        final ack = await toDart(event);
        seen.add((event['revision'] as int, ack['disposition'] as String));
        await _forward(delivery['deliveryId'] as int, ack);
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return seen;
  }

  /// Applies [fate] to the next actual terminal delivery and returns Dart's
  /// disposition (null when the event never reached Dart).
  Future<(Map<String, Object?>, String?)> terminal(_Fate fate) async {
    final (id, event) = await nextTerminal();
    String? disposition;
    if (fate != _Fate.hang) {
      final ack = await toDart(event);
      disposition = ack['disposition'] as String;
      if (fate == _Fate.forward) await _forward(id, ack);
    }
    terminalLog.add((event['revision'] as int, fate, disposition));
    return (event, disposition);
  }
}

Future<Map<String, Object?>> _workerCommand(
  ControlV2NativeProcess host,
  String method,
  Object? args,
) => host.command({'op': 'worker.$method', 'args': ?args});

Never _platformFailure(Map<String, Object?> reply) =>
    throw PlatformException(code: reply['code'] as String, details: reply);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final records = <Map>[];
  setUp(() {
    records.clear();
    RuntimeDiagnostics.sink = (line) =>
        records.add(jsonDecode(line.substring('SR_U2 '.length)) as Map);
  });
  tearDown(() {
    RuntimeDiagnostics.sink = null;
    const MethodChannel(
      campaignControlV2ChannelName,
    ).setMethodCallHandler(null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_work, null);
  });
  void matchedWithoutIdentities(String method) {
    final groups = <Object?, List<Map>>{};
    for (final row in records.where(
      (r) => r['event'] == 'channel' && r['method'] == method,
    )) {
      groups.putIfAbsent(row['call'], () => []).add(row);
    }
    expect(groups, isNotEmpty);
    for (final pair in groups.values) {
      expect(pair, hasLength(2));
      expect(pair.first['stage'], 'call');
      expect(pair.last['stage'], anyOf('reply', 'error'));
    }
    final serialized = jsonEncode(records);
    for (final forbidden in [
      'packetDigest',
      'terminalResult',
      'sessionId',
      'completionId',
      'intentNonce',
      'capability',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  }

  // held: the original attempt's committed RPC reply is held while the event
  //       is received and then fails late.
  // exhausted: the committed reply and a cached replay are both lost; the
  //       source has already returned Pending when the event arrives.
  // rpcFirst: the committed RPC reply arrives before any terminal event.
  // idle: like exhausted, but the progress-scheduled replay (3 tries) is lost
  //       too, so the original source is idle Pending when the result arrives.
  for (final mode in ['held', 'exhausted', 'idle', 'rpcFirst']) {
    test(
      'worker $mode: actual rootClosed/Pending/changed-packet/queue progress then '
      'terminal delivery with finite event+ACK loss converges to receipt1',
      () async {
        final native = await AuthProductHostFixture.createUnbound();
        final host = native.host;
        final events = _NativeEvents(host);
        final broker = OwnershipBroker();
        final committed = Completer<Map<String, Object?>>(),
            heldReply = Completer<void>();
        final dartPackets = <String>[];
        final finishCodes = <String>[];
        var replays = 0;
        final reentered = Completer<void>(), heldReplay = Completer<void>();
        final client = CampaignControlClient(
          native.invoke,
          broker: broker,
          newRequestId: controlV2NewNonce,
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_work, (call) async {
              if (call.method != 'finish') {
                final reply = await _workerCommand(
                  host,
                  call.method,
                  call.arguments,
                );
                if (reply.containsKey('retryable')) _platformFailure(reply);
                return reply;
              }
              final packet = (call.arguments as Map).cast<String, Object?>();
              dartPackets.add(controlV2Canonical(packet));
              switch (dartPackets.length) {
                case 1:
                  // Actual serial: hold a real task ahead of the finish, then
                  // hold a tail behind it so the finish sees queued>1.
                  final head = (await host.control({
                    'op': 'serial_hold',
                  }))['gateId'];
                  final first = _workerCommand(host, 'finish', packet);
                  while (await events.queued() < 2) {
                    await Future<void>.delayed(const Duration(milliseconds: 5));
                  }
                  final tail = (await host.control({
                    'op': 'serial_hold',
                  }))['gateId'];
                  await host.control({'op': 'serial_release', 'gateId': head});
                  final pending = await first;
                  finishCodes.add(pending['code'] as String);
                  expect(pending['accepted'], isNull);
                  final state = await host.command({'op': 'snapshot'});
                  expect((state['controlState'] as Map)['scopeClosed'], true);
                  // A changed packet behind the same tail is rejected after the
                  // first finishPayload was stored; it is not the source.
                  final changed = jsonDecode(jsonEncode(packet)) as Map;
                  (changed['completion'] as Map)['ownerRevision'] =
                      ((changed['completion'] as Map)['ownerRevision'] as int) +
                      1;
                  final rejected = _workerCommand(host, 'finish', changed);
                  while (await events.queued() < 2) {
                    await Future<void>.delayed(const Duration(milliseconds: 5));
                  }
                  // Actual queue progress: the real tail task completes.
                  await host.control({'op': 'serial_release', 'gateId': tail});
                  finishCodes.add((await rejected)['code'] as String);
                  _platformFailure(pending);
                case 2:
                  final reply = await _workerCommand(host, 'finish', packet);
                  expect(reply.containsKey('code'), false, reason: '$reply');
                  committed.complete(reply);
                  if (mode == 'rpcFirst') return reply;
                  if (mode == 'held') await heldReply.future;
                  // Lost after the first finishReply was actually stored.
                  throw PlatformException(code: 'Unavailable');
                default:
                  // Cached native replay of the same committed reply, lost too.
                  final replay = await _workerCommand(host, 'finish', packet);
                  expect(replay, await committed.future);
                  replays++;
                  if (mode == 'idle' && replays == 4) reentered.complete();
                  if (mode == 'exhausted' && replays == 2) {
                    // The single-flight replay scheduled by the actual ordinary
                    // native event; held, then lost after the event receipt.
                    reentered.complete();
                    await heldReplay.future;
                  }
                  throw PlatformException(code: 'Unavailable');
              }
            });
        try {
          await host.command({
            'op': 'new_session',
            'kind': 'worker',
            'task': 'community-upload-wake-v3',
          });
          // Plugin attach binds the native sink before any Dart attempt.
          await host.control({'op': 'progress_subscribe'});
          broker.observeWorkerReady(await readWorkerReady(_work));
          final session = broker.bindWorkerSession(WorkerMode.legacy)!;
          final bootstrap = await AuthControlBootstrap(
            firstBind: FixtureFirstBind(),
            client: client,
            newId: controlV2NewNonce,
            bootstrapDb: () async => AuthProductHostFixture.dbUuid,
          ).run(endCapabilityOnFailure: true);
          expect(bootstrap.status, ControlBootstrapStatus.ran);
          final sending = sendWorkerFinish(
            _work,
            session,
            const OwnedDispatchOutcome('executed'),
            broker: broker,
          );
          final reply = await committed.future.timeout(
            const Duration(seconds: 30),
          );
          expect(finishCodes, ['CompletionPending', 'CompletionMismatch']);
          if (mode == 'exhausted' || mode == 'idle') {
            expect(await sending, OwnedWorkerFinishState.pending);
            expect(replays, 1);
            expect(session.finishPhase, WorkerFinishPhase.finishPending);
          }
          if (mode == 'rpcFirst') {
            expect(await sending, OwnedWorkerFinishState.sent);
          }
          final pinned = await events.snapshot();
          final terminalRevision = pinned['terminalRevision'] as int;
          expect(pinned['resultDeliveryPending'], true);

          final (first, _) = await events.terminal(_Fate.hang);
          // Every genuine progress posted before this first terminal send has
          // been counted (same FIFO executor); delivery must add nothing.
          final atFirstDelivery = (await events.snapshot())['revision'] as int;
          // The actual tail-release progress precedes the terminal pin.
          expect(events.ordinaryLog, isNotEmpty);
          for (final (revision, disposition) in events.ordinaryLog) {
            expect(revision, lessThan(terminalRevision));
            expect(disposition, mode == 'rpcFirst' ? 'Closed' : 'Received');
          }
          if (mode == 'exhausted' || mode == 'idle') {
            await reentered.future.timeout(const Duration(seconds: 10));
          }
          if (mode == 'idle') {
            // The replay's last try was lost; wait for the source to settle.
            for (
              var i = 0;
              i < 200 && session.finishPhase != WorkerFinishPhase.finishPending;
              i++
            ) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
            expect(session.finishPhase, WorkerFinishPhase.finishPending);
            expect(dartPackets, hasLength(6));
          }
          expect(first['revision'], terminalRevision);
          final result = (first['terminalResult'] as Map)
              .cast<String, Object?>();
          expect(result['completionKind'], 'worker');
          expect(result['reply'], reply);
          if (mode == 'rpcFirst') {
            // Already applied by the RPC: the same pinned result is confirmed.
            expect((await events.terminal(_Fate.ackLost)).$2, 'ResultReceived');
          } else {
            final (_, received) = await events.terminal(_Fate.forward);
            expect(received, 'Received');
            final kept = await events.snapshot();
            expect(
              kept['resultDeliveryPending'],
              true,
              reason: 'Received is scheduling only, never result receipt',
            );
            if (mode == 'held') {
              expect(
                await sending.timeout(const Duration(seconds: 5)),
                OwnedWorkerFinishState.sent,
              );
            } else {
              await Future<void>(() {});
            }
            expect(session.finishSent, true);
            // ResultReceived itself lost, then a hanging delivery.
            expect((await events.terminal(_Fate.ackLost)).$2, 'ResultReceived');
          }
          expect((await events.terminal(_Fate.hang)).$2, isNull);
          final (last, confirmed) = await events.terminal(_Fate.forward);
          expect(confirmed, 'ResultReceived');
          expect(
            last,
            first,
            reason: 'every retry is the same immutable event',
          );
          final cleared = await events.snapshot();
          expect(cleared['resultDeliveryPending'], false);
          expect(cleared['terminalRevision'], terminalRevision);
          expect(
            cleared['revision'],
            atFirstDelivery,
            reason: 'delivery retries never advance revision',
          );
          // Late RPC error after the event receipt cannot reopen the source.
          if (!heldReply.isCompleted) heldReply.complete();
          if (!heldReplay.isCompleted) heldReplay.complete();
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(session.finishSent, true);
          // Terminal source: no fresh finish after receipt, and a repeat call
          // returns the recorded receipt without another RPC.
          expect(
            await sendWorkerFinish(
              _work,
              session,
              const OwnedDispatchOutcome('executed'),
              broker: broker,
            ),
            OwnedWorkerFinishState.sent,
          );
          await Future<void>.delayed(const Duration(milliseconds: 600));
          expect(dartPackets.toSet(), hasLength(1));
          expect(
            dartPackets,
            hasLength(switch (mode) {
              'exhausted' => 4,
              'idle' => 6,
              _ => 2,
            }),
          );
          for (final (_, disposition) in await events.drainAfterReceipt(
            terminalRevision,
          )) {
            expect(disposition, 'Closed');
          }
          expect((await events.snapshot())['revision'], atFirstDelivery);
          expect(
            dartPackets,
            hasLength(switch (mode) {
              'exhausted' => 4,
              'idle' => 6,
              _ => 2,
            }),
          );
          matchedWithoutIdentities('finish');
        } finally {
          if (!heldReply.isCompleted) heldReply.complete();
          if (!heldReplay.isCompleted) heldReplay.complete();
          await native.dispose();
        }
      },
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }

  test(
    'foreground: actual closureReply commit with lost RPC reply converges via '
    'native terminal delivery under finite event/ACK loss',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final host = native.host;
      final events = _NativeEvents(host);
      final broker = OwnershipBroker();
      Map<String, Object?>? reply;
      var closures = 0;
      final closurePackets = <String>{};
      final client = CampaignControlClient(
        (method, args) async {
          final result = await native.invoke(method, args);
          if (method == 'finishOwnedScope') {
            closures++;
            closurePackets.add(controlV2Canonical(args));
            if (result!.containsKey('code')) {
              throw PlatformException(
                code: result['code'] as String,
                details: result,
              );
            }
            reply = Map<String, Object?>.from(result);
            // Lost after native committed closureReply and its terminal pin.
            throw PlatformException(
              code: 'Unavailable',
              details: {
                'code': 'Unavailable',
                'accepted': null,
                'retryable': true,
              },
            );
          }
          return result;
        },
        broker: broker,
        newRequestId: controlV2NewNonce,
      );
      try {
        await host.control({'op': 'progress_subscribe'});
        await AuthControlBootstrap(
          firstBind: FixtureFirstBind(),
          client: client,
          newId: controlV2NewNonce,
          bootstrapDb: () async => AuthProductHostFixture.dbUuid,
        ).run(endCapabilityOnFailure: true);
        final operation = beginOwnedControlDisposal(broker: broker),
            blocked = Completer<void>();
        operation.status.addListener(() {
          if (operation.status.value.stage ==
                  OwnedControlDisposalStage.blocked &&
              !blocked.isCompleted) {
            blocked.complete();
          }
        });
        await blocked.future.timeout(const Duration(seconds: 15));
        expect(closures, 1);
        final pinned = await events.snapshot();
        final terminalRevision = pinned['terminalRevision'] as int;
        expect(pinned['resultDeliveryPending'], true);

        final (first, _) = await events.terminal(_Fate.hang);
        final atFirstDelivery = (await events.snapshot())['revision'] as int;
        expect(first['revision'], terminalRevision);
        final result = (first['terminalResult'] as Map).cast<String, Object?>();
        expect(result['completionKind'], 'foreground');
        expect(result['reply'], reply);
        expect(first['runId'], isNull);
        expect((await events.terminal(_Fate.ackLost)).$2, 'Received');
        expect(
          (await operation.done.timeout(const Duration(seconds: 5))).complete,
          true,
        );
        final closuresAtReceipt = closures;
        final (last, confirmed) = await events.terminal(_Fate.forward);
        expect(confirmed, 'ResultReceived');
        expect(last, first, reason: 'every retry is the same immutable event');
        expect((await events.snapshot())['resultDeliveryPending'], false);
        // The actual root-close progress hint is dispatched after the ledger
        // monitor is released, so it may be numbered after the terminal
        // transition (contract: later genuine progress never rebinds the pin).
        for (final (_, disposition) in await events.drainAfterReceipt(
          terminalRevision,
        )) {
          expect(disposition, 'Closed');
        }
        expect(
          operation.status.value.stage,
          OwnedControlDisposalStage.complete,
        );
        await Future<void>.delayed(const Duration(milliseconds: 600));
        // Before receipt, each actual ordinary revision Dart Received while
        // blocked may schedule at most one single-flight replay of the SAME
        // packet (whether the root-close hint precedes the terminal revision is
        // native executor ordering). Terminal delivery itself issues none.
        final receivedBefore = events.ordinaryLog
            .where((e) => e.$1 < terminalRevision && e.$2 == 'Received')
            .length;
        expect(closurePackets, hasLength(1));
        expect(closures, inInclusiveRange(1, 1 + receivedBefore));
        expect(
          closures,
          closuresAtReceipt,
          reason: 'result delivery never issues a fresh/cached closure RPC',
        );
        final end = await events.snapshot();
        expect(end['terminalRevision'], terminalRevision);
        expect(
          end['revision'],
          atFirstDelivery,
          reason: 'delivery retries never advance revision',
        );
        expect(client.transport.activeCallCount, 0);
        matchedWithoutIdentities('finishOwnedScope');
      } finally {
        await native.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
