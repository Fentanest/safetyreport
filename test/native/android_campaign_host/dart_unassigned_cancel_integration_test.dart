// Actual pinned Kotlin Session + CampaignControlV2 + SQLite. No expected
// disposition is passed to native. stop_admission calls production stopAdmission.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../community/auth/auth_fence_fixture.dart';
import '../../support/fixture_first_bind.dart';

Map<String, Object?> _copy(Map value) =>
    (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();

// Observe the original product consumer after its synchronous callback returns;
// never replace it with an invented cleanup decision or forward data to native.
final class _SourceClient extends CampaignControlClient {
  _SourceClient(super.invoke, OwnershipBroker broker, this.cancelledConsumers)
    : super(broker: broker, newRequestId: controlV2NewNonce);
  final Set<String> cancelledConsumers;
  @override
  ControlRequestIntent request({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  }) => super.request(
    method: method,
    payload: payload,
    consumerOwner: consumerOwner,
    consume: consume,
    onCancelled: onCancelled == null
        ? null
        : (intent) {
            onCancelled(intent);
            cancelledConsumers.add(intent.nonce);
          },
  );
}

final class _Actual {
  _Actual(this.native);
  final AuthProductHostFixture native;
  final local = FenceFixture();
  final broker = OwnershipBroker();
  late CampaignControlClient client;
  final cancelledConsumers = <String>{};
  String scenario = 'ticket_received';
  bool enabled = false, stopped = false, executeWinner = false;
  String stopAt = 'issueIntentTicket';
  String? drop;
  int bodies = 0;
  final calls = <String>[];
  final issues = <Map<String, Object?>>[], tickets = <Map<String, Object?>>[];
  Map<String, Object?>? afterStop, afterCancel, beforeAck, afterAck;
  Map<String, Object?>? afterResultAck;
  Future<void> Function(Map<String, Object?>)? beforeAckProbe;
  static Future<_Actual> create() async {
    final f = _Actual(await AuthProductHostFixture.createUnbound());
    await f.local.open();
    await f.local.store.setMeta(
      'db_incarnation',
      AuthProductHostFixture.dbUuid,
    );
    await f.local.store.db.update('auth_authority', {
      'db_incarnation': AuthProductHostFixture.dbUuid,
    }, where: 'id=1');
    await f.local.store.db.execute('CREATE TABLE cancel_body(value INTEGER)');
    f.client = _SourceClient(f.invoke, f.broker, f.cancelledConsumers);
    final initial = await AuthControlBootstrap(
      firstBind: FixtureFirstBind(),
      client: f.client,
      newId: controlV2NewNonce,
      bootstrapDb: () async => (await f.local.store.meta('db_incarnation'))!,
    ).run(endCapabilityOnFailure: true);
    expect(initial.status, ControlBootstrapStatus.ran);
    f.calls.clear();
    f.issues.clear();
    f.tickets.clear();
    f.enabled = true;
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
    return f;
  }

  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    final phase = args['unassignedPhase'];
    if (enabled) {
      calls.add(phase == null ? method : '$method:$phase');
      if (method == 'issueIntentTicket') issues.add(_copy(args));
      if (method == 'cancelUnaccepted' && phase == 'ack') {
        beforeAck = await native.host.command({'op': 'snapshot'});
        expect(
          cancelledConsumers.contains((args['ticket'] as Map)['intentNonce']),
          true,
          reason: 'original product consumer must return before native ACK',
        );
        await beforeAckProbe?.call(_copy(args));
      }
    }
    final reply = await native.host.invoke(method, args);
    if (!enabled) return reply;
    if (method == 'issueIntentTicket' && reply?['ticket'] is Map) {
      tickets.add(_copy(reply!['ticket'] as Map));
    }
    if (method == stopAt && !stopped) {
      if (executeWinner) {
        final handle = reply?['handle'];
        expect(handle, isA<Map>());
        final result = await native.host.invoke('executeRequest', {
          'handle': handle,
        });
        final business = (result?['reply'] ?? result) as Map;
        expect(business['businessMethod'], 'enterOrCoalesceDriver');
      }
      afterStop = await native.host.command({'op': 'stop_admission'});
      stopped = true;
    }
    if (method == 'ackRequest' &&
        executeWinner &&
        (args['handle'] as Map)['lane'] == 'work') {
      afterResultAck = await native.host.command({'op': 'snapshot'});
    }
    if (method == 'cancelUnaccepted' &&
        phase == 'cancel' &&
        reply?['disposition'] == 'Cancelled') {
      afterCancel = await native.host.command({'op': 'snapshot'});
    }
    if (method == 'cancelUnaccepted' &&
        phase == 'ack' &&
        reply?['disposition'] == 'Acked') {
      afterAck = await native.host.command({'op': 'snapshot'});
    }
    if (drop == method || drop == '$method:$phase') {
      drop = null;
      throw StateError('delivery_lost_after_actual_commit');
    }
    return reply;
  }

  Map lane(Map<String, Object?> snapshot) =>
      (((snapshot['controlState'] as Map)['producers'] as Map)['dartRoot']
              as Map)['work']
          as Map;
  Future<void> runProduct() =>
      M1fAuthBusinessUnits(
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
      ).withUnit<void>(AuthProductHostFixture.dbUuid, (_) async {
        bodies++;
        await local.store.db.insert('cancel_body', {'value': 1});
      });
  Future<void> finish() async {
    final disposed = await closeOwnedControlBeforeEngineDisposal(
      broker: broker,
    );
    final current = await native.host.command({'op': 'snapshot'});
    final facts = {
      'scenario': scenario,
      'disposed': disposed.state.name,
      'reason': disposed.reason,
      'participantAfterStop': (afterStop!['rows'] as Map)['participant'],
      'participantAfterReplayAck': afterResultAck == null
          ? null
          : (afterResultAck!['rows'] as Map)['participant'],
      'participantAfterCleanup': (current['rows'] as Map)['participant'],
      'nativeRoots': current['rootCount'],
      'nativeHeads': (current['rows'] as Map)['request_head'],
      'nativeReceipts': (current['rows'] as Map)['operation_receipt'],
      'nativeProducers': (current['rows'] as Map)['request_producer'],
      'dartCleanupPending': broker.pendingCleanups.length,
      'dartIntentPending': client.transport.pendingCount,
      'originalConsumerCancelled': cancelledConsumers.contains(
        issues.first['intentNonce'],
      ),
      'bodyCalls': bodies,
      'bodySqlRows': (await local.store.db.query('cancel_body')).length,
      'currentAfterCancel': afterCancel == null
          ? null
          : lane(afterCancel!)['current'],
      'pinAfterCancel': afterCancel == null
          ? null
          : lane(afterCancel!)['pendingCancel'],
      'pinBeforeAck': beforeAck == null
          ? null
          : lane(beforeAck!)['pendingCancel'],
      'pinAfterAck': afterAck == null ? null : lane(afterAck!)['pendingCancel'],
      'calls': calls,
    };
    // 기본 실행에서는 전용 임시 폴더 안에 쓰고 정리한다(병렬 충돌·잔여 방지).
    // 명시 요청 때만 기존 경로에 남긴다(이슈 94).
    final File factsFile;
    if (Platform.environment['KEEP_CONTROL44_FACTS'] == '1') {
      factsFile = File(
        '${Directory.systemTemp.path}/control44-actual-$scenario-facts.json',
      );
    } else {
      final factsDir = Directory.systemTemp.createTempSync('sr_control44_');
      addTearDown(() {
        if (factsDir.existsSync()) factsDir.deleteSync(recursive: true);
      });
      factsFile = File(
        '${factsDir.path}/control44-actual-$scenario-facts.json',
      );
    }
    await factsFile.writeAsString(jsonEncode(facts));
    expect(disposed.complete, true, reason: disposed.reason);
    expect(bodies, 0);
    expect(await local.store.db.query('cancel_body'), isEmpty);
    expect(client.transport.pendingCount, 0);
    expect(broker.pendingCleanups, isEmpty);
    final state = await native.host.command({'op': 'snapshot'});
    expect(state['rootCount'], 0);
    for (final table in [
      'request_producer',
      'request_head',
      'operation_receipt',
      'participant',
      'permit',
    ]) {
      expect((state['rows'] as Map)[table], 0, reason: table);
    }
  }

  Future<void> dispose() async {
    AuthControlSharing.unbind();
    await native.dispose();
    await local.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final lostIssue in [false, true]) {
    test(
      'actual live stop and original unassigned cleanup, issue reply lost=$lostIssue',
      () async {
        final f = await _Actual.create();
        try {
          if (lostIssue) {
            f.drop = 'issueIntentTicket';
            f.scenario = 'issue_lost';
          }
          await expectLater(
            f.runProduct(),
            throwsA(lostIssue ? isA<StateError>() : isA<ControlError>()),
          );
          expect((f.afterStop!['controlState'] as Map)['closing'], true);
          final initialSequence =
              ((f.afterStop!['lanes'] as Map)['work']
                  as Map)['acceptedThrough'];
          final original = f.client.transport.pendingIntents;
          if (lostIssue) expect(original, hasLength(1));
          await f.finish();
          expect(f.lane(f.afterCancel!)['current'], false);
          expect(f.lane(f.afterCancel!)['pendingCancel'], true);
          expect(f.lane(f.beforeAck!)['pendingCancel'], true);
          expect(f.lane(f.afterAck!)['pendingCancel'], false);
          expect(
            ((f.afterAck!['lanes'] as Map)['work'] as Map)['acceptedThrough'],
            initialSequence,
          );
          expect(
            f.calls.where((c) => c == 'cancelUnaccepted:cancel'),
            hasLength(1),
          );
          expect(
            f.calls.where((c) => c == 'cancelUnaccepted:ack'),
            hasLength(1),
          );
          if (lostIssue) {
            expect(f.issues, hasLength(2));
            expect(f.tickets, hasLength(2));
            expect(
              controlV2Canonical(f.issues[0]) ==
                  controlV2Canonical(f.issues[1]),
              true,
            );
            expect(
              controlV2Canonical(f.tickets[0]) ==
                  controlV2Canonical(f.tickets[1]),
              true,
            );
            expect(original.single.cancelled, true);
          }
        } finally {
          await f.dispose();
        }
      },
    );
  }
  for (final phase in ['cancel', 'ack']) {
    test(
      'actual $phase commit response loss replays original phase and clears pin',
      () async {
        final f = await _Actual.create();
        try {
          f.drop = 'cancelUnaccepted:$phase';
          f.scenario = '${phase}_lost';
          await expectLater(f.runProduct(), throwsStateError);
          final original = f.client.transport.pendingIntents.single;
          expect(original.retired, false);
          expect(f.lane(f.afterCancel!)['pendingCancel'], true);
          final nonce = original.nonce;
          await f.finish();
          expect(original.nonce, nonce);
          expect(original.cancelled, true);
          expect(
            f.calls.where((c) => c == 'cancelUnaccepted:$phase'),
            hasLength(2),
          );
          expect(f.calls.where((c) => c == 'stageRequest'), hasLength(1));
        } finally {
          await f.dispose();
        }
      },
    );
  }
  for (final executed in [false, true]) {
    test(
      'actual assignment winner preserves committed=$executed original outcome',
      () async {
        final f = await _Actual.create();
        try {
          f.stopAt = 'stageRequest';
          f.drop = 'stageRequest';
          f.executeWinner = executed;
          f.scenario = executed ? 'execute_winner' : 'stage_winner';
          await expectLater(f.runProduct(), throwsStateError);
          final original = f.client.transport.pendingIntents.single;
          await f.finish();
          expect(original.retired, true);
          expect(original.cancelled, !executed);
          expect(original.sequence, isNotNull);
          expect(f.calls, contains('resolveRequest'));
          expect(f.calls, contains('consumeRequest'));
          expect(f.calls, contains('ackRequest'));
          expect(f.calls, contains('cancelUnaccepted:cancel'));
        } finally {
          await f.dispose();
        }
      },
    );
  }
  test(
    'actual changed cancellation replay is refused before source ACK and original survives',
    () async {
      final f = await _Actual.create();
      try {
        f.scenario = 'changed_replay';
        var probes = 0;
        f.beforeAckProbe = (args) async {
          probes++;
          final ticket = _copy(args['ticket'] as Map)
            ..['intentNonce'] = controlV2NewNonce();
          final rejected = await f.native.host.invoke('cancelUnaccepted', {
            'ticket': ticket,
            'unassignedPhase': 'cancel',
          });
          expect(rejected?['code'], anyOf('Foreign', 'IntentOwnerMismatch'));
          expect(rejected?['accepted'], false);
          final same = await f.native.host.invoke('cancelUnaccepted', {
            'ticket': args['ticket'],
            'unassignedPhase': 'cancel',
          });
          expect(same?['disposition'], 'Cancelled');
          expect(same?['accepted'], true);
        };
        await expectLater(f.runProduct(), throwsA(isA<ControlError>()));
        await f.finish();
        expect(probes, 1);
      } finally {
        await f.dispose();
      }
    },
  );
}
